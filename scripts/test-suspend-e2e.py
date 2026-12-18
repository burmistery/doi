#!/usr/bin/env python3
"""E2E выключения/включения ВМ в одном процессе QEMU (Linux/QEMU, без SwiftUI).

Проверяет сценарий, который ломался на iPhone (вылет при повторном включении):
  1. Холодная загрузка, ранний шлагбаум, golden (snapshot-save в qcow2-диске
     состояния + vmstate.bin через migrate в том же порядке, что приложение).
  2. Три цикла «выключить → включить» без перезапуска QEMU: quiesce → пауза →
     flush → snapshot-load golden в том же процессе → cont → go → Docker API.
  3. В одном из циклов images.img правится с iPhone-стороны (containerd-sync)
     при выключенной ВМ; после включения образ обязан быть виден Docker.
  4. Файл golden state.qcow2 после трёх snapshot-load не изменяется.

QEMU: `QEMU_SYSTEM_AARCH64` или qemu-system-aarch64 в PATH.
OCI-расклад для проверки правки images.img: необязательный `SUSPEND_E2E_LAYOUT`.
"""

from __future__ import annotations

import http.client
import json
import os
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
RES = ROOT / "App" / "Resources"
TOOL = ROOT / ".build" / "debug" / "steadimagetool"
if not TOOL.exists():
    TOOL = ROOT / ".build" / "out" / "Products" / "Debug-linux-x86_64" / "steadimagetool"


def log(msg: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] ==> {msg}", flush=True)


def die(msg: str) -> None:
    print(f"FAIL: {msg}", file=sys.stderr, flush=True)
    raise SystemExit(1)


def find_qemu() -> str:
    q = os.environ.get("QEMU_SYSTEM_AARCH64")
    if q and os.access(q, os.X_OK):
        return q
    found = shutil.which("qemu-system-aarch64")
    if found:
        return found
    die("не найден qemu-system-aarch64 (задайте QEMU_SYSTEM_AARCH64)")
    return ""


def fast_port() -> int:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port if port >= 20000 else fast_port()


class QMP:
    def __init__(self, port: int):
        deadline = time.time() + 30
        while True:
            try:
                self.sock = socket.create_connection(("127.0.0.1", port), timeout=10)
                break
            except OSError:
                if time.time() > deadline:
                    raise
                time.sleep(0.5)
        self.sock.settimeout(60)
        self.f = self.sock.makefile("rwb", buffering=0)
        self.f.readline()
        self.raw("qmp_capabilities")

    def raw(self, name: str, arguments: dict | None = None):
        payload: dict = {"execute": name}
        if arguments is not None:
            payload["arguments"] = arguments
        self.f.write(json.dumps(payload).encode() + b"\n")
        while True:
            line = self.f.readline().decode()
            if not line:
                raise RuntimeError(f"QMP {name}: соединение закрыто")
            msg = json.loads(line)
            if "event" in msg:
                continue
            if "error" in msg:
                raise RuntimeError(f"QMP {name}: {msg['error']}")
            return msg.get("return")

    def wait_job(self, job_id: str, timeout: float = 60) -> None:
        deadline = time.time() + timeout
        while time.time() < deadline:
            jobs = self.raw("query-jobs") or []
            for job in jobs:
                if job.get("id") == job_id and job.get("status") == "concluded":
                    error = job.get("error")
                    self.raw("job-dismiss", {"id": job_id})
                    if error:
                        raise RuntimeError(f"job {job_id}: {error}")
                    return
            time.sleep(0.2)
        raise RuntimeError(f"job {job_id}: таймаут")


def control(port: int, command: str, timeout: int = 900) -> str:
    deadline = time.time() + timeout
    last = ""
    while time.time() < deadline:
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=10) as s:
                s.settimeout(60)
                s.sendall((command + "\n").encode())
                line = s.recv(256).decode(errors="replace").splitlines()[0].strip()
                if line:
                    return line
        except OSError as exc:
            last = str(exc)
        time.sleep(1)
    raise RuntimeError(f"control {command}: нет ответа ({last})")


