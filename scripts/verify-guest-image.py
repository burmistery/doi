#!/usr/bin/env python3
"""Проверка собранного образа гостя: распаковка + то, из-за чего был запуск #126.

Образ `guest.img.zlib` (ext4, сжатый zlib) распаковывается во временный файл и
читается через debugfs. Проверяется, что образ действительно собран из
`guest/init`, а не взят готовым:

* `/etc/init.d/dev` есть, исполняемый и совпадает с `guest/init/dev` —
  иначе OpenRC на каждом старте пишет «needs non existent service 'dev'»;
* все init-скрипты из `guest/init` лежат в образе и совпадают с исходниками;
* `stead-docker` (наш запуск dockerd) стоит в runlevel default, штатный
  `docker` — нет (иначе два dockerd поднимаются параллельно);
* `stead-docker` зависит от `stead-data`/`networking`, а внутри start()
  containerd запускается и дожидается сокета до запуска dockerd;
* бинари `/usr/bin/dockerd` и `/usr/bin/containerd` на месте.

    scripts/verify-guest-image.py App/Resources/guest.img.zlib
"""
import argparse
import os
import subprocess
import sys
import tempfile
import zlib


def run_debugfs(image, request):
    result = subprocess.run(
        ["debugfs", "-R", request, image],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    return result.stdout, result.stderr


def stat_of(image, path):
    out, err = run_debugfs(image, f"stat {path}")
    text = out.decode("utf-8", "replace")
    if "File not found" in err.decode("utf-8", "replace") or "Inode:" not in text:
        return None
    return text


def read_file(image, path):
    out, err = run_debugfs(image, f"cat {path}")
    if "File not found" in err.decode("utf-8", "replace"):
        return None
    return out.decode("utf-8", "replace")


def decompress_zlib(source, target):
    with open(source, "rb") as src, open(target, "wb") as dst:
        decompressor = zlib.decompressobj()
        while True:
            chunk = src.read(4 << 20)
            if not chunk:
                break
            dst.write(decompressor.decompress(chunk))
        dst.write(decompressor.flush())


def depend_block(script):
    start = script.find("depend()")
    if start < 0:
        return ""
    brace = script.find("{", start)
    if brace < 0:
        return ""
    depth = 0
    for index in range(brace, len(script)):
        if script[index] == "{":
            depth += 1
        elif script[index] == "}":
            depth -= 1
            if depth == 0:
                return script[brace + 1:index]
    return ""


def has_need(block, name):
    for line in block.splitlines():
        words = line.strip().split()
        if not words or words[0] != "need":
            continue
        if name in words[1:]:
            return True
    return False


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("image", help="App/Resources/guest.img.zlib")
    parser.add_argument(
        "--root",
        default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
        help="корень репозитория (откуда берутся guest/init/*)",
    )
    args = parser.parse_args()

    failures = []

    def check(ok, message):
        if ok:
            print(f"ok   — {message}")
        else:
            print(f"FAIL — {message}", file=sys.stderr)
            failures.append(message)

    if not os.path.isfile(args.image):
        print(f"FAIL — нет образа: {args.image}", file=sys.stderr)
        return 1

    init_dir = os.path.join(args.root, "guest", "init")
    if not os.path.isdir(init_dir):
        print(f"FAIL — нет исходников guest/init: {init_dir}", file=sys.stderr)
        return 1

    work = tempfile.mkdtemp(prefix="stead-guest-verify-")
    try:
        image = os.path.join(work, "guest.img")
        decompress_zlib(args.image, image)

        # 1. Каждый init-скрипт из guest/ обязан лежать в образе байт-в-байт:
        #    иначе образ собран не из этого дерева (запуск #126).
        destinations = {
            "interfaces": ("/etc/network/interfaces", False),
            "hostname": ("/etc/hostname", False),
            "dev": ("/etc/init.d/dev", True),
            "stead-data": ("/etc/init.d/stead-data", True),
            "stead-docker": ("/etc/init.d/stead-docker", True),
            "stead-lockdown": ("/etc/init.d/stead-lockdown", True),
            "stead-status": ("/etc/init.d/stead-status", True),
            "stead-control": ("/etc/init.d/stead-control", True),
            "stead-control-handler": ("/usr/local/bin/stead-control-handler", True),
            "stead-images": ("/etc/init.d/stead-images", True),
            "stead-images-import": ("/usr/local/bin/stead-images-import", True),
            "stead-snapshots": ("/usr/local/bin/stead-snapshots", True),
            "stead-freeze": ("/usr/local/bin/stead-freeze", True),
        }
        for source_name, (target_path, executable) in sorted(destinations.items()):
            source_path = os.path.join(init_dir, source_name)
            with open(source_path, "r", encoding="utf-8") as handle:
                expected = handle.read()
            info = stat_of(image, target_path)
            if info is None:
                check(False, f"в образе нет {target_path} (нужен из guest/init/{source_name})")
                continue
            mode = ""
            for line in info.splitlines():
                if "Mode:" in line:
                    mode = line.split("Mode:", 1)[1].split()[0]
                    break
            actual = read_file(image, target_path)
            check(
                actual == expected,
                f"{target_path} совпадает с guest/init/{source_name}"
                + ("" if actual == expected else f" (в образе {len(actual or '')} байт, в исходнике {len(expected)})"),
            )
            if executable:
                check(mode.endswith("755") or mode.endswith("700") or mode.endswith("775"),
                      f"{target_path} исполняемый (mode {mode})")
            if source_name == "dev":
                check(info.splitlines()[0].find("Type: regular") >= 0,
                      "/etc/init.d/dev — обычный файл службы OpenRC")

        # 2. dev закрывает зависимость hwdrivers/machine-id: они `need dev`.
        for service in ("hwdrivers", "machine-id"):
            script = read_file(image, f"/etc/init.d/{service}")
            if script is None:
                check(False, f"в образе нет /etc/init.d/{service}")
                continue
            if has_need(depend_block(script), "dev"):
                check(stat_of(image, "/etc/init.d/dev") is not None,
                      f"{service} требует dev, и служба dev есть в /etc/init.d")

        # 3. Запуск dockerd: наш stead-docker в default, штатного docker нет.
        for service in ("stead-data", "stead-docker", "stead-status", "stead-lockdown", "stead-control", "stead-images"):
            info = stat_of(image, f"/etc/runlevels/default/{service}")
            ok = info is not None and "Type: symlink" in info \
                and f"/etc/init.d/{service}" in info
            check(ok, f"stead-docker-подобная служба {service} есть в default runlevel")
        for service in ("docker",):
            check(stat_of(image, f"/etc/runlevels/default/{service}") is None,
                  "штатного docker нет в default runlevel")
            check(stat_of(image, f"/etc/runlevels/boot/{service}") is None,
                  "штатного docker нет в boot runlevel")

        # 4. Порядок зависимостей и запуска: containerd → сокет → dockerd.
        docker_script = read_file(image, "/etc/init.d/stead-docker")
        if docker_script is not None:
            depends = depend_block(docker_script)
            check(has_need(depends, "stead-data"), "stead-docker требует stead-data")
            check(has_need(depends, "networking"), "stead-docker требует networking")
            start_pos = docker_script.find("start()")
            stop_pos = docker_script.find("stop()", start_pos + 1)
            body = docker_script[start_pos:stop_pos if stop_pos > 0 else len(docker_script)]
            containerd_at = body.find("/usr/bin/containerd")
            wait_at = body.find("wait_for_containerd")
            dockerd_at = body.find("/usr/bin/dockerd")
            check(
                0 <= containerd_at < wait_at < dockerd_at,
                "dockerd стартует после containerd и ожидания его сокета",
            )
        data_script = read_file(image, "/etc/init.d/stead-data")
        if data_script is not None:
            data_depends = depend_block(data_script)
            check(has_need(data_depends, "localmount"),
                  "stead-data требует localmount (диск данных до dockerd)")
            check("blkid" in data_script and "mkfs.ext4" in data_script,
                  "stead-data форматирует пустой диск данных (blkid → mkfs.ext4)")
            check("-O ^metadata_csum" in data_script,
                  "stead-data форматирует диск данных без metadata_csum (нужен lwext4)")
        lockdown_script = read_file(image, "/etc/init.d/stead-lockdown")
        if lockdown_script is not None:
            check("remount,ro" in lockdown_script,
                  "stead-lockdown переводит корень в ro по remount")

        check(docker_script is not None and "stead-images" in docker_script
              and "stead-images-import" in docker_script,
              "stead-docker подключает образы с ro-диска до запуска dockerd")
        root_cs = stat_of(image, "/var/lib/containerd")
        check(root_cs is not None and "Type: symlink" in root_cs
              and "/var/lib/docker/containerd" in root_cs,
              "/var/lib/containerd — симлинк на /var/lib/docker/containerd (vdb)")

        # 5. Бинари движка на месте.
        for binary in ("/usr/bin/dockerd", "/usr/bin/containerd", "/usr/bin/ctr"):
            info = stat_of(image, binary)
            check(info is not None and "Type: regular" in info, f"в образе есть {binary}")
    finally:
        try:
            os.unlink(os.path.join(work, "guest.img"))
        except OSError:
            pass
        try:
            os.rmdir(work)
        except OSError:
            pass

    if failures:
        print(f"\nобраз гостя не прошёл проверку: {len(failures)} нарушений", file=sys.stderr)
        return 1
    print("\nобраз гостя проверен: dev, init-скрипты, runlevel и порядок dockerd верны")
    return 0


if __name__ == "__main__":
    sys.exit(main())
