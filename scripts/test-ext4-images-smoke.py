#!/usr/bin/env python3
"""E2E: отдельный ext4-диск образов (/dev/vdc -> /var/lib/containerd) и
нативная установка тестового OCI-образа силами iPhone (тот же Swift-код
TestImageInstaller/Ext4LayerWriter/lwext4, что в приложении).

Сценарий:
  1. Разворачиваем guest/data/images из App/Resources.
  2. `steadimagetool layout` кладёт OCI-расклад в /steady-oci на images.img.
  3. Загружаем гостя: stead-images монтирует vdc, containerd импортирует
     образ без распаковки (`ctr images import --no-unpack`), stead-snapshots
     создаёт пустые снапшоты с ключом=chainID и карту, dockerd отвечает.
  4. `freeze`: демоны остановлены, vdc размонтирован; QMP stop.
  5. `steadimagetool apply`: lwext4 читает карту и пишет 3 слоя в fs снапшотов.
  6. QMP cont, `thaw`; dockerd снова отвечаешь и запускает контейнер:
     проверяем файлы всех слоёв и whiteout.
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
CANON_REF = "docker.io/library/stead-test:latest"
TOOL = ROOT / ".build" / "debug" / "steadimagetool"
CHECK_CMD = (
    "test ! -e /app/old.txt && "
    'test "$(cat /app/keep.txt)" = keep-middle && '
    'test "$(cat /app/mid.txt)" = mid-layer && '
    'test "$(cat /app/new.txt)" = new-top && '
    'test "$(cat /etc/stead-top.txt)" = top-layer && '
    "echo ext4-images-ok"
)


def log(msg: str) -> None:
    print(f"==> {msg}", flush=True)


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


def run(cmd: list[str], check: bool = True, timeout: int = 900) -> subprocess.CompletedProcess:
    print("    " + " ".join(str(c) for c in cmd), flush=True)
    return subprocess.run(cmd, check=check, timeout=timeout, text=True, capture_output=True)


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


def main() -> int:
    global PID

    qemu = find_qemu()
    if not TOOL.exists():
        die(f"нет {TOOL} (swift build --product steadimagetool)")
    for name in [
        "vmlinuz", "initramfs-virt", "guest.img.zlib",
        "data.img.zlib", "data.img.map.json", "images.img.zlib",
        "images.img.map.json", "test-oci.tar",
    ]:
        if not (RES / name).is_file():
            die(f"нет ресурса {RES / name} (собери ./scripts/prepare-guest.sh)")

    log(f"разворачиваю ресурсы в {TMP}")
    run(["python3", str(ROOT / "scripts/guest-unpack.py"), str(RES), str(TMP / "guest")])
    guest = TMP / "guest"
    images_img = guest / "images.img"
    data_img = guest / "data.img"

    log("кладy OCI-расклад на диск образов (lwext4, iPhone-сторона)")
    res = run([str(TOOL), "layout", str(images_img), str(RES / "test-oci.tar")])
    print(res.stdout.strip(), flush=True)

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
    args = [
        qemu, "-M", "virt", "-cpu", "max", "-accel", "tcg,thread=single", "-smp", "2", "-m", "1024",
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
    log("запускаю ВМ; ждём первый подъём Docker с регистрацией образа")
    with LOG.open("wb") as out:
        PID = subprocess.Popen(args, stdout=out, stderr=subprocess.STDOUT)
    wait_log("docker отвечает", int(os.environ.get("E2E_BOOT_TIMEOUT", "900")))
    log("Docker ответил; проверяю импорт образа и снапшоты")
    # Даём образу шанс зарегистрироваться и карте закрыться до freeze.
    wait_log("снапшоты: цепочки снапшотов: образов 1", 60)

    log("freeze: останавливаю Docker/containerd в госте и размонтирую vdc")
    if control(cport, "freeze") != "ok":
        die("freeze не вернул ok")
    wait_log("stead: freeze: ready", 60)
    log("QMP stop (ВМ на паузе)")
    qmp(qport, "stop")

    log("нативная распаковка слоёв в ext4 силами iPhone-кода (lwext4)")
    res = run([str(TOOL), "apply", str(images_img), str(RES / "test-oci.tar")], timeout=600)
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
    off = log_size()
    wait_log("stead: thaw: ready", 300, offset=0)
    # После thaw ждём снова ответ Docker (новый заход dockerd).
    deadline = time.time() + 900
    while time.time() < deadline:
        try:
            status, _ = docker_request(dport, "GET", "/_ping", timeout=10)
            if status == 200:
                break
        except OSError:
            pass
        time.sleep(3)
    else:
        die("Docker не поднялся после thaw")

    status, body = docker_request(dport, "GET", "/images/json", timeout=60)
    if status != 200 or b"stead-test" not in body:
        die(f"Docker не видит образ: HTTP {status}: {body[:200]!r}")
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
    docker_request(dport, "DELETE", f"/containers/{cid}?force=1", timeout=60)
    log("E2E OK: образ на отдельном ext4 виден Docker, слои записаны iPhone-кодом, контейнер работает")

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
