#!/usr/bin/env python3
"""E2E запуска веб-образов (code-server и doom) на стенде Linux/QEMU.

Проверяет то, что нужно для показа в браузере:
  1. Образы раскладываются на images.img силами iPhone (containerd-sync).
  2. Контейнер code-server запускается с Env PASSWORD=... и пробросом
     8080/tcp → порт телефона; страница отвечает по HTTP, вход по паролю
     из Env открывает рабочее место code-server.
  3. Контейнер kasmweb/doom запускается со своими Entrypoint/Cmd/Env (в том
     числе VNC_PW из конфига образа) и пробросом 6901/tcp; KasmVNC отвечает
     по HTTPS на проброшенном порту.
  4. Если контейнер не поднялся или порт не отвечает, печатаются его логи.

OCI-расклады: WEB_E2E_LAYOUT_CODE_SERVER и WEB_E2E_LAYOUT_DOOM (если не
заданы или в них нет index.json — скачиваются через steadimagetool oci-pull).
"""

from __future__ import annotations

import base64
import http.client
import json
import os
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from urllib.parse import quote, urlencode, urljoin

ROOT = Path(__file__).resolve().parent.parent
RES = ROOT / "App" / "Resources"
TOOL = ROOT / ".build" / "debug" / "steadimagetool"
if not TOOL.exists():
    TOOL = ROOT / ".build" / "out" / "Products" / "Debug-linux-x86_64" / "steadimagetool"
CODE_SERVER_IMAGE = "codercom/code-server:latest"
DOOM_IMAGE = os.environ.get("WEB_E2E_DOOM_IMAGE", "kasmweb/doom:1.18.0")
CODE_SERVER_PASSWORD = os.environ.get("WEB_E2E_CODE_PASSWORD", "stead-e2e-pass")

TMP = Path(tempfile.mkdtemp(prefix="stead-web-e2e-", dir=os.environ.get("TMPDIR", "/tmp")))
LOG = TMP / "console.log"
PID: subprocess.Popen | None = None
QEMU = ""


def log(msg: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] ==> {msg}", flush=True)


def die(msg: str) -> None:
    print(f"FAIL: {msg}", file=sys.stderr, flush=True)
    if LOG.exists():
        text = LOG.read_text(errors="replace").splitlines()
        print("--- console tail ---", file=sys.stderr)
        for line in text[-80:]:
            print(line, file=sys.stderr)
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


def run(cmd: list[str], timeout: int = 900) -> None:
    print("    " + " ".join(str(c) for c in cmd), flush=True)
    res = subprocess.run(cmd, check=False, timeout=timeout, text=True, capture_output=True)
    if res.returncode != 0:
        if res.stdout.strip():
            print(res.stdout.strip(), flush=True)
        if res.stderr.strip():
            print(res.stderr.strip(), flush=True)
        die(f"команда завершилась с кодом {res.returncode}: {' '.join(str(c) for c in cmd)}")


def control(port: int, command: str, timeout: float = 600) -> str:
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


def wait_log(pattern: str, timeout: int, offset: int = 0) -> None:
    deadline = time.time() + timeout
    while time.time() < deadline:
        if PID is not None and PID.poll() is not None:
            die(f"QEMU завершился, ждали «{pattern}»")
        if LOG.exists() and pattern in LOG.read_bytes()[offset:].decode(errors="replace"):
            return
        time.sleep(1)
    die(f"таймаут {timeout} с: «{pattern}»")


class QMP:
    def __init__(self, port: int):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=10)
        self.sock.settimeout(30)
        self.f = self.sock.makefile("rwb", buffering=0)
        self.f.readline()
        self.f.write(b'{"execute":"qmp_capabilities"}\n')
        self.raw("query-status")

    def raw(self, name: str, arguments: dict | None = None) -> dict:
        payload: dict = {"execute": name}
        if arguments is not None:
            payload["arguments"] = arguments
        self.f.write(json.dumps(payload).encode() + b"\n")
        while True:
            line = self.f.readline().decode()
            if not line:
                die(f"QMP {name}: соединение закрыто")
            message = json.loads(line)
            if "return" in message:
                value = message["return"]
                return value if isinstance(value, dict) else {"value": value}
            if "error" in message:
                die(f"QMP {name}: {message['error']}")

    def hmp(self, command: str) -> None:
        result = self.raw("human-monitor-command", {"command-line": command})
        value = result.get("return", "")
        if value:
            die(f"HMP {command}: {value!r}")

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


