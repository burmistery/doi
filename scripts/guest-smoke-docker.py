#!/usr/bin/env python3
"""Проверяет через Docker API, что образы из OCI-расклада видны без docker load
и контейнер из первого образа отрабатывает до кода 0.

Использование: guest-smoke-docker.py <docker_port> <oci_layout_dir>
"""
import json
import sys
import time
import urllib.error
import urllib.request

port, index_dir = sys.argv[1], sys.argv[2]
base = f"http://127.0.0.1:{port}"


def api(method, path, body=None, timeout=180):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(base + path, data=data, method=method)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.read()
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", "replace")[:1000]
        raise RuntimeError(f"{method} {path}: HTTP {exc.code} {detail}") from None


def canon(ref):
    if "/" not in ref:
        return "docker.io/library/" + ref
    first = ref.split("/")[0]
    if "." in first or ":" in first or first == "localhost":
        return ref
    return "docker.io/" + ref


idx = json.load(open(index_dir + "/index.json"))
expected = []
for d in idx.get("manifests", []):
    ref = (d.get("annotations") or {}).get("org.opencontainers.image.ref.name")
    if ref:
        expected.append(ref)
if not expected:
    print("FAIL: в index.json нет ref.name", file=sys.stderr)
    sys.exit(1)


def wait_images(timeout=120):
    deadline = time.time() + timeout
    tags = []
    while time.time() < deadline:
        try:
            images = json.loads(api("GET", "/images/json", timeout=60))
            tags = [t for img in images for t in (img.get("RepoTags") or [])]
            have = {canon(t) for t in tags}
            if all(canon(e) in have for e in expected):
                return tags, []
        except Exception as exc:
            tags = [f"ошибка API: {exc}"]
        time.sleep(3)
    have = {canon(t) for t in tags}
    return tags, [e for e in expected if canon(e) not in have]


tags, missing = wait_images()
if missing:
    print(f"FAIL: образов нет в docker images: {missing}; есть: {tags}", file=sys.stderr)
    sys.exit(1)
print(f"OK: образы в Docker без docker load: {expected}")

image = expected[0]
started = time.time()
cid = json.loads(api("POST", "/containers/create?name=stead-smoke",
                     {"Image": image, "Entrypoint": ["/bin/sh"],
                      "Cmd": ["-c", "echo smoke-ok"]}))["Id"]
api("POST", f"/containers/{cid}/start")
deadline = time.time() + 300
state = {}
while time.time() < deadline:
    state = json.loads(api("GET", f"/containers/{cid}/json", timeout=60)).get("State", {})
    if not state.get("Running"):
        break
    time.sleep(3)
logs = api("GET", f"/containers/{cid}/logs?stdout=1&stderr=1", timeout=60)
api("DELETE", f"/containers/{cid}?force=1")
elapsed = int(time.time() - started)
if b"smoke-ok" not in logs or state.get("ExitCode") != 0:
    print(f"FAIL: контейнер {image} не отработал: state={state} logs={logs[:300]!r}", file=sys.stderr)
    sys.exit(1)
print(f"OK: контейнер {image} запустился и вышел с 0, echo smoke-ok за {elapsed} с")