def docker_get(port: int, path: str, timeout: int = 600) -> tuple[int, bytes]:
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    try:
        conn.request("GET", path)
        resp = conn.getresponse()
        return resp.status, resp.read()
    finally:
        conn.close()


def docker_ping(port: int, timeout: int = 600) -> None:
    deadline = time.time() + timeout
    last = ""
    while time.time() < deadline:
        try:
            status, _ = docker_get(port, "/_ping", timeout=10)
            if status == 200:
                return
            last = f"HTTP {status}"
        except OSError as exc:
            last = str(exc)
        time.sleep(1)
    raise RuntimeError(f"Docker API не ответил: {last}")


def docker_images(port: int) -> list[dict]:
    status, body = docker_get(port, "/images/json")
    if status != 200:
        raise RuntimeError(f"images/json: HTTP {status}: {body[:200]!r}")
    return json.loads(body)


def create_state_qcow2(path: Path) -> None:
    """Такой же пустой qcow2 v3, как StateDisk.create в SteadCore."""
    cluster = 65536
    size = 256 * 1024 * 1024
    clusters = size // cluster
    l1_size = max(1, (clusters + (cluster // 8) - 1) // (cluster // 8))
    data = bytearray(cluster * 4)
    struct.pack_into(
        ">4sIQIIQIIQQIIQ",
        data,
        0,
        b"QFI\xfb", 3, 0, 0, 16, size, 0, l1_size,
        3 * cluster, 1 * cluster, 1, 0, 0,
    )
    struct.pack_into(">QQQII", data, 72, 0, 0, 0, 4, 104)
    struct.pack_into(">Q", data, cluster, 2 * cluster)
    struct.pack_into(">HHHH", data, 2 * cluster, 1, 1, 1, 1)
    path.write_bytes(data)


def main() -> int:
    qemu = find_qemu()
    for name in (
        "vmlinuz", "initramfs-virt", "guest.img.zlib",
        "data.img.zlib", "data.img.map.json",
        "images.img.zlib", "images.img.map.json",
    ):
        if not (RES / name).is_file():
            die(f"нет ресурса {RES / name} (собери ./scripts/prepare-guest.sh)")
    bios = RES / "bios"
    if not bios.is_dir():
        die(f"нет BIOS: {bios}")
    if not TOOL.exists():
        die(f"нет {TOOL} (swift build --product steadimagetool)")

    temp_root = os.environ.get("TMPDIR", "/tmp")
    tmp = Path(tempfile.mkdtemp(prefix="stead-suspend-", dir=temp_root))
    log(f"временный каталог {tmp}")
    proc: subprocess.Popen | None = None
    try:
        guest = tmp / "guest"
        log("разворачиваю ресурсы гостя")
        subprocess.run(
            ["python3", str(ROOT / "scripts" / "guest-unpack.py"), str(RES), str(guest)],
            check=True,
        )
        work_state = tmp / "state-work.qcow2"
        golden_state = tmp / "golden-state.qcow2"
        console = tmp / "console.log"
        create_state_qcow2(work_state)

        layout = os.environ.get("SUSPEND_E2E_LAYOUT")
        layout_ready = bool(layout) and (Path(layout) / "index.json").is_file()

        dport, cport, qport = fast_port(), fast_port(), fast_port()
        args = [
            qemu, "-M", "virt", "-cpu", "max", "-accel", "tcg,thread=single",
            "-smp", "2", "-m", "1024", "-nographic", "-monitor", "none",
            "-kernel", str(RES / "vmlinuz"),
            "-initrd", str(RES / "initramfs-virt"),
            "-append", "console=ttyAMA0 root=/dev/vda rw loglevel=7",
            "-drive", f"file={guest / 'guest.img'},if=virtio,format=raw,cache=writeback,id=root",
            "-drive", f"file={guest / 'data.img'},if=virtio,format=raw,cache=writeback,id=data",
            "-drive", f"file={guest / 'images.img'},if=virtio,format=raw,cache=writeback,id=images",
            "-drive", f"file={work_state},if=virtio,format=qcow2,cache=writeback,node-name=qemukitstate",
            "-netdev",
            f"user,id=net0,hostfwd=tcp:127.0.0.1:{dport}-:2375,hostfwd=tcp:127.0.0.1:{cport}-:2376",
            "-device", "virtio-net-pci,netdev=net0",
            "-qmp", f"tcp:127.0.0.1:{qport},server=on,wait=off",
            "-L", str(bios),
        ]
        log("запускаю QEMU (один процесс на все циклы)")
        with console.open("wb") as out:
            proc = subprocess.Popen(args, stdout=out, stderr=subprocess.STDOUT)
        q = QMP(qport)

        log("жду ранний шлагбаум и снимаю golden (snapshot-save → migrate)")
        if control(cport, "ping") != "ready":
            die("ping != ready")
        q.raw("stop")
        q.raw("snapshot-save", {
            "job-id": "save-golden", "tag": "golden",
            "vmstate": "qemukitstate", "devices": ["qemukitstate"],
        })
        q.wait_job("save-golden")
        shutil.copyfile(work_state, golden_state)
        vmstate = tmp / "vmstate.bin"
        q.raw("migrate", {"uri": f"file:{vmstate}"})
        deadline = time.time() + 120
        while time.time() < deadline:
            migration = q.raw("query-migrate") or {}
            status = migration.get("status")
            if status == "completed":
                break
            if status in ("failed", "cancelled"):
                die(f"migrate: {status}: {migration}")
            time.sleep(0.3)
        else:
            die("migrate не завершился за 120 с")
        if not vmstate.read_bytes().startswith(b"QEVM"):
            die("vmstate.bin не начинается с QEVM")
        q.raw("cont")
        if control(cport, "go") != "ok":
            die("go не принят")
        docker_ping(dport)
        log("Docker готов (холодная загрузка)")

        golden_before = golden_state.read_bytes()
        for cycle in range(1, 4):
            log(f"--- цикл выключение/включение {cycle}")
            if control(cport, "quiesce") != "ok":
                die("quiesce не вернул ok")
            q.raw("stop")
            for disk in ("root", "data", "images"):
                q.raw("human-monitor-command", {
                    "command-line": f'qemu-io "{disk}" "flush"',
                })
            if cycle == 1 and layout_ready:
                log("правлю images.img с iPhone-стороны при паузе (containerd-sync)")
                subprocess.run(
                    [str(TOOL), "containerd-sync", str(guest / "images.img"), str(layout)],
                    check=True, stdout=subprocess.DEVNULL,
                )
            q.raw("snapshot-load", {
                "job-id": f"load-{cycle}", "tag": "golden",
                "vmstate": "qemukitstate", "devices": ["qemukitstate"],
            })
            q.wait_job(f"load-{cycle}")
            state = q.raw("query-status").get("status")
            if state != "paused":
                die(f"после snapshot-load статус {state}, ждали paused")
            q.raw("cont")
            if control(cport, "ping", timeout=120) != "ready":
                die("ping после snapshot-load")
            if control(cport, "go") != "ok":
                die("go после snapshot-load")
            docker_ping(dport)
            if cycle == 1 and layout_ready:
                tags = [
                    tag
                    for image in docker_images(dport)
                    for tag in (image.get("RepoTags") or [])
                ]
                if "nginx:alpine" not in tags:
                    die(f"образ, разложенный на iPhone при паузе, не виден Docker: {tags}")
                log("образ nginx:alpine, разложенный при паузе, виден Docker")
            if proc.poll() is not None:
                die("процесс QEMU завершился")
            log(f"цикл {cycle}: Docker готов, процесс QEMU тот же")
        if golden_state.read_bytes() != golden_before:
            die("golden state.qcow2 изменился после snapshot-load")
        log("golden state.qcow2 не изменился после трёх snapshot-load")
        try:
            q.raw("quit")
        except Exception:
            pass
        q.sock.close()
        log("SUSPEND E2E OK")
        return 0
    finally:
        if proc is not None and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                proc.kill()
        if os.environ.get("SUSPEND_E2E_KEEP") != "1":
            shutil.rmtree(tmp, ignore_errors=True)
        else:
            print(f"артефакты: {tmp}")


if __name__ == "__main__":
    sys.exit(main())
