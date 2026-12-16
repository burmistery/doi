#!/usr/bin/env python3
"""E2E целевого сценария Docker-управления Stead на Linux/QEMU.

Повторяет то, что делает приложение (без SwiftUI):
  1. Тянет образ из Docker Hub через Docker API (как кнопка «Скачать»).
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
PULL_FROM = os.environ.get("E2E_PULL_FROM", "nginx")
PULL_TAG = os.environ.get("E2E_PULL_TAG", "alpine")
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


def pull_image(dport: int, repository: str, tag: str) -> None:
    log(f"скачиваю образ через Docker API: {repository}:{tag} (platform=linux/arm64)")
    conn = http.client.HTTPConnection("127.0.0.1", dport, timeout=300)
    try:
        path = (
            "/images/create?fromImage=" + quote(repository, safe="")
            + "&tag=" + quote(tag, safe="")
            + "&platform=" + quote("linux/arm64", safe="")
        )
        conn.request("POST", path, headers={"Host": "docker"})
        resp = conn.getresponse()
        if resp.status != 200:
            die(f"pull: HTTP {resp.status}: {resp.read()[:300]!r}")
        status = None
        last_print = 0.0
        buffer = b""
        while True:
            chunk = resp.read(8192)
            if not chunk:
                break
            buffer += chunk
            while b"\n" in buffer:
                line, buffer = buffer.split(b"\n", 1)
                if not line.strip():
                    continue
                try:
                    obj = json.loads(line)
                except json.JSONDecodeError:
                    continue
                if "error" in obj or "errorDetail" in obj:
                    die(f"pull вернул ошибку: {line[:500]!r}")
                if obj.get("status"):
                    status = obj["status"]
                if time.time() - last_print > 10:
                    detail = obj.get("progressDetail") or {}
                    if detail:
                        log(f"  pull: {status} {detail.get('current')}/{detail.get('total')}")
                    elif status:
                        log(f"  pull: {status}")
                    last_print = time.time()
        if buffer.strip():
            try:
                obj = json.loads(buffer)
                if "error" in obj:
                    die(f"pull вернул ошибку: {buffer[:500]!r}")
            except json.JSONDecodeError:
                pass
        log(f"pull завершён (последний статус: {status})")
    finally:
        conn.close()


def load_image_archive(dport: int, archive: Path) -> None:
    log(f"загружаю образ из docker-archive (наш OCI → DockerArchive): {archive.name} ({archive.stat().st_size // (1 << 20)} МБ)")
    conn = http.client.HTTPConnection("127.0.0.1", dport, timeout=900)
    try:
        conn.request(
            "POST",
            "/images/load?quiet=1",
            body=archive.read_bytes(),
            headers={"Host": "docker", "Content-Type": "application/x-tar"},
        )
        resp = conn.getresponse()
        body = resp.read()
        status = resp.status
    finally:
        conn.close()
    if status != 200:
        die(f"images/load: HTTP {status}: {body[:500]!r}")
    for line in body.splitlines():
        if not line.strip():
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if "error" in obj or "errorDetail" in obj:
            die(f"images/load вернул ошибку: {line[:500]!r}")
    log("образ загружен в Docker из архива")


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

    dport, cport, qport = fast_port(), fast_port(), fast_port()
    log("запускаю ВМ; ждём Docker")
    start_vm(guest, bios, dport, cport, qport)
    wait_log("docker отвечает", int(os.environ.get("E2E_BOOT_TIMEOUT", "900")))
    wait_docker(dport)
    log(f"Docker ответил (API {dport}, control {cport}, QMP {qport})")

    if list_images(dport):
        log("на диске образов уже есть образы — начинаю с ними")

    # 1. Скачивание образа через Docker API (или загрузка архива, который
    #    приложение собрало из своего OCI-хранилища).
    archive = os.environ.get("E2E_IMAGE_ARCHIVE")
    if archive:
        load_image_archive(dport, Path(archive))
    else:
        pull_image(dport, PULL_FROM, PULL_TAG)
    assert_image_present(dport, "после скачивания")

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
    wait_log("docker отвечает", int(os.environ.get("E2E_BOOT_TIMEOUT", "900")), offset=mark)
    wait_docker(dport2)
    log("Docker ответил после сброса среды")
    assert_image_present(dport2, "после сброса")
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

    log("E2E OK: скачивание, контейнер с портом, снимок с работающим контейнером, "
        "сброс, удаление образов и контейнеров проверены")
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
