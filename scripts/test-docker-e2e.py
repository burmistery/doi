#!/usr/bin/env python3
"""E2E целевого сценария Docker-управления Stead на Linux/QEMU.

Повторяет то, что делает приложение (без SwiftUI):
  1. Готовит образ на images.img силами iPhone: oci-pull + containerd-sync
     (как кнопка «Скачать», без запуска ВМ и без Alpine/dockerd в госте).
  2. Создаёт и запускает контейнер с пробросом порта (как кнопка
     «Создать и запустить» + hostfwd QEMU) и проверяет HTTP по порту.
  3. Снимает согласованный снимок всей машины (память QEMU + data.img +
     images.img), как при уходе приложения в фон с работающим контейнером.
  4. Поднимает новый процесс QEMU с `-incoming` на восстановленных дисках:
     образ, работающий контейнер и ответ по порту должны сохраниться.
  5. Делает штатный сброс среды (quiesce → flush → system_reset): образ и
     контейнер на дисках сохраняются, контейнер после загрузки запускается
     снова и отвечает по порту.
  6. Удаляет контейнер и образ через Docker API.
"""

from __future__ import annotations

import http.client
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from urllib.parse import quote

ROOT = Path(__file__).resolve().parent.parent
RES = ROOT / "App" / "Resources"
TOOL = ROOT / ".build" / "debug" / "steadimagetool"
if not TOOL.exists():
    TOOL = ROOT / ".build" / "out" / "Products" / "Debug-linux-x86_64" / "steadimagetool"
REF_IMAGE = os.environ.get("E2E_IMAGE_REF", "nginx:alpine")
WEB_MARKER = b"Welcome to nginx!"


def log(msg: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] ==> {msg}", flush=True)


TMP = Path(tempfile.mkdtemp(prefix="stead-docker-e2e-", dir=os.environ.get("TMPDIR", "/tmp")))
LOG = TMP / "console.log"
PID: subprocess.Popen | None = None
QEMU = ""


def tail_logs() -> None:
    if LOG.exists():
        text = LOG.read_text(errors="replace").splitlines()
        print("--- console tail ---", file=sys.stderr)
        for line in text[-80:]:
            print(line, file=sys.stderr)


def die(msg: str) -> None:
    print(f"FAIL: {msg}", file=sys.stderr, flush=True)
    tail_logs()
    raise SystemExit(1)


def find_qemu() -> str:
    q = os.environ.get("QEMU_SYSTEM_AARCH64")
    if q and os.access(q, os.X_OK):
        return q
    if shutil.which("qemu-system-aarch64"):
        return "qemu-system-aarch64"
    for root in [
        os.environ.get("QEMU_RPM_ROOT", ""),
        str(Path.home() / ".hermes/profiles/dev/cache/scratch/qemu-extract/usr"),
        str(Path.home() / ".hermes/profiles/dev3/cache/scratch/qemu-rpm/root"),
    ]:
        if not root:
            continue
        candidate = Path(root) / "bin" / "qemu-system-aarch64"
        if candidate.exists() and os.access(candidate, os.X_OK):
            os.environ["LD_LIBRARY_PATH"] = (
                f"{root}/lib64:{root}/lib64/qemu:" + os.environ.get("LD_LIBRARY_PATH", "")
            )
            return str(candidate)
    die("не найден qemu-system-aarch64")
    return ""


def fast_port() -> int:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    if p < 20000:
        return fast_port()
    return p


def log_size() -> int:
    return LOG.stat().st_size if LOG.exists() else 0


def wait_log(pattern: str, timeout: int, offset: int = 0) -> None:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if PID is not None and PID.poll() is not None:
            die(f"QEMU завершился, ждали «{pattern}»")
        if LOG.exists():
            data = LOG.read_bytes()[offset:].decode(errors="replace")
            if pattern in data:
                return
        time.sleep(1)
    die(f"таймаут {timeout} с: «{pattern}»")


def control(port: int, command: str, timeout: float = 600) -> str:
    deadline = time.time() + timeout
    last = ""
    while time.time() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=10) as s:
                s.settimeout(60)
                s.sendall((command + "\n").encode())
                data = s.recv(256)
                line = data.decode(errors="replace").splitlines()[0].strip()
                if line:
                    return line
        except OSError as exc:
            last = str(exc)
        time.sleep(2)
    die(f"control {command}: нет ответа ({last})")
    return ""


def docker_request(
    port: int, method: str, path: str, body: dict | None = None, timeout: int = 300
) -> tuple[int, bytes]:
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        payload = json.dumps(body).encode() if body is not None else None
        headers = {"Host": "docker", "Content-Type": "application/json"}
        conn.request(method, path, body=payload, headers=headers)
        resp = conn.getresponse()
        return resp.status, resp.read()
    finally:
        conn.close()


def wait_docker(port: int, timeout: int = 900) -> None:
    deadline = time.time() + timeout
    last = ""
    while time.time() < deadline:
        try:
            status, _ = docker_request(port, "GET", "/_ping", timeout=15)
            if status == 200:
                return
            last = f"HTTP {status}"
        except OSError as exc:
            last = str(exc)
        time.sleep(3)
    die(f"Docker API не ответил на /_ping ({last})")


class QMP:
    def __init__(self, port: int):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=10)
        self.sock.settimeout(30)
        self.f = self.sock.makefile("rwb", buffering=0)
        self.f.readline()
        self.f.write(b'{"execute":"qmp_capabilities"}\n')
        self.read("qmp_capabilities")

    def read(self, name: str) -> dict:
        while True:
            line = self.f.readline().decode()
            if not line:
                die(f"QMP {name}: соединение закрыто")
            try:
                message = json.loads(line)
            except json.JSONDecodeError:
                die(f"QMP {name}: {line!r}")
            if "return" in message:
                return message["return"]

    def command(self, name: str, arguments: dict | None = None) -> object:
        self.raw(name, arguments)
        return None

    def raw(self, name: str, arguments: dict | None = None) -> dict:
        payload: dict = {"execute": name}
        if arguments is not None:
            payload["arguments"] = arguments
        self.f.write(json.dumps(payload).encode() + b"\n")
        while True:
            line = self.f.readline().decode()
            if not line:
                die(f"QMP {name}: соединение закрыто")
            try:
                message = json.loads(line)
            except json.JSONDecodeError:
                die(f"QMP {name}: {line!r}")
            if "return" in message:
                return message["return"] if isinstance(message["return"], dict) else {"value": message["return"]}
            if "error" in message:
                die(f"QMP {name}: {message['error']}")

    def hmp(self, command: str) -> str:
        result = self.raw("human-monitor-command", {"command-line": command})
        value = result.get("return", "")
        if value:
            die(f"HMP {command}: {value!r}")
        return value

    def close(self) -> None:
        try:
            self.f.close()
        finally:
            self.sock.close()


