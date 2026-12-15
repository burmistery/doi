#!/usr/bin/env python3
"""Запускает контейнер через Docker API и проверяет его вывод/код возврата.

Использование:
    guest-run-check.py <docker_port> <ref> <cmd> <expect> [timeout_sec]

Entrypoint берётся из конфига образа (/bin/sh), Cmd переопределяется на
`-c <cmd>`. Печатает лог контейнера в stdout (с префиксом `logs: `) и итоговую
строку `OK: ... за N с`; при ошибке — `FAIL: ...` в stderr и код 1.
"""
import json
import sys
import time
import urllib.error
import urllib.request

if len(sys.argv) < 5:
    print(__doc__, file=sys.stderr)
    sys.exit(2)

port = sys.argv[1]
image = sys.argv[2]
command = sys.argv[3]
expect = sys.argv[4]
timeout = float(sys.argv[5]) if len(sys.argv) > 5 else 600.0
base = f"http://127.0.0.1:{port}"


def api(method, path, body=None, timeout_sec=180):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data, method=method)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=timeout_sec) as resp:
            return resp.read()
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", "replace")[:1500]
        raise RuntimeError(f"{method} {path}: HTTP {exc.code} {detail}") from None


def canon(ref):
    if "@" in ref or ref.startswith("sha256:"):
        return ref
    if "/" not in ref:
        return "docker.io/library/" + ref
    first = ref.split("/")[0]
    if "." in first or ":" in first or first == "localhost":
        return ref
    return "docker.io/" + ref


deadline = time.time() + 120
while True:
    try:
        images = json.loads(api("GET", "/images/json", timeout_sec=60))
        have = {canon(t) for img in images for t in (img.get("RepoTags") or [])}
        if canon(image) in have:
            break
        if time.time() >= deadline:
            tags = [t for img in images for t in (img.get("RepoTags") or [])]
            print(f"FAIL: образа {image} нет в Docker, есть: {tags}", file=sys.stderr)
            sys.exit(1)
    except Exception as exc:
        if time.time() >= deadline:
            print(f"FAIL: Docker API недоступен: {exc}", file=sys.stderr)
            sys.exit(1)
    time.sleep(3)

started = time.time()
name = f"stead-e2e-{int(started)}"
try:
    cid = json.loads(api(
        "POST",
        f"/containers/create?name={name}",
        {"Image": image, "Cmd": ["-c", command]},
    ))["Id"]
    api("POST", f"/containers/{cid}/start")
    state = {}
    deadline = started + timeout
    while time.time() < deadline:
        state = json.loads(api("GET", f"/containers/{cid}/json", timeout_sec=60)).get("State", {})
        if not state.get("Running"):
            break
        time.sleep(2)
    logs = api("GET", f"/containers/{cid}/logs?stdout=1&stderr=1", timeout_sec=60)
    api("DELETE", f"/containers/{cid}?force=1", timeout_sec=60)
except RuntimeError as exc:
    print(f"FAIL: {exc}", file=sys.stderr)
    sys.exit(1)
elapsed = int(time.time() - started)
text = logs.decode("utf-8", "replace")
print("logs:")
for line in text.splitlines():
    print(f"  {line}")
if expect not in text or state.get("ExitCode") != 0 or "Running" not in state:
    print(
        f"FAIL: контейнер {image}: state={state}, ожидали строку {expect!r}, лог={text[:500]!r}",
        file=sys.stderr,
    )
    sys.exit(1)
print(f"OK: контейнер {image} отработал с кодом 0 за {elapsed} с, в логе есть {expect!r}")
