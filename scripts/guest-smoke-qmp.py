#!/usr/bin/env python3
"""QMP-помощник для guest-smoke: снимок состояния (`migrate file:…`), пауза,
продолжение — как это делает шим приложения.

Использование:
  guest-smoke-qmp.py <qmp_port> save <file>
  guest-smoke-qmp.py <qmp_port> stop
  guest-smoke-qmp.py <qmp_port> cont
  guest-smoke-qmp.py <qmp_port> quit
  guest-smoke-qmp.py <qmp_port> wait-incoming [timeout_sec]
"""
import json
import os
import socket
import sys
import time

port = int(sys.argv[1])
cmd = sys.argv[2]


def connect(timeout=5.0):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        try:
            s = socket.create_connection(("127.0.0.1", port), timeout=2)
            s.settimeout(30)
            return s
        except OSError as exc:
            last = exc
            time.sleep(0.2)
    raise SystemExit(f"FAIL: QMP на 127.0.0.1:{port} недоступен: {last}")


class QMP:
    def __init__(self):
        self.sock = connect()
        self.buf = b""
        self.readline()  # приветствие
        self.command("qmp_capabilities")  # обязательное согласование QMP

    def readline(self):
        while b"\n" not in self.buf:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise SystemExit("FAIL: QMP закрылся")
            self.buf += chunk
        line, self.buf = self.buf.split(b"\n", 1)
        return json.loads(line)

    def command(self, name, args=None, timeout=30):
        req = {"execute": name}
        if args is not None:
            req["arguments"] = args
        # пропускаем асинхронные события
        events = []
        self.sock.sendall((json.dumps(req) + "\n").encode())
        deadline = time.time() + timeout
        self.sock.settimeout(max(0.5, timeout))
        while time.time() < deadline:
            msg = self.readline()
            if "event" in msg:
                events.append(msg["event"])
                continue
            if "return" in msg:
                return msg["return"]
            if "error" in msg:
                raise RuntimeError(f"{name}: {msg['error'].get('desc', msg['error'])}")
        raise RuntimeError(f"{name}: нет ответа QMP за {timeout} с (события: {events})")


def status(qmp):
    try:
        return qmp.command("query-status").get("status", "?")
    except RuntimeError as exc:
        return f"? ({exc})"


def wait_status(qmp, wanted, timeout):
    deadline = time.time() + timeout
    st = status(qmp)
    while time.time() < deadline:
        st = status(qmp)
        if st in wanted:
            return st
        time.sleep(0.25)
    raise RuntimeError(f"статус {st!r}, ждали {wanted} за {timeout} с")


if cmd == "save":
    path = sys.argv[3]
    if os.path.exists(path):
        os.unlink(path)
    qmp = QMP()
    st = status(qmp)
    was_running = st not in ("paused", "save-vm")
    if was_running:
        if st != "running":
            raise SystemExit(f"FAIL: гость не running перед снимком: {st}")
        qmp.command("stop")
        wait_status(qmp, {"paused"}, 10)
    qmp.command("migrate", {"uri": f"file:{path}"})
    deadline = time.time() + 60
    completed = False
    err = None
    while time.time() < deadline:
        m = qmp.command("query-migrate")
        s = m.get("status")
        if s == "completed":
            completed = True
            break
        if s in ("failed", "cancelled"):
            err = m.get("error-desc") or m
            break
        time.sleep(0.25)
    if not completed:
        try:
            qmp.command("migrate_cancel")
        except RuntimeError:
            pass
        if was_running:
            try:
                qmp.command("cont")
            except RuntimeError:
                pass
        raise SystemExit(f"FAIL: migrate в файл не завершился: {err or 'таймаут'}")
    if was_running:
        # Как шим: после съёмки гостю возвращаем работу.
        try:
            qmp.command("cont")
        except RuntimeError:
            pass
    if not os.path.exists(path):
        raise SystemExit(f"FAIL: после migrate нет файла {path}")
    size = os.path.getsize(path)
    with open(path, "rb") as f:
        magic = f.read(4)
    if magic != b"QEVM":
        raise SystemExit(f"FAIL: файл состояния {path} не начинается с QEVM: {magic!r}")
    print(f"OK: снимок {os.path.basename(path)} записан ({size} Б, QEVM)")
elif cmd == "stop":
    qmp = QMP()
    if status(qmp) == "running":
        qmp.command("stop")
    st = wait_status(qmp, {"paused"}, 10)
    print(f"OK: гость остановлен ({st})")
elif cmd == "cont":
    qmp = QMP()
    if status(qmp) != "running":
        qmp.command("cont")
    st = wait_status(qmp, {"running"}, 10)
    print(f"OK: гость продолжен ({st})")
elif cmd == "quit":
    qmp = QMP()
    try:
        qmp.command("quit", timeout=2)
    except Exception:
        pass
    print("OK: QMP quit")
elif cmd == "wait-incoming":
    timeout = int(sys.argv[3]) if len(sys.argv) > 3 else 120
    qmp = QMP()
    st = wait_status(qmp, {"paused", "postmigrate", "prelaunch", "running"}, timeout)
    print(f"OK: -incoming завершён, состояние {st}")
else:
    raise SystemExit(f"неизвестная команда: {cmd}")