def qmp_connect(port: int, timeout: int = 60) -> QMP:
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        try:
            return QMP(port)
        except OSError as exc:
            last = exc
            time.sleep(1)
    die(f"QMP не подключился: {last}")
    raise SystemExit(1)


def run(cmd: list[str], check: bool = True, timeout: int = 900) -> subprocess.CompletedProcess:
    print("    " + " ".join(str(c) for c in cmd), flush=True)
    res = subprocess.run(cmd, check=False, timeout=timeout, text=True, capture_output=True)
    if res.returncode != 0:
        print(f"    код {res.returncode}", flush=True)
        if res.stdout.strip():
            print(res.stdout.strip(), flush=True)
        if res.stderr.strip():
            print(res.stderr.strip(), flush=True)
        if check:
            raise subprocess.CalledProcessError(res.returncode, cmd, res.stdout, res.stderr)
    return res


def http_get(port: int, path: str = "/") -> tuple[int, bytes]:
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=20)
    try:
        conn.request("GET", path)
        resp = conn.getresponse()
        return resp.status, resp.read()
    finally:
        conn.close()


def wait_http(port: int, expected: bytes, timeout: int = 120) -> bytes:
    deadline = time.time() + timeout
    last = ""
    while time.time() < deadline:
        try:
            status, body = http_get(port)
            if status == 200 and expected in body:
                return body
            last = f"HTTP {status}: {body[:120]!r}"
        except OSError as exc:
            last = str(exc)
        time.sleep(2)
    die(f"HTTP на порту {port}: не дождались {expected!r} ({last})")
    return b""


def start_vm(
    guest: Path,
    bios: str,
    dport: int,
    cport: int,
    qport: int,
    incoming: Path | None = None,
) -> None:
    global PID, LOG
    netdev = (
        f"user,id=net0,hostfwd=tcp:127.0.0.1:{dport}-:2375,"
        f"hostfwd=tcp:127.0.0.1:{cport}-:2376"
    )
    tcg_thread = os.environ.get("E2E_TCG_THREAD", "single")
    args = [
        QEMU, "-M", "virt", "-cpu", "max", "-accel", f"tcg,thread={tcg_thread}",
        "-smp", "2", "-m", "1024", "-nographic", "-monitor", "none",
        "-kernel", str(RES / "vmlinuz"),
        "-initrd", str(RES / "initramfs-virt"),
        "-append", "console=ttyAMA0 root=/dev/vda rw loglevel=7",
        "-drive", f"file={guest / 'guest.img'},if=virtio,format=raw,cache=writeback,id=root",
        "-drive", f"file={guest / 'data.img'},if=virtio,format=raw,cache=writeback,id=data",
        "-drive", f"file={guest / 'images.img'},if=virtio,format=raw,cache=writeback,id=images",
        "-netdev", netdev,
        "-device", "virtio-net-pci,netdev=net0",
        "-qmp", f"tcp:127.0.0.1:{qport},server=on,wait=off",
        "-L", bios,
    ]
    if incoming is not None:
        args += ["-incoming", f"file:{incoming}"]
    with LOG.open("wb") as out:
        PID = subprocess.Popen(args, stdout=out, stderr=subprocess.STDOUT)


def stop_vm() -> None:
    global PID
    if PID is not None and PID.poll() is None:
        PID.terminate()
        try:
            PID.wait(timeout=20)
        except subprocess.TimeoutExpired:
            PID.kill()
            PID.wait(timeout=10)
    PID = None


def create_and_start(
    dport: int, name: str, command: list[str], container_port: int, host_port: int
) -> str:
    body = {
        "Image": REF_IMAGE,
        "ExposedPorts": {f"{container_port}/tcp": {}},
        "HostConfig": {
            "PortBindings": {
                f"{container_port}/tcp": [{"HostIp": "0.0.0.0", "HostPort": str(host_port)}]
            },
            "RestartPolicy": {"Name": "unless-stopped", "MaximumRetryCount": 0},
        },
    }
    status, response = docker_request(
        dport, "POST", "/containers/create?name=" + quote(name, safe=""), body, timeout=120
    )
    if status not in (200, 201):
        die(f"create {name}: HTTP {status}: {response[:400]!r}")
    cid = json.loads(response)["Id"]
    status, response = docker_request(dport, "POST", f"/containers/{cid}/start", timeout=300)
    if status not in (204, 304):
        die(f"start {name}: HTTP {status}: {response[:400]!r}")
    log(f"контейнер {name} создан и запущен: {cid[:12]}")
    return cid


def list_containers(dport: int) -> list[dict]:
    status, body = docker_request(dport, "GET", "/containers/json?all=1", timeout=60)
    if status != 200:
        die(f"containers/json: HTTP {status}: {body[:200]!r}")
    return json.loads(body)


def list_images(dport: int) -> list[dict]:
    status, body = docker_request(dport, "GET", "/images/json", timeout=60)
    if status != 200:
        die(f"images/json: HTTP {status}: {body[:200]!r}")
    return json.loads(body)


def split_image_ref(reference: str) -> tuple[str, str]:
    slash = reference.rfind("/")
    colon = reference.rfind(":")
    if colon > slash:
        return reference[:colon], reference[colon + 1:]
    return reference, "latest"


