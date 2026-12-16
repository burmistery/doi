#!/usr/bin/env python3
"""E2E: отдельный ext4-диск образов (/dev/vdc -> /var/lib/containerd) и
нативная установка тестового OCI-образа силами iPhone (тот же Swift-код
TestImageInstaller/Ext4LayerWriter/lwext4, что в приложении).

Сценарий (тот же, что кнопка в приложении):
  1. Разворачиваем guest/data/images из App/Resources (диск образов голый).
  2. Загружаем гостя; проверяем, что `docker image list` пуст — образа нет.
  3. `freeze`: демоны остановлены, vdc размонтирован; QMP stop.
  4. `steadimagetool layout` кладёт OCI-расклад в /steady-oci на images.img.
  5. QMP cont, `stage`: containerd без dockerd импортирует образ
     (`ctr images import --no-unpack`) и пишет карту снапшотов.
  6. QMP stop; `steadimagetool apply`: lwext4 пишет 3 слоя в fs снапшотов.
  7. QMP cont, `thaw`; проверяем живой `docker image list` (`/images/json`)
     и запускаем контейнер: файлы всех слоёв и whiteout.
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

ROOT = Path(__file__).resolve().parent.parent
RES = ROOT / "App" / "Resources"
CANON_REF = os.environ.get("E2E_REF", "docker.io/library/stead-test:latest")
IMAGE_ARCHIVE = Path(os.environ.get("E2E_IMAGE", str(RES / "test-oci.tar")))
TOOL = ROOT / ".build" / "debug" / "steadimagetool"
CHECK_CMD = os.environ.get("E2E_CHECK_CMD", (
    "test ! -e /app/old.txt && "
    'test "$(cat /app/keep.txt)" = keep-middle && '
    'test "$(cat /app/mid.txt)" = mid-layer && '
    'test "$(cat /app/new.txt)" = new-top && '
    'test "$(cat /etc/stead-top.txt)" = top-layer && '
    "echo ext4-images-ok"
))


def log(msg: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] ==> {msg}", flush=True)


def die(msg: str) -> None:
    print(f"FAIL: {msg}", file=sys.stderr, flush=True)
    tail_logs()
    sys.exit(1)


TMP = Path(tempfile.mkdtemp(prefix="stead-ext4-images-", dir=os.environ.get("TMPDIR", "/tmp")))
LOG = TMP / "console.log"
PID = None


def tail_logs() -> None:
    if LOG.exists():
        text = LOG.read_text(errors="replace").splitlines()
        print("--- console tail ---", file=sys.stderr)
        for line in text[-60:]:
            print(line, file=sys.stderr)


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
    return p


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


def log_size() -> int:
    return LOG.stat().st_size if LOG.exists() else 0


def control(port: int, command: str, timeout: float = 600) -> str:
    deadline = time.time() + timeout
    last = ""
    while time.time() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=10) as s:
                s.settimeout(30)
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


def qmp(port: int, command: str) -> None:
    for attempt in range(30):
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=10) as s:
                s.settimeout(10)
                f = s.makefile("rwb", buffering=0)
                f.readline()  # greeting
                f.write(b'{"execute":"qmp_capabilities"}\n')
                f.readline()
                f.write(json.dumps({"execute": command}).encode() + b"\n")
                line = f.readline().decode()
                if '"return"' in line:
                    return
                if '"error"' in line:
                    die(f"QMP {command}: {line}")
        except OSError:
            time.sleep(1)
    die(f"QMP {command}: не подключился")


def qmp_commands(port: int, commands: list[dict]) -> None:
    """Одна QMP-сессия для последовательности команд (stop, flush, reset, cont)."""
    with socket.create_connection(("127.0.0.1", port), timeout=10) as s:
        s.settimeout(30)
        with s.makefile("rwb", buffering=0) as f:
            f.readline()  # greeting
            f.write(b'{"execute":"qmp_capabilities"}\n')
            _qmp_read_response(f, "qmp_capabilities")
            for command in commands:
                f.write(json.dumps(command).encode() + b"\n")
                response = _qmp_read_response(f, command["execute"])
                value = response.get("return", "")
                if command["execute"] == "human-monitor-command" and value:
                    die(f"QMP hmp {command['arguments']['command-line']}: {value!r}")


def _qmp_read_response(f, name: str) -> dict:
    while True:
        line = f.readline().decode()
        if not line:
            die(f"QMP {name}: соединение закрыто")
            raise SystemExit(1)
        try:
            message = json.loads(line)
        except json.JSONDecodeError:
            die(f"QMP {name}: {line!r}")
            raise SystemExit(1)
        if "return" in message:
            return message
        if "error" in message:
            die(f"QMP {name}: {message['error']}")
        # события (RESET и т. п.) пропускаем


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


def docker_request(port: int, method: str, path: str, body: dict | None = None, timeout: int = 300) -> tuple[int, bytes]:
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


def main() -> int:
    global PID, LOG

    qemu = find_qemu()
    if not TOOL.exists():
        die(f"нет {TOOL} (swift build --product steadimagetool)")
    for name in [
        "vmlinuz", "initramfs-virt", "guest.img.zlib",
        "data.img.zlib", "data.img.map.json", "images.img.zlib",
        "images.img.map.json",
    ]:
        if not (RES / name).is_file():
            die(f"нет ресурса {RES / name} (собери ./scripts/prepare-guest.sh)")
    if not IMAGE_ARCHIVE.is_file():
        die(f"нет архива образа {IMAGE_ARCHIVE}")

    log(f"разворачиваю ресурсы в {TMP}")
    run(["python3", str(ROOT / "scripts/guest-unpack.py"), str(RES), str(TMP / "guest")])
    guest = TMP / "guest"
    images_img = guest / "images.img"
    data_img = guest / "data.img"

    bios = os.environ.get("GUEST_SMOKE_BIOS", str(RES / "bios"))
    if not os.path.isdir(bios):
        bios = str(Path.home() / ".cache/stead/engine/bios")
    if not os.path.isdir(bios):
        die(f"нет BIOS: {bios}")

    dport, cport, qport = fast_port(), fast_port(), fast_port()
    netdev = (
        f"user,id=net0,hostfwd=tcp:127.0.0.1:{dport}-:2375,"
        f"hostfwd=tcp:127.0.0.1:{cport}-:2376"
    )
    tcg_thread = os.environ.get("E2E_TCG_THREAD", "single")
    args = [
        qemu, "-M", "virt", "-cpu", "max", "-accel", f"tcg,thread={tcg_thread}", "-smp", "2", "-m", "1024",
        "-nographic", "-monitor", "none",
        "-kernel", str(RES / "vmlinuz"),
        "-initrd", str(RES / "initramfs-virt"),
        "-append", "console=ttyAMA0 root=/dev/vda rw loglevel=7",
        "-drive", f"file={guest / 'guest.img'},if=virtio,format=raw,cache=writeback,id=root",
        "-drive", f"file={data_img},if=virtio,format=raw,cache=writeback,id=data",
        "-drive", f"file={images_img},if=virtio,format=raw,cache=writeback,id=images",
        "-netdev", netdev,
        "-device", "virtio-net-pci,netdev=net0",
        "-qmp", f"tcp:127.0.0.1:{qport},server=on,wait=off",
        "-L", bios,
    ]
    log("запускаю ВМ с голым ext4-диском образов; ждём Docker")
    with LOG.open("wb") as out:
        PID = subprocess.Popen(args, stdout=out, stderr=subprocess.STDOUT)
    wait_log("docker отвечает", int(os.environ.get("E2E_BOOT_TIMEOUT", "900")))
    wait_docker(dport)
    log("Docker ответил; проверяю, что docker image list пуст (голый ext4)")
    status, body = docker_request(dport, "GET", "/images/json", timeout=60)
    if status != 200:
        die(f"docker image list до установки: HTTP {status}: {body[:200]!r}")
    try:
        listed = json.loads(body)
    except ValueError:
        listed = []
    if listed:
        die(f"на голом диске уже есть образы: {body[:300]!r}")
    log(f"docker image list до установки: {body.decode(errors='replace')}")

    log("freeze: останавливаю Docker/containerd в госте и размонтирую vdc")
    if control(cport, "freeze") != "ok":
        die("freeze не вернул ok")
    wait_log("stead: freeze: ready", 60)
    log("QMP stop (ВМ на паузе)")
    qmp(qport, "stop")

    log(f"кладу OCI-расклад на диск образов (lwext4, iPhone-сторона): {IMAGE_ARCHIVE}")
    res = run([str(TOOL), "layout", str(images_img), str(IMAGE_ARCHIVE)])
    print(res.stdout.strip(), flush=True)

    log("QMP cont и stage: containerd без dockerd регистрирует образ и пишет карту")
    qmp(qport, "cont")
    if control(cport, "stage") != "ok":
        die("stage не вернул ok")
    wait_log("stead: stage: ready", 300)
    qmp(qport, "stop")

    log("нативная распаковка слоёв в ext4 силами iPhone-кода (lwext4)")
    res = run([str(TOOL), "apply", str(images_img), str(IMAGE_ARCHIVE)], timeout=600)
    print(res.stdout.strip(), flush=True)
    if "образ установлен" not in res.stdout:
        die("TestImageInstaller.apply не отчитался об установке")

    log("e2fsck после записи слоёв")
    fsck = subprocess.run(["e2fsck", "-fn", str(images_img)], text=True, capture_output=True)
    print(fsck.stdout.strip(), flush=True)
    if fsck.returncode >= 4:
        die(f"e2fsck images.img: код {fsck.returncode}")

    log("QMP cont и thaw")
    qmp(qport, "cont")
    if control(cport, "thaw") != "ok":
        die("thaw не вернул ok")
    wait_log("stead: thaw: ready", 300, offset=0)
    # После thaw ждём снова ответ Docker (новый заход dockerd).
    wait_docker(dport)

    status, body = docker_request(dport, "GET", "/images/json", timeout=60)
    if status != 200 or CANON_REF.encode() not in body:
        die(f"Docker не видит образ: HTTP {status}: {body[:200]!r}")
    log(f"docker image list после установки: {body.decode(errors='replace')}")
    log("Docker видит образ в /images/json")

    log("запускаю контейнер и проверяю файлы слоёв/whiteout")
    status, body = docker_request(
        dport, "POST", "/containers/create?name=stead-e2e",
        {"Image": CANON_REF, "Entrypoint": ["/bin/sh"], "Cmd": ["-c", CHECK_CMD]},
        timeout=60,
    )
    if status not in (200, 201):
        die(f"create: HTTP {status}: {body[:300]!r}")
    cid = json.loads(body)["Id"]
    status, body = docker_request(dport, "POST", f"/containers/{cid}/start", timeout=300)
    if status not in (204, 304):
        die(f"start: HTTP {status}: {body[:300]!r}")
    status, body = docker_request(dport, "POST", f"/containers/{cid}/wait", timeout=600)
    if status != 200:
        die(f"wait: HTTP {status}: {body[:300]!r}")
    status, logs = docker_request(dport, "GET", f"/containers/{cid}/logs?stdout=1&stderr=1", timeout=60)
    if b"ext4-images-ok" not in logs:
        die(f"контейнер не прошёл проверку: HTTP {status}: {logs[:500]!r}")
    if os.environ.get("E2E_REBOOT") != "1":
        docker_request(dport, "DELETE", f"/containers/{cid}?force=1", timeout=60)
    log("E2E OK: образ на отдельном ext4 виден Docker, слои записаны iPhone-кодом, контейнер работает")

    if os.environ.get("E2E_REBOOT") == "1":
        log("перезапускаю гостя на тех же дисках: образ и контейнер должны пережить холодную загрузку")
        # Ровно как в приложении при сбросе золотого снапшота: пауза, сброс
        # кэшей QEMU на data/images, system_reset и cont в том же процессе.
        mark = log_size()
        # Как stead_qemu_pause: сначала просим гостя сделать sync, чтобы
        # недописанные блоки (логи контейнера, метаданные Docker) дошли до диска.
        if control(cport, "sync") != "ok":
            die("sync гостя перед перезапуском не подтверждён")
        qmp_commands(qport, [
            {"execute": "stop"},
            {
                "execute": "human-monitor-command",
                "arguments": {"command-line": 'qemu-io "data" "flush"'},
            },
            {
                "execute": "human-monitor-command",
                "arguments": {"command-line": 'qemu-io "images" "flush"'},
            },
            {"execute": "system_reset"},
            {"execute": "cont"},
        ])
        wait_log("docker отвечает", int(os.environ.get("E2E_BOOT_TIMEOUT", "900")), offset=mark)
        wait_docker(dport)
        status, body = docker_request(dport, "GET", "/images/json", timeout=60)
        if status != 200 or CANON_REF.encode() not in body:
            die(f"после перезапуска Docker не видит образ: HTTP {status}: {body[:200]!r}")
        log(f"после перезапуска docker image list: {body.decode(errors='replace')}")
        # Контейнер, созданный до перезапуска, лежит на data.img: после
        # холодной загрузки Docker должен его помнить и отдавать его логи.
        status, body = docker_request(dport, "GET", "/containers/json?all=1", timeout=60)
        if status != 200 or cid.encode() not in body:
            die(f"после перезапуска пропал контейнер {cid}: HTTP {status}: {body[:400]!r}")
        log("после перезапуска контейнер stead-e2e сохранился")
        status, logs = docker_request(dport, "GET", f"/containers/{cid}/logs?stdout=1&stderr=1", timeout=60)
        if b"ext4-images-ok" not in logs:
            die(f"логи контейнера после перезапуска не сохранились: HTTP {status}: {logs[:500]!r}")
        docker_request(dport, "DELETE", f"/containers/{cid}?force=1", timeout=60)
        status, body = docker_request(
            dport, "POST", "/containers/create?name=stead-e2e-reboot",
            {"Image": CANON_REF, "Entrypoint": ["/bin/sh"], "Cmd": ["-c", CHECK_CMD]},
            timeout=60,
        )
        if status not in (200, 201):
            die(f"перезапуск create: HTTP {status}: {body[:300]!r}")
        cid = json.loads(body)["Id"]
        status, body = docker_request(dport, "POST", f"/containers/{cid}/start", timeout=300)
        if status not in (204, 304):
            die(f"перезапуск start: HTTP {status}: {body[:300]!r}")
        status, body = docker_request(dport, "POST", f"/containers/{cid}/wait", timeout=600)
        if status != 200:
            die(f"перезапуск wait: HTTP {status}: {body[:300]!r}")
        status, logs = docker_request(dport, "GET", f"/containers/{cid}/logs?stdout=1&stderr=1", timeout=60)
        if b"ext4-images-ok" not in logs:
            die(f"контейнер после перезапуска не прошёл проверку: HTTP {status}: {logs[:500]!r}")
        docker_request(dport, "DELETE", f"/containers/{cid}?force=1", timeout=60)
        log("E2E REBOOT OK: образ на images.img пережил перезапуск ВМ")

    log("останавливаю ВМ")
    if PID.poll() is None:
        PID.terminate()
        try:
            PID.wait(timeout=15)
        except subprocess.TimeoutExpired:
            PID.kill()
            PID.wait(timeout=10)
    return 0


if __name__ == "__main__":
    try:
        code = main()
    finally:
        if PID is not None and PID.poll() is None:
            PID.kill()
        if os.environ.get("E2E_KEEP") != "1":
            shutil.rmtree(TMP, ignore_errors=True)
        else:
            print(f"артефакты: {TMP}")
    sys.exit(code)