def start_vm(guest: Path, bios: str, dport: int, cport: int, qport: int) -> None:
    netdev = (
        f"user,id=net0,hostfwd=tcp:127.0.0.1:{dport}-:2375,"
        f"hostfwd=tcp:127.0.0.1:{cport}-:2376"
    )
    args = [
        QEMU, "-M", "virt", "-cpu", "max", "-accel", "tcg,thread=single",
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
    with LOG.open("wb") as out:
        global PID
        PID = subprocess.Popen(args, stdout=out, stderr=subprocess.STDOUT)


def combine_layouts(layouts: list[Path], target: Path) -> None:
    target.mkdir(parents=True, exist_ok=True)
    blobs = target / "blobs" / "sha256"
    blobs.mkdir(parents=True, exist_ok=True)
    (target / "oci-layout").write_text('{"imageLayoutVersion":"1.0.0"}')
    manifests = []
    for layout in layouts:
        idx = json.loads((layout / "index.json").read_text())
        manifests.extend(idx.get("manifests", []))
        src_blobs = layout / "blobs" / "sha256"
        for src in src_blobs.iterdir():
            dst = blobs / src.name
            if not dst.exists():
                try:
                    os.link(src, dst)
                except OSError:
                    shutil.copy2(src, dst)
    (target / "index.json").write_text(json.dumps({
        "schemaVersion": 2,
        "mediaType": "application/vnd.oci.image.index.v1+json",
        "manifests": manifests,
    }, indent=2))


def layout_env(layout: Path, name: str) -> str:
    """Значение Env из конфига образа в OCI-раскладке."""
    idx = json.loads((layout / "index.json").read_text())
    manifests = idx.get("manifests", [])
    if not manifests:
        return ""
    manifest = json.loads((layout / "blobs/sha256" / manifests[0]["digest"].split(":")[1]).read_text())
    config = json.loads((layout / "blobs/sha256" / manifest["config"]["digest"].split(":")[1]).read_text())
    for item in (config.get("config") or {}).get("Env") or []:
        key, _, value = item.partition("=")
        if key == name:
            return value
    return ""


def ensure_layout(env_name: str, image: str, fallback: Path) -> Path:
    configured = os.environ.get(env_name)
    layout = Path(configured) if configured else fallback
    if not (layout / "index.json").is_file():
        log(f"скачиваю {image} в {layout}")
        run([str(TOOL), "oci-pull", image, str(layout)], timeout=3600)
    return layout


def create_and_start(dport: int, name: str, body: dict) -> str:
    status, response = docker_request(
        dport, "POST", "/containers/create?name=" + quote(name, safe=""), body, timeout=180
    )
    if status not in (200, 201):
        die(f"create {name}: HTTP {status}: {response[:500]!r}")
    cid = json.loads(response)["Id"]
    status, response = docker_request(dport, "POST", f"/containers/{cid}/start", timeout=300)
    if status not in (204, 304):
        die(f"start {name}: HTTP {status}: {response[:500]!r}")
    log(f"контейнер {name} создан и запущен: {cid[:12]}")
    return cid


def container_logs(dport: int, cid: str) -> str:
    try:
        status, body = docker_request(dport, "GET", f"/containers/{cid}/logs?stdout=1&stderr=1", timeout=60)
        if status == 200:
            return body.decode(errors="replace")[-4000:]
    except OSError:
        pass
    return ""


def inspect_container(dport: int, cid: str) -> dict:
    status, body = docker_request(dport, "GET", f"/containers/{cid}/json", timeout=60)
    if status != 200:
        return {}
    try:
        return json.loads(body)
    except json.JSONDecodeError:
        return {}


def wait_container_running(dport: int, cid: str, name: str, timeout: int = 120) -> None:
    deadline = time.time() + timeout
    while True:
        info = inspect_container(dport, cid)
        state = (info.get("State") or {}).get("Status")
        if state == "running":
            return
        if state in ("exited", "dead") or time.time() > deadline:
            die(f"{name}: контейнер в состоянии {state!r}, логи:\n{container_logs(dport, cid)}")
        time.sleep(1)


def http_request(
    port: int, method: str, path: str, body: bytes | None = None,
    headers: dict | None = None, https: bool = False, timeout: int = 30,
) -> tuple[int, dict, bytes]:
    if https:
        ctx = ssl._create_unverified_context()
        conn = http.client.HTTPSConnection("127.0.0.1", port, timeout=timeout, context=ctx)
    else:
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        conn.request(method, path, body=body, headers=headers or {})
        resp = conn.getresponse()
        return resp.status, dict(resp.getheaders()), resp.read()
    finally:
        conn.close()


def wait_http(
    port: int, path: str, marker: bytes, https: bool = False, timeout: int = 300,
    headers: dict | None = None,
) -> bytes:
    deadline = time.time() + timeout
    last = ""
    while time.time() < deadline:
        try:
            status, _, body = http_request(port, "GET", path, headers=headers, https=https)
            if status == 200 and marker.lower() in body.lower():
                return body
            last = f"HTTP {status}: {body[:160]!r}"
        except (OSError, ssl.SSLError) as exc:
            last = repr(exc)
        time.sleep(2)
    die(f"на порту {port} ({'https' if https else 'http'}) {path}: не дождались {marker!r}: {last}")
    return b""


def http_get_follow(
    port: int, path: str, cookie: str, timeout: int = 30,
) -> tuple[int, bytes]:
    status, headers, body = http_request(port, "GET", path, headers={"Cookie": cookie}, timeout=timeout)
    for _ in range(4):
        if status not in (301, 302, 303, 307, 308):
            break
        location = headers.get("Location")
        if not location:
            break
        path = urljoin(path, location)
        status, headers, body = http_request(port, "GET", path, headers={"Cookie": cookie}, timeout=timeout)
    return status, body


def test_code_server(dport: int, qport: int) -> None:
    host_port = fast_port()
    body = {
        "Image": CODE_SERVER_IMAGE,
        "Env": [f"PASSWORD={CODE_SERVER_PASSWORD}"],
        "ExposedPorts": {"8080/tcp": {}},
        "HostConfig": {
            "PortBindings": {"8080/tcp": [{"HostIp": "0.0.0.0", "HostPort": str(host_port)}]},
            "RestartPolicy": {"Name": "unless-stopped", "MaximumRetryCount": 0},
        },
    }
    cid = create_and_start(dport, "stead-code-server", body)
    wait_container_running(dport, cid, "code-server")
    q = qmp_connect(qport)
    try:
        q.hmp(f"hostfwd_add net0 tcp:0.0.0.0:{host_port}-:{host_port}")
    finally:
        q.close()
    page = wait_http(host_port, "/login", b"code-server")
    log(f"code-server: страница входа отвечает по http://127.0.0.1:{host_port} ({len(page)} байт)")

    form = urlencode({"password": CODE_SERVER_PASSWORD}).encode()
    status, headers, response = http_request(
        host_port, "POST", "/login", body=form,
        headers={"Content-Type": "application/x-www-form-urlencoded"},
    )
    cookie = headers.get("Set-Cookie", "").split(";", 1)[0]
    if not cookie:
        die(f"code-server: вход по паролю из Env не выдал cookie (HTTP {status}, {response[:200]!r}), логи:\n{container_logs(dport, cid)}")
    status, workspace = http_get_follow(host_port, "/", cookie)
    if status != 200 or b"workbench" not in workspace.lower():
        die(f"code-server: рабочее место не открылось после входа (HTTP {status}, {workspace[:300]!r}), логи:\n{container_logs(dport, cid)}")
    log(f"code-server: вход по PASSWORD из Env открыл рабочее место ({len(workspace)} байт)")


def doom_probe(dport: int) -> str:
    body = {
        "Image": DOOM_IMAGE,
        "Entrypoint": ["/bin/bash", "-c"],
        "Cmd": [
            "id; ls -ld / /run /var/run /run/pulse /var/run/pulse /home/kasm-user "
            "/dev /dev/shm 2>&1; touch /run/pulse/probe 2>&1; echo touch_rc=$?; "
            "ls -l /dev/shm 2>&1; mount | grep -E 'shm|run|proc' 2>&1; echo END"
        ],
    }
    try:
        pcid = create_and_start(dport, "stead-doom-probe", body)
        wait_container_running(dport, pcid, "doom-probe")
        time.sleep(5)
        logs = container_logs(dport, pcid)
        docker_request(dport, "DELETE", f"/containers/{pcid}?force=1")
        return "--- probe ---\n" + logs
    except SystemExit as exc:
        return f"--- probe failed: {exc} ---"


def test_doom(dport: int, qport: int, vnc_pw: str) -> None:
    host_port = fast_port()
    body = {
        "Image": DOOM_IMAGE,
        "ExposedPorts": {"6901/tcp": {}},
        "HostConfig": {
            "PortBindings": {"6901/tcp": [{"HostIp": "0.0.0.0", "HostPort": str(host_port)}]},
            "RestartPolicy": {"Name": "unless-stopped", "MaximumRetryCount": 0},
        },
    }
    cid = create_and_start(dport, "stead-doom", body)
    wait_container_running(dport, cid, "doom")
    q = qmp_connect(qport)
    try:
        q.hmp(f"hostfwd_add net0 tcp:0.0.0.0:{host_port}-:{host_port}")
    finally:
        q.close()
    deadline = time.time() + 90
    while time.time() < deadline:
        state = (inspect_container(dport, cid).get("State") or {}).get("Status")
        if state not in ("running", "created"):
            die(f"doom: контейнер завершился ({state!r}), логи:\n{container_logs(dport, cid)}\n{doom_probe(dport)}")
        time.sleep(2)
        try:
            # проверяем только доступность TLS-слушателя, без HTTP-запроса
            sock = socket.create_connection(("127.0.0.1", host_port), timeout=5)
            with ssl._create_unverified_context().wrap_socket(sock, server_hostname="127.0.0.1"):
                break
        except (OSError, ssl.SSLError):
            continue
    else:
        die(f"doom: KasmVNC не открыл HTTPS-порт, логи:\n{container_logs(dport, cid)}")
    # KasmVNC закрывает IP, если слать много неавторизованных запросов:
    # делаем один запрос с Basic-авторизацией из Env образа (kasm_user/VNC_PW).
    token = base64.b64encode(f"kasm_user:{vnc_pw}".encode()).decode()
    try:
        status, headers, page = http_request(
            host_port, "GET", "/", https=True, headers={"Authorization": f"Basic {token}"},
        )
    except (OSError, ssl.SSLError, http.client.HTTPException) as exc:
        die(f"doom: запрос к KasmVNC не прошёл ({exc!r}), логи:\n{container_logs(dport, cid)}")
    if status == 200 and (b"kasm" in page.lower() or b"novnc" in page.lower() or b"vnc" in page.lower()):
        log(f"doom: KasmVNC отвечает по https://127.0.0.1:{host_port} ({len(page)} байт)")
        return
    die(f"doom: KasmVNC не показал страницу (HTTP {status}: {page[:200]!r}), логи:\n{container_logs(dport, cid)}")


def main() -> int:
    global QEMU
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

    code_layout = ensure_layout("WEB_E2E_LAYOUT_CODE_SERVER", CODE_SERVER_IMAGE, TMP / "layout-code-server")
    doom_layout = ensure_layout("WEB_E2E_LAYOUT_DOOM", DOOM_IMAGE, TMP / "layout-doom")
    combined = TMP / "oci-layout"
    combine_layouts([code_layout, doom_layout], combined)
    log("раскладываю образы в containerd на images.img (containerd-sync)")
    run([str(TOOL), "containerd-sync", str(guest / "images.img"), str(combined)], timeout=1800)

    dport, cport, qport = fast_port(), fast_port(), fast_port()
    log("запускаю ВМ; ждём ранний шлагбаум и шлём go")
    start_vm(guest, bios, dport, cport, qport)
    reply = control(cport, "go", timeout=int(os.environ.get("WEB_E2E_BOOT_TIMEOUT", "900")))
    if reply != "ok":
        die(f"ранний шлагбаум не принял go: {reply!r}")
    wait_log("docker отвечает", int(os.environ.get("WEB_E2E_BOOT_TIMEOUT", "900")))
    wait_docker(dport)
    log(f"Docker ответил (API {dport}, control {cport}, QMP {qport})")

    if not os.environ.get("WEB_E2E_SKIP_CODE"):
        test_code_server(dport, qport)
    vnc_pw = os.environ.get("WEB_E2E_VNC_PASSWORD") or layout_env(doom_layout, "VNC_PW")
    if not vnc_pw:
        die("в образе doom нет Env VNC_PW (и не задан WEB_E2E_VNC_PASSWORD)")
    test_doom(dport, qport, vnc_pw)

    log("WEB E2E OK: code-server и doom запускаются и отвечают в браузерных протоколах")
    return 0


if __name__ == "__main__":
    code = 1
    try:
        code = main()
    except SystemExit as exc:
        code = exc.code if isinstance(exc.code, int) else 1
        raise
    finally:
        if PID is not None and PID.poll() is None:
            PID.terminate()
            try:
                PID.wait(timeout=20)
            except subprocess.TimeoutExpired:
                PID.kill()
        sys.exit(code)