def pull_image(port: int, reference: str, timeout: int = 1800) -> None:
    repo, tag = split_image_ref(reference)
    path = (
        "/images/create?fromImage=" + quote(repo, safe="")
        + "&tag=" + quote(tag, safe="")
        + "&platform=" + quote("linux/arm64", safe="")
    )
    status, body = docker_request(port, "POST", path, timeout=timeout)
    text = body.decode(errors="replace")
    if status != 200:
        die(f"pull {reference}: HTTP {status}: {text[:400]!r}")
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            message = json.loads(line)
        except json.JSONDecodeError:
            continue
        if message.get("error"):
            die(f"pull {reference}: {message['error']}")


def assert_image_present(dport: int, context: str) -> dict:
    images = list_images(dport)
    for image in images:
        tags = image.get("RepoTags") or []
        if REF_IMAGE in tags or REF_IMAGE.split(":")[0] in tags:
            log(f"{context}: образ есть в Docker: {tags}")
            return image
    die(f"{context}: образ {REF_IMAGE} не найден: {images!r}")
    return {}


def assert_container(dport: int, cid: str, state: str, context: str) -> dict:
    for item in list_containers(dport):
        if item.get("Id") == cid:
            actual = item.get("State")
            if state and actual != state:
                die(f"{context}: контейнер {cid[:12]} в состоянии {actual}, ждали {state}")
            log(f"{context}: контейнер {cid[:12]} на месте (state={actual})")
            return item
    die(f"{context}: контейнер {cid[:12]} пропал: {list_containers(dport)!r}")
    return {}


def save_snapshot(qport: int, guest: Path, snapshot: Path, vmstate: Path) -> None:
    """Как persistGolden в приложении: пауза, flush, migrate в файл, упаковка
    обоих дисков (те же SparseImage.pack/save_state, что в приложении)."""
    snapshot.mkdir(parents=True, exist_ok=True)
    log("снимаю согласованный снимок: sync, stop, flush data/images, migrate во vmstate")
    q = qmp_connect(qport)
    try:
        q.command("stop")
        q.command("human-monitor-command", {"command-line": 'qemu-io "data" "flush"'})
        q.command("human-monitor-command", {"command-line": 'qemu-io "images" "flush"'})
        q.raw("migrate", {"uri": f"file:{vmstate}"})
        deadline = time.time() + 60
        while time.time() < deadline:
            mig = q.raw("query-migrate")
            status = mig.get("status")
            if status == "completed":
                break
            if status in ("failed", "cancelled"):
                die(f"migrate: статус {status}: {mig}")
            time.sleep(0.5)
        else:
            die("migrate не завершился за 60 с")
    finally:
        q.close()
    if not vmstate.exists() or not vmstate.read_bytes().startswith(b"QEVM"):
        die("vmstate.bin не начат с QEVM")
    log(f"vmstate.bin готов: {vmstate.stat().st_size // (1 << 20)} МБ")

    log("упаковываю data.img и images.img (SparseImage.pack)")
    for name in ("data.img", "images.img"):
        run([
            str(TOOL), "pack", str(guest / name),
            str(snapshot / f"{name}.zlib"), str(snapshot / f"{name}.map.json"),
        ], timeout=600)
    for name in ("data.img", "images.img"):
        if not (snapshot / f"{name}.zlib").exists():
            die(f"нет {name}.zlib в снимке")
    log("снимок всей машины готов")


def restore_disks(snapshot: Path, guest: Path) -> None:
    log("разворачиваю оба диска из снимка во временные файлы и подменяю рабочие")
    for name in ("data.img", "images.img"):
        target_tmp = guest / f"{name}.restore"
        run([
            str(TOOL), "unpack", str(snapshot / f"{name}.zlib"),
            str(snapshot / f"{name}.map.json"), str(target_tmp),
        ], timeout=600)
    for name in ("data.img", "images.img"):
        target = guest / name
        old = guest / f"{name}.old"
        if old.exists():
            old.unlink()
        if target.exists():
            target.rename(old)
        (guest / f"{name}.restore").rename(target)
        old.unlink(missing_ok=True)


