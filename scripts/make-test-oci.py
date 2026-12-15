#!/usr/bin/env python3
"""Собирает маленький OCI-образ для E2E `stead-ext4apply` и снапшотов containerd.

Использование:
    make-ext4-test-oci.py build <rootfs.tar.zst> <out-oci-dir>
    make-ext4-test-oci.py break-top-layer <oci-dir>

`build`: три gzip-слоя под linux/arm64:
  0 — busybox + musl из Alpine-rootfs, /app/keep.txt, /app/old.txt;
  1 — перезапись /app/keep.txt, новый /app/mid.txt;
  2 — whiteout /app/.wh.old.txt, новый /app/new.txt, /etc/stead-top.txt.
Конфиг: Entrypoint /bin/sh. Ref: docker.io/library/stead-test:latest.

`break-top-layer`: заменяет блоб верхнего слоя на заведомо невалидный (файл
остаётся на месте и находится по digest — `stead-images-import prepare`
проверяет только наличие, а containerd при попытке распаковки обязан упасть).
Нужен для проверки, что контейнер запускается без чтения слоя из блоба.
"""
import gzip
import hashlib
import io
import json
import os
import subprocess
import sys
import tarfile

REF = "docker.io/library/stead-test:latest"
MTIME = 1_700_000_000


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def extract(rootfs: str, member: str) -> bytes:
    result = subprocess.run(
        ["sh", "-c", 'zstd -dc --long=31 "$1" | tar -xOf - "$2"', "sh", rootfs, member],
        check=True,
        stdout=subprocess.PIPE,
    )
    return result.stdout


def add_dir(tar: tarfile.TarFile, name: str, mode: int = 0o755) -> None:
    info = tarfile.TarInfo(name.rstrip("/"))
    info.type = tarfile.DIRTYPE
    info.mode = mode
    info.uid = info.gid = 0
    info.uname = info.gname = "root"
    info.mtime = MTIME
    tar.addfile(info)


def add_file(tar: tarfile.TarFile, name: str, data: bytes, mode: int = 0o644) -> None:
    info = tarfile.TarInfo(name)
    info.size = len(data)
    info.mode = mode
    info.uid = info.gid = 0
    info.uname = info.gname = "root"
    info.mtime = MTIME
    tar.addfile(info, io.BytesIO(data))


def add_symlink(tar: tarfile.TarFile, name: str, target: str) -> None:
    info = tarfile.TarInfo(name)
    info.type = tarfile.SYMTYPE
    info.linkname = target
    info.mode = 0o777
    info.uid = info.gid = 0
    info.uname = info.gname = "root"
    info.mtime = MTIME
    tar.addfile(info)


def layer_bytes(fill) -> bytes:
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        fill(tar)
    return buffer.getvalue()


def store_blob(oci: str, data: bytes) -> tuple[str, str]:
    digest = "sha256:" + sha256_hex(data)
    path = os.path.join(oci, "blobs", "sha256", digest.split(":", 1)[1])
    with open(path, "wb") as handle:
        handle.write(data)
    return digest, path