def main() -> int:
    global QEMU, PID
    QEMU = find_qemu()
    if not TOOL.exists():
        die(f"нет {TOOL} (swift build --product steadimagetool)")
    for name in [
        "vmlinuz", "initramfs-virt", "guest.img.zlib",
        "data.img.zlib", "data.img.map.json", "images.img.zlib", "images.img.map.json",
    ]:
        if not (RES / name).is_file():
            die(f"нет ресурса {RES / name} (собери ./scripts/prepare-guest.sh)")

    bios = os.environ.get("GUEST_SMOKE_BIOS", str(RES / "bios"))
    if not os.path.isdir(bios):
        bios = str(Path.home() / ".cache/stead/engine/bios")
    if not os.path.isdir(bios):
        die(f"нет BIOS: {bios}")

    log(f"разворачиваю ресурсы в {TMP}")
    run(["python3", str(ROOT / "scripts/guest-unpack.py"), str(RES), str(TMP / "guest")])
    guest = TMP / "guest"

    # 1. Образ готовится на iPhone прямо в images.img (OCI + containerd metadata),
    #    как приложение при выключенной ВМ. Docker API внутри гостя только
    #    запускает уже разложенный образ.
    layout = Path(os.environ.get("E2E_OCI_LAYOUT", str(TMP / "oci-layout")))
    if not (layout / "index.json").is_file():
        log(f"скачиваю образ в OCI-расклад iPhone: {REF_IMAGE}")
        run([str(TOOL), "oci-pull", REF_IMAGE, str(layout)], timeout=900)
    log("раскладываю образ в containerd на images.img (containerd-sync)")
    run([str(TOOL), "containerd-sync", str(guest / "images.img"), str(layout)], timeout=900)

    dport, cport, qport = fast_port(), fast_port(), fast_port()
    log("запускаю ВМ; ждём ранний шлагбаум и шлём go")
    start_vm(guest, bios, dport, cport, qport)
    reply = control(cport, "go", timeout=int(os.environ.get("E2E_BOOT_TIMEOUT", "900")))
    if reply != "ok":
        die(f"ранний шлагбаум не принял go: {reply!r}")
    wait_log("docker отвечает", int(os.environ.get("E2E_BOOT_TIMEOUT", "900")))
    wait_docker(dport)
    log(f"Docker ответил (API {dport}, control {cport}, QMP {qport})")
    assert_image_present(dport, "после подготовки на iPhone")

    # 2. Создание/запуск контейнера + проброс порта (как в приложении).
    host_port = fast_port()
    container_port = 80
    cid = create_and_start(dport, "stead-web", [], container_port, host_port)
    q = qmp_connect(qport)
    try:
        q.hmp(f"hostfwd_add net0 tcp:0.0.0.0:{host_port}-:{host_port}")
    finally:
        q.close()
    body = wait_http(host_port, WEB_MARKER)
    if WEB_MARKER not in body:
        die("контейнер не ответил по проброшенному порту")
    log(f"порт {host_port} на телефоне отвечает текстом контейнера")
    assert_container(dport, cid, "running", "до снимка")

    # 2.5. Модель контейнера 1A: монтирования, ресурсы, метки, несколько портов,
    #      полный inspect, конфликт порта, renaming и удаление с томом.
    extra_port = fast_port()
    extra_body = {
        "Image": REF_IMAGE,
        "Cmd": ["nginx", "-g", "daemon off;"],
        "Env": ["E2E_MODEL=1"],
        "Labels": {"stead.e2e": "1"},
        "AutoStart": False,
        "ExposedPorts": {"80/tcp": {}, "8080/tcp": {}},
        "HostConfig": {
            "PortBindings": {
                "80/tcp": [{"HostIp": "127.0.0.1", "HostPort": str(host_port)}],
                "8080/tcp": [{"HostIp": "127.0.0.1", "HostPort": str(extra_port)}],
            },
            "Mounts": [{"Type": "volume", "Source": "e2e-data", "Target": "/data", "ReadOnly": False}],
            "Memory": 128 * 1024 * 1024,
            "NanoCpus": 250_000_000,
            "Privileged": False,
            "NetworkMode": "bridge",
            "ExtraHosts": ["db.local:172.18.0.99"],
            "LogConfig": {"Type": "json-file", "Config": {"max-size": "1m", "max-file": "2"}},
            "RestartPolicy": {"Name": "on-failure", "MaximumRetryCount": 2},
        },
    }
    status, response = docker_request(
        dport, "POST", "/containers/create?name=stead-extra", extra_body, timeout=120
    )
    if status not in (200, 201):
        die(f"create stead-extra: HTTP {status}: {response[:400]!r}")
    extra_id = json.loads(response)["Id"]
    status, response = docker_request(dport, "GET", f"/containers/{extra_id}/json", timeout=60)
    if status != 200:
        die(f"inspect stead-extra: HTTP {status}: {response[:300]!r}")
    inspect = json.loads(response)
    if inspect.get("Config", {}).get("Labels", {}).get("stead.e2e") != "1":
        die(f"inspect: метка не сохранилась: {inspect.get('Config', {}).get('Labels')!r}")
    if inspect.get("HostConfig", {}).get("Memory") != 128 * 1024 * 1024:
        die(f"inspect: Memory не сохранился: {inspect.get('HostConfig', {}).get('Memory')!r}")
    if inspect.get("HostConfig", {}).get("NanoCpus") != 250_000_000:
        die(f"inspect: NanoCpus не сохранился: {inspect.get('HostConfig', {}).get('NanoCpus')!r}")
    restart_inspect = inspect.get("HostConfig", {}).get("RestartPolicy", {})
    if restart_inspect.get("Name") != "on-failure" or restart_inspect.get("MaximumRetryCount") != 2:
        die(f"inspect: RestartPolicy не сохранилась: {restart_inspect!r}")
    mounts_inspect = inspect.get("Mounts", [])
    if not any(m.get("Destination") == "/data" and m.get("Name") == "e2e-data" for m in mounts_inspect):
        die(f"inspect: том /data не найден: {mounts_inspect!r}")
    if "db.local:172.18.0.99" not in inspect.get("HostConfig", {}).get("ExtraHosts", []):
        die(f"inspect: ExtraHosts не сохранились: {inspect.get('HostConfig', {}).get('ExtraHosts')!r}")
    if inspect.get("HostConfig", {}).get("LogConfig", {}).get("Config", {}).get("max-size") != "1m":
        die(f"inspect: LogConfig не сохранился: {inspect.get('HostConfig', {}).get('LogConfig')!r}")
    binding = inspect.get("HostConfig", {}).get("PortBindings", {}).get("80/tcp", [])
    if not binding or binding[0].get("HostIp") != "127.0.0.1":
        die(f"inspect: привязка 80/tcp не та: {binding!r}")
    log("inspect: монтирования, ресурсы, метки, порты, ExtraHosts и LogConfig на месте")

    status, response = docker_request(dport, "POST", f"/containers/{extra_id}/start", timeout=120)
    if status != 409 or "занят" not in response.decode(errors="replace"):
        die(f"старт на занятом порту: HTTP {status}: {response[:300]!r} (ждали 409 с понятной ошибкой)")
    log("занятость порта: второй контейнер на том же порту получил 409")

    status, response = docker_request(
        dport, "DELETE", f"/containers/{extra_id}?force=1&v=1", timeout=120
    )
    if status not in (200, 204):
        die(f"delete stead-extra с томом: HTTP {status}: {response[:300]!r}")
    if any(item.get("Id") == extra_id for item in list_containers(dport)):
        die("stead-extra остался в списке после удаления с томом")
    log("удаление контейнера с томом (v=1) выполнено")

    # 2.6. Политики перезапуска: on-failure считает попытки и не реагирует на
    #      код 0, always перезапускает и после кода 0, явный stop отменяет.
    onfail_body = {
        "Image": REF_IMAGE,
        "Cmd": ["sh", "-c", "exit 1"],
        "HostConfig": {"RestartPolicy": {"Name": "on-failure", "MaximumRetryCount": 2}},
    }
    status, response = docker_request(
        dport, "POST", "/containers/create?name=stead-onfail", onfail_body, timeout=120
    )
    if status not in (200, 201):
        die(f"create stead-onfail: HTTP {status}: {response[:400]!r}")
    onfail_id = json.loads(response)["Id"]
    status, response = docker_request(dport, "POST", f"/containers/{onfail_id}/start", timeout=300)
    if status not in (204, 304):
        die(f"start stead-onfail: HTTP {status}: {response[:300]!r}")

    def inspect_container(port: int, cid: str) -> dict:
        code, body = docker_request(port, "GET", f"/containers/{cid}/json", timeout=60)
        if code != 200:
            die(f"inspect {cid[:12]}: HTTP {code}: {body[:300]!r}")
            return {}
        return json.loads(body)

    def wait_inspect(port: int, cid: str, predicate, timeout: float, what: str) -> dict:
        deadline = time.time() + timeout
        last = {}
        while time.time() < deadline:
            last = inspect_container(port, cid)
            if predicate(last):
                return last
            time.sleep(0.3)
        die(f"{what}: не дождались, последний inspect: {last!r}")
        return last

    final = wait_inspect(
        dport, onfail_id,
        lambda c: c.get("State", {}).get("Status") == "exited" and not c.get("State", {}).get("Restarting", False),
        40, "on-failure:2 должен остановиться после двух перезапусков",
    )
    if final.get("RestartCount") != 2 or final.get("State", {}).get("ExitCode") != 1:
        die(f"on-failure:2: RestartCount={final.get('RestartCount')!r}, State={final.get('State')!r}")
    time.sleep(1.5)
    later = inspect_container(dport, onfail_id)
    if later.get("RestartCount") != 2 or later.get("State", {}).get("Status") != "exited":
        die(f"on-failure:2 перезапустился сверх лимита: {later!r}")
    log("on-failure:2: перезапустился ровно 2 раза и остановился с кодом 1")
    docker_request(dport, "DELETE", f"/containers/{onfail_id}?force=1", timeout=60)

    zero_body = {
        "Image": REF_IMAGE,
        "Cmd": ["sh", "-c", "exit 0"],
        "HostConfig": {"RestartPolicy": {"Name": "on-failure", "MaximumRetryCount": 3}},
    }
    status, response = docker_request(
        dport, "POST", "/containers/create?name=stead-zero", zero_body, timeout=120
    )
    if status not in (200, 201):
        die(f"create stead-zero: HTTP {status}: {response[:400]!r}")
    zero_id = json.loads(response)["Id"]
    status, response = docker_request(dport, "POST", f"/containers/{zero_id}/start", timeout=300)
    if status not in (204, 304):
        die(f"start stead-zero: HTTP {status}: {response[:300]!r}")
    wait_inspect(
        dport, zero_id,
        lambda c: c.get("State", {}).get("Status") == "exited",
        20, "on-failure с кодом 0 должен завершиться",
    )
    time.sleep(1.2)
    zero_later = inspect_container(dport, zero_id)
    if zero_later.get("RestartCount") != 0 or zero_later.get("State", {}).get("Status") != "exited":
        die(f"on-failure с кодом 0 не должен перезапускаться: {zero_later!r}")
    log("on-failure: код 0 не перезапускается")
    docker_request(dport, "DELETE", f"/containers/{zero_id}?force=1", timeout=60)

    always_body = {
        "Image": REF_IMAGE,
        "Cmd": ["sh", "-c", "exit 0"],
        "HostConfig": {"RestartPolicy": {"Name": "always"}},
    }
    status, response = docker_request(
        dport, "POST", "/containers/create?name=stead-always", always_body, timeout=120
    )
    if status not in (200, 201):
        die(f"create stead-always: HTTP {status}: {response[:400]!r}")
    always_id = json.loads(response)["Id"]
    status, response = docker_request(dport, "POST", f"/containers/{always_id}/start", timeout=300)
    if status not in (204, 304):
        die(f"start stead-always: HTTP {status}: {response[:300]!r}")
    wait_inspect(
        dport, always_id,
        lambda c: c.get("RestartCount", 0) >= 1,
        20, "always должен перезапуститься после кода 0",
    )
    status, response = docker_request(dport, "POST", f"/containers/{always_id}/stop?t=1", timeout=60)
    if status not in (204, 304):
        die(f"stop stead-always: HTTP {status}: {response[:300]!r}")
    stopped = inspect_container(dport, always_id)
    stopped_count = stopped.get("RestartCount", 0)
    time.sleep(2.0)
    after_stop = inspect_container(dport, always_id)
    if after_stop.get("State", {}).get("Status") != "exited" or after_stop.get("State", {}).get("Restarting", False) \
            or after_stop.get("RestartCount") != stopped_count:
        die(f"always после явного stop должен остаться остановленным: {after_stop!r}")
    log("always: перезапускается и после кода 0, явный stop отменяет перезапуск")
    docker_request(dport, "DELETE", f"/containers/{always_id}?force=1", timeout=60)

    # 3. Снимок всей машины с работающим контейнером (уход в фон).
    snapshot = TMP / "snapshot"
    vmstate = snapshot / "vmstate.bin"
    save_snapshot(qport, guest, snapshot, vmstate)
    log("останавливаю ВМ (закрытие приложения)")
    stop_vm()

    # 4. Запуск из снимка: диски + vmstate (как восстановление в приложении).
    restore_disks(snapshot, guest)
    dport2, cport2, qport2 = fast_port(), fast_port(), fast_port()
    log("запускаю ВМ из снапшота (-incoming) на восстановленных дисках")
    start_vm(guest, bios, dport2, cport2, qport2, incoming=vmstate)
    q = qmp_connect(qport2, timeout=60)
    deadline = time.time() + 60
    resumed = False
    while time.time() < deadline:
        status = q.raw("query-status").get("status")
        if status == "paused":
            q.command("cont")
            resumed = True
            break
        if status == "running":
            resumed = True
            break
        time.sleep(0.5)
    q.close()
    if not resumed:
        die("восстановление из vmstate не пришло в состояние running/paused")
    wait_docker(dport2, timeout=300)
    log("Docker ответил после восстановления из снимка")
    assert_image_present(dport2, "после восстановления из снимка")
    assert_container(dport2, cid, "running", "после восстановления из снимка")
    status, logs = docker_request(
        dport2, "GET", f"/containers/{cid}/logs?stdout=1&stderr=1", timeout=60
    )
    if status != 200:
        die(f"логи контейнера после восстановления: HTTP {status}")
    # После нового процесса QEMU таблица hostfwd пустая — приложение обязано
    # собрать её заново по живому списку контейнеров.
    q = qmp_connect(qport2)
    try:
        q.hmp(f"hostfwd_add net0 tcp:0.0.0.0:{host_port}-:{host_port}")
    finally:
        q.close()
    wait_http(host_port, WEB_MARKER)
    log("после восстановления из снимка контейнер снова отвечает по порту")

    # 4.5. Автозапуск и переименование (1A): контейнер с AutoStart=true должен
    #      сам подняться после сброса среды; имя сохраняется после перезапуска.
    auto_body = {
        "Image": REF_IMAGE,
        "AutoStart": True,
        "HostConfig": {"Mounts": [{"Type": "volume", "Source": "e2e-auto", "Target": "/data"}]},
    }
    status, response = docker_request(
        dport2, "POST", "/containers/create?name=stead-auto", auto_body, timeout=120
    )
    if status not in (200, 201):
        die(f"create stead-auto: HTTP {status}: {response[:400]!r}")
    auto_id = json.loads(response)["Id"]
    status, response = docker_request(dport2, "POST", f"/containers/{auto_id}/start", timeout=300)
    if status not in (204, 304):
        die(f"start stead-auto: HTTP {status}: {response[:300]!r}")
    status, response = docker_request(
        dport2, "POST", f"/containers/{auto_id}/rename?name=stead-auto-2", timeout=60
    )
    if status not in (200, 204):
        die(f"rename stead-auto: HTTP {status}: {response[:300]!r}")
    status, response = docker_request(dport2, "GET", f"/containers/{auto_id}/json", timeout=60)
    if status != 200 or json.loads(response).get("Name") != "/stead-auto-2":
        die(f"inspect после rename: HTTP {status}: {response[:300]!r}")
    log("контейнер stead-auto запущен и переименован в stead-auto-2")

    # 5. Штатный сброс среды: quiesce → flush → system_reset → cont.
    #    Как кнопка «Сбросить золотой снапшот»: контейнеры останавливаются
    #    штатно, диски сохраняются, после загрузки образ и контейнер на месте.
    log("делаю сброс среды (quiesce, flush, system_reset)")
    if control(cport2, "quiesce") != "ok":
        die("quiesce не вернул ok")
    mark = log_size()
    q = qmp_connect(qport2)
    try:
        q.command("stop")
        q.command("human-monitor-command", {"command-line": 'qemu-io "data" "flush"'})
        q.command("human-monitor-command", {"command-line": 'qemu-io "images" "flush"'})
        q.command("system_reset")
        q.command("cont")
    finally:
        q.close()
    reply = control(cport2, "go", timeout=int(os.environ.get("E2E_BOOT_TIMEOUT", "900")))
    if reply != "ok":
        die(f"после сброса ранний шлагбаум не принял go: {reply!r}")
    wait_log("docker отвечает", int(os.environ.get("E2E_BOOT_TIMEOUT", "900")), offset=mark)
    wait_docker(dport2)
    log("Docker ответил после сброса среды")
    assert_image_present(dport2, "после сброса")
    # Контейнер с AutoStart=true поднимается сам после загрузки гостя.
    auto_running = False
    deadline = time.time() + 180
    while time.time() < deadline:
        for item in list_containers(dport2):
            if item.get("Id") == auto_id and item.get("State") == "running":
                if item.get("Names", []) and "/stead-auto-2" not in item.get("Names", []):
                    die(f"имя контейнера после сброса не сохранилось: {item.get('Names')!r}")
                auto_running = True
                break
        if auto_running:
            break
        time.sleep(1)
    if not auto_running:
        die("контейнер с AutoStart=true не запустился сам после сброса среды")
    status, response = docker_request(dport2, "GET", f"/containers/{auto_id}/json", timeout=60)
    if status != 200 or json.loads(response).get("Name") != "/stead-auto-2":
        die(f"inspect после сброса: HTTP {status}: {response[:300]!r}")
    log("после сброса контейнер с AutoStart=true запустился сам, имя сохранилось")
    status, response = docker_request(dport2, "DELETE", f"/containers/{auto_id}?force=1", timeout=120)
    if status not in (200, 204):
        die(f"delete stead-auto: HTTP {status}: {response[:300]!r}")
    assert_container(dport2, cid, "", "после сброса")
    # После сброса QEMU перезагружен: проброс порта теряется, приложение
    # добавляет его заново по списку контейнеров, а контейнер перезапускает.
    q = qmp_connect(qport2)
    try:
        q.hmp(f"hostfwd_add net0 tcp:0.0.0.0:{host_port}-:{host_port}")
    finally:
        q.close()
    status, body = docker_request(dport2, "POST", f"/containers/{cid}/start", timeout=300)
    if status not in (204, 304):
        die(f"start после сброса: HTTP {status}: {body[:300]!r}")
    wait_http(host_port, WEB_MARKER)
    log("после сброса контейнер запущен и отвечает по порту")

    # 5.5. Удаление образа при работающем контейнере и автоскачивание образа
    #      гостем из реестра при его отсутствии (POST /images/create).
    log("удаляю образ при работающем контейнере")
    image = assert_image_present(dport2, "перед удалением образа при контейнере")
    image_id = image["Id"]
    status, body = docker_request(dport2, "DELETE", f"/images/{quote(image_id, safe='')}", timeout=120)
    if status != 200:
        die(f"delete image при контейнере: HTTP {status}: {body[:300]!r}")
    if any(image_id == item.get("Id") for item in list_images(dport2)):
        die("образ остался в списке после удаления при работающем контейнере")
    assert_container(dport2, cid, "exited", "после удаления образа")
    log("образ удалён, контейнер остановлен и остался в списке")

    log(f"скачиваю образ в guest из реестра: {REF_IMAGE}")
    pull_image(dport2, REF_IMAGE)
    assert_image_present(dport2, "после скачивания гостем")
    assert_container(dport2, cid, "exited", "после скачивания образа")
    status, body = docker_request(dport2, "POST", f"/containers/{cid}/start", timeout=300)
    if status not in (204, 304):
        die(f"start после повторного скачивания образа: HTTP {status}: {body[:300]!r}")
    wait_http(host_port, WEB_MARKER)
    log("образ скачан гостем, контейнер снова запущен и отвечает по порту")

    log("проверяю сеансы журнала, stats, follow, события и очистку (1B)")
    # Сеансы журнала запущенного контейнера.
    status, body = docker_request(dport2, "GET", f"/containers/{cid}/logs/sessions", timeout=60)
    if status != 200:
        die(f"logs/sessions: HTTP {status}: {body[:300]!r}")
    sessions_payload = json.loads(body)
    sessions = sessions_payload.get("sessions", [])
    if not sessions:
        die("logs/sessions: нет ни одного сеанса")
    if not any(item.get("running") for item in sessions):
        die(f"logs/sessions: активный сеанс не помечен running: {sessions!r}")
    if not sessions[0].get("startedAt"):
        die(f"logs/sessions: у сеанса нет startedAt: {sessions[0]!r}")
    session_id = sessions[0]["id"]

    # tail=all без видимого лимита 5000 строк и инкрементальное смещение.
    status, full_logs = docker_request(
        dport2, "GET", f"/containers/{cid}/logs?stdout=1&stderr=1&tail=all", timeout=60
    )
    if status != 200 or not full_logs.strip():
        die(f"logs tail=all: HTTP {status}: {full_logs[:200]!r}")
    status, session_logs = docker_request(
        dport2, "GET", f"/containers/{cid}/logs?stdout=1&stderr=1&tail=all&session={session_id}", timeout=60
    )
    if status != 200 or not session_logs.strip():
        die(f"logs session={session_id}: HTTP {status}: {session_logs[:200]!r}")
    status, from_zero = docker_request(
        dport2, "GET", f"/containers/{cid}/logs?stdout=1&stderr=1&offset=0", timeout=60
    )
    if status != 200 or not from_zero:
        die(f"logs offset=0: HTTP {status}: {from_zero[:200]!r}")
    if len(from_zero) > 10:
        status, from_offset = docker_request(
            dport2, "GET", f"/containers/{cid}/logs?stdout=1&stderr=1&offset=10", timeout=60
        )
        if status != 200 or from_offset != from_zero[10:]:
            die(f"logs offset=10 не совпал с хвостом offset=0: {from_offset[:100]!r} vs {from_zero[:100]!r}")
    log("журнал: tail=all, выбор сеанса и смещение offset работают")

    # Stats запущенного контейнера: память, CPU, сеть, uptime, pid.
    status, body = docker_request(dport2, "GET", f"/containers/{cid}/stats?stream=0", timeout=60)
    if status != 200:
        die(f"stats: HTTP {status}: {body[:300]!r}")
    stats = json.loads(body)
    if stats.get("state") != "running":
        die(f"stats: state не running: {stats.get('state')!r}")
    if (stats.get("memory_usage_bytes") or 0) <= 0:
        die(f"stats: memory_usage_bytes <= 0: {stats.get('memory_usage_bytes')!r}")
    if (stats.get("memory_limit_bytes") or 0) <= 0:
        die(f"stats: memory_limit_bytes <= 0: {stats.get('memory_limit_bytes')!r}")
    if (stats.get("uptime_seconds") or 0) <= 0:
        die(f"stats: uptime_seconds <= 0: {stats.get('uptime_seconds')!r}")
    if "cpu_percent" not in stats or (stats.get("pids_stats", {}).get("current") or 0) <= 0:
        die(f"stats: нет cpu_percent/pids_stats: {stats!r}")
    if not isinstance(stats.get("networks"), dict) or not stats["networks"]:
        die(f"stats: нет networks: {stats.get('networks')!r}")
    log(f"stats: память {stats['memory_usage_bytes']} Б, CPU {stats['cpu_percent']:.1f}%, uptime {stats['uptime_seconds']:.1f} с")

    # Follow журнала и завершение сеанса с кодом выхода.
    follow_body = {
        "Image": REF_IMAGE,
        "Cmd": ["sh", "-c", "echo follow-one; sleep 1; echo follow-two; sleep 1"],
        "AutoStart": False,
    }
    status, response = docker_request(
        dport2, "POST", "/containers/create?name=stead-follow", follow_body, timeout=120
    )
    if status not in (200, 201):
        die(f"create stead-follow: HTTP {status}: {response[:300]!r}")
    follow_id = json.loads(response)["Id"]
    status, response = docker_request(dport2, "POST", f"/containers/{follow_id}/start", timeout=300)
    if status not in (204, 304):
        die(f"start stead-follow: HTTP {status}: {response[:300]!r}")
    conn = http.client.HTTPConnection("127.0.0.1", dport2, timeout=30)
    try:
        conn.request("GET", f"/containers/{follow_id}/logs?follow=1&tail=all", headers={"Host": "docker"})
        resp = conn.getresponse()
        if resp.status != 200:
            die(f"logs follow: HTTP {resp.status}")
        followed = resp.read()
    finally:
        conn.close()
    if b"follow-one" not in followed or b"follow-two" not in followed:
        die(f"logs follow: не пришли обе строки: {followed[:300]!r}")
    deadline = time.time() + 20
    follow_session = None
    while time.time() < deadline:
        status, body = docker_request(dport2, "GET", f"/containers/{follow_id}/logs/sessions", timeout=60)
        if status == 200:
            items = json.loads(body).get("sessions", [])
            if items and items[0].get("endedAt") and items[0].get("exitCode") == 0 and not items[0].get("running"):
                follow_session = items[0]
                if (follow_session.get("durationMs") or 0) >= 1500:
                    break
        time.sleep(0.5)
    if not follow_session or (follow_session.get("durationMs") or 0) < 1500:
        die(f"logs follow: метаданные сеанса не завершены/неверны: {follow_session!r}")
    log(f"follow: строки получены, сеанс завершён с кодом 0 за {follow_session['durationMs']} мс")
    # Очистка одного сеанса и удаление контейнера.
    status, response = docker_request(
        dport2, "DELETE", f"/containers/{follow_id}/logs?session={follow_session['id']}", timeout=60
    )
    if status not in (200, 204):
        die(f"clear session: HTTP {status}: {response[:200]!r}")
    status, body = docker_request(dport2, "GET", f"/containers/{follow_id}/logs/sessions", timeout=60)
    if status != 200 or json.loads(body).get("sessions"):
        die(f"clear session: сеансы не удалены: {body[:200]!r}")
    docker_request(dport2, "DELETE", f"/containers/{follow_id}?force=1", timeout=60)

    # События: поток /events и история /_stead/events.
    status, body = docker_request(dport2, "GET", "/_stead/events?limit=100", timeout=60)
    if status != 200:
        die(f"/_stead/events: HTTP {status}: {body[:200]!r}")
    events = json.loads(body).get("events", [])
    actions = {item.get("Action") for item in events}
    if "create" not in actions or "start" not in actions:
        die(f"/_stead/events: нет create/start в журнале: {actions!r}")
    now = time.time()
    since_q = quote(f"{now - 3600:.3f}", safe="")
    until_q = quote(f"{now + 1:.3f}", safe="")
    status, body = docker_request(
        dport2, "GET", f"/events?since={since_q}&until={until_q}", timeout=60
    )
    if status != 200 or b'"Action":"create"' not in body or b'"Action":"start"' not in body:
        die(f"/events: HTTP {status}: {body[:300]!r}")
    filters_q = quote('{"event":["start"]}', safe="")
    status, body = docker_request(
        dport2, "GET", f"/events?since={since_q}&until={until_q}&filters={filters_q}", timeout=60
    )
    lines = [json.loads(line) for line in body.splitlines() if line.strip()]
    if not lines or any(item.get("Action") != "start" for item in lines):
        die(f"/events filters event=start: {lines[:3]!r}")
    log(f"события: история {len(events)} шт., поток и фильтр работают")

    # Настройки хранения журналов и очистка всех журналов.
    status, body = docker_request(dport2, "GET", "/_stead/logs", timeout=60)
    if status != 200:
        die(f"GET /_stead/logs: HTTP {status}: {body[:200]!r}")
    storage = json.loads(body)
    if storage.get("retentionDays") != 7 or storage.get("maxTotalBytes") != 200 * 1024 * 1024:
        die(f"/_stead/logs: значения по умолчанию не 7 дней/200 МБ: {storage!r}")
    status, body = docker_request(
        dport2, "POST", "/_stead/logs",
        {"retentionDays": 30, "maxTotalBytes": 500 * 1024 * 1024}, timeout=60,
    )
    if status != 200 or json.loads(body).get("retentionDays") != 30:
        die(f"POST /_stead/logs: HTTP {status}: {body[:200]!r}")
    status, body = docker_request(
        dport2, "POST", "/_stead/logs", {"retentionDays": -1}, timeout=60
    )
    if status != 400:
        die(f"POST /_stead/logs с -1: ожидали 400, получили {status}")
    status, body = docker_request(
        dport2, "POST", "/_stead/logs",
        {"retentionDays": 7, "maxTotalBytes": 200 * 1024 * 1024}, timeout=60,
    )
    if status != 200:
        die(f"POST /_stead/logs возврат умолчаний: HTTP {status}: {body[:200]!r}")
    status, body = docker_request(dport2, "DELETE", "/_stead/logs", timeout=60)
    if status != 200:
        die(f"DELETE /_stead/logs: HTTP {status}: {body[:200]!r}")
    if (json.loads(body).get("freedBytes") or 0) <= 0:
        die(f"DELETE /_stead/logs: freedBytes <= 0: {body[:200]!r}")
    status, body = docker_request(dport2, "GET", "/_stead/logs", timeout=60)
    if status != 200 or (json.loads(body).get("totalBytes") or 0) != 0:
        die(f"после очистки журналы не пусты: {body[:200]!r}")
    # После очистки JournalPath/контейнер не сломан: запрос к серверу пишет новый лог.
    wait_http(host_port, WEB_MARKER)
    status, body = docker_request(dport2, "GET", f"/containers/{cid}/logs?tail=all", timeout=60)
    if status != 200 or not body.strip():
        die(f"logs после очистки не пишутся заново: HTTP {status}: {body[:200]!r}")
    log("хранение журналов: настройки 7д/200МБ меняются, автоочистка и очистка всех журналов работают")

    # 6. Удаление контейнера и образа через Docker API + снятие hostfwd.
    log("удаляю контейнер")
    status, body = docker_request(dport2, "DELETE", f"/containers/{cid}?force=1", timeout=120)
    if status not in (200, 204):
        die(f"delete container: HTTP {status}: {body[:300]!r}")
    if any(item.get("Id") == cid for item in list_containers(dport2)):
        die("контейнер остался в списке после удаления")
    q = qmp_connect(qport2)
    try:
        q.hmp(f"hostfwd_remove net0 tcp:0.0.0.0:{host_port}")
    finally:
        q.close()
    log("контейнер удалён, hostfwd снят")

    image = assert_image_present(dport2, "перед удалением образа")
    image_id = image["Id"]
    status, body = docker_request(dport2, "DELETE", f"/images/{quote(image_id, safe='')}", timeout=120)
    if status != 200:
        die(f"delete image: HTTP {status}: {body[:300]!r}")
    if any(image_id == item.get("Id") for item in list_images(dport2)):
        die("образ остался в списке после удаления")
    log("образ удалён")

    log("E2E OK: подготовка образа на iPhone, контейнер с портом, снимок с работающим контейнером, "
        "сброс, журналы по сеансам/stats/события, удаление образов и контейнеров проверены")
    return 0


if __name__ == "__main__":
    code = 1
    try:
        code = main()
    except SystemExit as exc:
        code = exc.code if isinstance(exc.code, int) else 1
        raise
    finally:
        try:
            stop_vm()
        except Exception:
            pass
        if os.environ.get("E2E_KEEP") != "1":
            shutil.rmtree(TMP, ignore_errors=True)
        else:
            print(f"артефакты: {TMP}")
        sys.exit(code)