def cmd_build(rootfs: str, oci: str) -> int:
    os.makedirs(os.path.join(oci, "blobs", "sha256"), exist_ok=True)
    busybox = extract(rootfs, "./bin/busybox")
    musl_ld = extract(rootfs, "./lib/ld-musl-aarch64.so.1")
    if len(busybox) < 18 or int.from_bytes(busybox[18:20], "little") != 183:
        print("FAIL: busybox из rootfs не aarch64", file=sys.stderr)
        return 1

    def base(tar: tarfile.TarFile) -> None:
        add_dir(tar, "bin")
        add_file(tar, "bin/busybox", busybox, 0o755)
        add_symlink(tar, "bin/sh", "busybox")
        add_symlink(tar, "bin/cat", "busybox")
        add_dir(tar, "lib")
        add_file(tar, "lib/ld-musl-aarch64.so.1", musl_ld, 0o755)
        add_symlink(tar, "lib/libc.musl-aarch64.so.1", "ld-musl-aarch64.so.1")
        add_dir(tar, "etc")
        add_file(tar, "etc/passwd", b"root:x:0:0:root:/root:/bin/sh\n")
        add_file(tar, "etc/group", b"root:x:0:\n")
        add_dir(tar, "tmp", 0o1777)
        add_dir(tar, "app")
        add_file(tar, "app/keep.txt", b"keep-base\n")
        add_file(tar, "app/old.txt", b"remove-me\n")

    def middle(tar: tarfile.TarFile) -> None:
        add_file(tar, "app/keep.txt", b"keep-middle\n")
        add_file(tar, "app/mid.txt", b"mid-layer\n")

    def top(tar: tarfile.TarFile) -> None:
        add_file(tar, "app/.wh.old.txt", b"", 0o000)
        add_file(tar, "app/new.txt", b"new-top\n")
        add_file(tar, "etc/stead-top.txt", b"top-layer\n")

    layer_builders = [base, middle, top]
    diff_ids = []
    layer_descriptors = []
    for builder in layer_builders:
        tar_data = layer_bytes(builder)
        diff_id = "sha256:" + sha256_hex(tar_data)
        diff_ids.append(diff_id)
        gz = gzip.compress(tar_data, compresslevel=6, mtime=0)
        digest, _ = store_blob(oci, gz)
        layer_descriptors.append({
            "mediaType": "application/vnd.oci.image.layer.v1.tar+gzip",
            "digest": digest,
            "size": len(gz),
        })

    config = {
        "schemaVersion": 2,
        "architecture": "arm64",
        "os": "linux",
        "created": "2026-12-15T00:00:00Z",
        "config": {
            "Entrypoint": ["/bin/sh"],
            "Cmd": ["-c", "echo helper"],
        },
        "rootfs": {"type": "layers", "diff_ids": diff_ids},
        "history": [
            {"created": "2026-12-15T00:00:00Z", "created_by": "stead e2e base"},
            {"created": "2026-12-15T00:00:00Z", "created_by": "stead e2e middle"},
            {"created": "2026-12-15T00:00:00Z", "created_by": "stead e2e top"},
        ],
    }
    config_data = json.dumps(config, separators=(",", ":"), sort_keys=True).encode()
    config_digest, _ = store_blob(oci, config_data)

    manifest = {
        "schemaVersion": 2,
        "mediaType": "application/vnd.oci.image.manifest.v1+json",
        "config": {
            "mediaType": "application/vnd.oci.image.config.v1+json",
            "digest": config_digest,
            "size": len(config_data),
        },
        "layers": layer_descriptors,
    }
    manifest_data = json.dumps(manifest, separators=(",", ":"), sort_keys=True).encode()
    manifest_digest, _ = store_blob(oci, manifest_data)

    index = {
        "schemaVersion": 2,
        "manifests": [{
            "mediaType": "application/vnd.oci.image.manifest.v1+json",
            "digest": manifest_digest,
            "size": len(manifest_data),
            "annotations": {"org.opencontainers.image.ref.name": REF},
        }],
    }
    with open(os.path.join(oci, "index.json"), "w", encoding="utf-8") as handle:
        json.dump(index, handle, separators=(",", ":"), sort_keys=True)
        handle.write("\n")
    with open(os.path.join(oci, "oci-layout"), "w", encoding="utf-8") as handle:
        handle.write('{"imageLayoutVersion":"1.0.0"}\n')

    print(f"ref={REF}")
    print(f"config={config_digest}")
    print(f"manifest={manifest_digest}")
    for i, d in enumerate(layer_descriptors):
        print(f"layer{i}={d['digest']} diff_id={diff_ids[i]}")
    print(f"top_layer={layer_descriptors[-1]['digest']}")
    return 0


def cmd_break_top(oci: str) -> int:
    index = json.load(open(os.path.join(oci, "index.json"), encoding="utf-8"))
    manifest_digest = index["manifests"][0]["digest"].split(":", 1)[1]
    manifest = json.load(open(os.path.join(oci, "blobs", "sha256", manifest_digest), encoding="utf-8"))
    top = manifest["layers"][-1]["digest"].split(":", 1)[1]
    path = os.path.join(oci, "blobs", "sha256", top)
    with open(path, "wb") as handle:
        handle.write(b"stead-corrupt-top-layer: blob is intentionally broken for E2E\n")
    print(f"broken top layer sha256:{top} ({path})")
    return 0


def main() -> int:
    if len(sys.argv) != 4 and len(sys.argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    if sys.argv[1] == "build" and len(sys.argv) == 4:
        return cmd_build(sys.argv[2], sys.argv[3])
    if sys.argv[1] == "break-top-layer" and len(sys.argv) == 3:
        return cmd_break_top(sys.argv[2])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
