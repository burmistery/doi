#!/usr/bin/env python3
"""Собирает ISO 9660 level 3 + Joliet из OCI-расклада (oci-layout, index.json, blobs/sha256/*).

Нужен для Linux-смоука и как образец формата для будущего писателя на Swift:
сектора по 2048 Б, файлы пишутся подряд, имена в Joliet — UCS-2 до 64 символов,
что ровно покрывает 64-символьные hex-digest'ы.
"""
import os
import struct
import sys
from datetime import datetime, timezone

SECTOR = 2048


def b16(n):
    return struct.pack("<H", n) + struct.pack(">H", n)


def b32(n):
    return struct.pack("<I", n) + struct.pack(">I", n)


def rec_date(unix=None):
    if unix is None:
        unix = 0
    # фиксированная дата: детерминированный образ
    return bytes([126, 12, 15, 3, 0, 0, 0])


def joliet(name):
    return name.encode("utf-16-be")


def pad_sector(data):
    rem = len(data) % SECTOR
    if rem:
        data += b"\0" * (SECTOR - rem)
    return data


def dir_record(name_bytes, extent, size, is_dir, unix=0):
    flags = 0x02 if is_dir else 0x00
    rec_len = 33 + len(name_bytes)
    if len(name_bytes) % 2 == 0:
        rec_len += 1
    body = bytearray(rec_len)
    body[0] = rec_len
    body[1] = 0
    body[2:10] = b32(extent)
    body[10:18] = b32(size)
    body[18:25] = rec_date(unix)
    body[25] = flags
    body[26] = 0
    body[27] = 0
    body[28:32] = b16(1)
    body[32] = len(name_bytes)
    body[33:33 + len(name_bytes)] = name_bytes
    return bytes(body)


def build_tree(root):
    """Возвращает список узлов: (path, kind, abs_src, size, primary_name, joliet_name)."""
    nodes = []
    # фиксированные каталоги и файлы
    entries = []
    for name in sorted(os.listdir(root)):
        if name not in ("oci-layout", "index.json", "blobs"):
            continue
        full = os.path.join(root, name)
        if os.path.isdir(full):
            nodes.append(("blobs", "dir", None, 0, "BLOBS", "blobs"))
            sh = os.path.join(full, "sha256")
            if os.path.isdir(sh):
                nodes.append(("blobs/sha256", "dir", None, 0, "SHA256", "sha256"))
                for hexname in sorted(os.listdir(sh)):
                    p = os.path.join(sh, hexname)
                    if os.path.isfile(p):
                        size = os.path.getsize(p)
                        pname = hexname.upper() + ";1"
                        nodes.append(("blobs/sha256/" + hexname, "file", p, size, pname, hexname))
        elif os.path.isfile(full):
            size = os.path.getsize(full)
            pname = "OCI-LAYOUT;1" if name == "oci-layout" else "INDEX.JSON;1"
            nodes.append((name, "file", full, size, pname, name))
    return nodes


def build(root, out_path):
    nodes = build_tree(root)
    files = [n for n in nodes if n[1] == "file"]
    dirs = [
        ("", "ROOT", "ROOT", "ROOT"),
        ("blobs", "BLOBS", "blobs", "blobs"),
        ("blobs/sha256", "SHA256", "sha256", "sha256"),
    ]

    # размеры каталогов (в обоих деревьях)
    def dir_size(dirpath, primary):
        total = 34  # . (self)
        total += 34  # .. (parent)
        for n in nodes:
            if n[1] == "dir":
                parent = n[0].rsplit("/", 1)[0] if "/" in n[0] else ""
                if parent == dirpath:
                    name = n[4] if primary else n[5]
                    nb = name.encode("ascii") if primary else joliet(name)
                    total += 33 + len(nb) + (1 if len(nb) % 2 == 0 else 0)
            else:
                parent = n[0].rsplit("/", 1)[0] if "/" in n[0] else ""
                if parent == dirpath:
                    name = n[4] if primary else n[5]
                    nb = name.encode("ascii") if primary else joliet(name)
                    total += 33 + len(nb) + (1 if len(nb) % 2 == 0 else 0)
        return total

    dir_sizes_p = {d[0]: dir_size(d[0], True) for d in dirs}
    dir_sizes_j = {d[0]: dir_size(d[0], False) for d in dirs}

    # path tables: root, blobs, sha256 (номера 1,2,3)
    def path_table(endian, primary):
        out = bytearray()
        for idx, d in enumerate(dirs, start=1):
            path, _, p_short, j_short = d
            parent_idx = 0
            if path:
                parent_path = path.rsplit("/", 1)[0] if "/" in path else ""
                for j, d2 in enumerate(dirs, start=1):
                    if d2[0] == parent_path:
                        parent_idx = j
                        break
            if not path:
                name_b = b"\x00"
            else:
                nm = (p_short if primary else j_short)
                name_b = nm.encode("ascii") if primary else joliet(nm)
            ent = bytearray()
            ent.append(len(name_b))
            ent.append(0)
            ent.extend(struct.pack(endian + "I", 0))  # lba заполним позже (placeholder)
            ent.extend(struct.pack(endian + "H", parent_idx))
            ent.extend(name_b)
            if len(name_b) % 2:
                ent.append(0)
            out.extend(ent)
        return out

    pt_p_l = path_table("<", True)
    pt_p_m = path_table(">", True)
    pt_j_l = path_table("<", False)
    pt_j_m = path_table(">", False)

    pt_pairs = [(pt_p_l, "<"), (pt_p_m, ">"), (pt_j_l, "<"), (pt_j_m, ">")]
    pt_lbas = []
    sector = 19
    for data, _ in pt_pairs:
        pt_lbas.append(sector)
        sector += (len(data) + SECTOR - 1) // SECTOR

    # раскладываем каталоги
    dir_lba_p = {}
    dir_lba_j = {}
    for d in dirs:
        dir_lba_p[d[0]] = sector
        sector += (dir_sizes_p[d[0]] + SECTOR - 1) // SECTOR
    for d in dirs:
        dir_lba_j[d[0]] = sector
        sector += (dir_sizes_j[d[0]] + SECTOR - 1) // SECTOR

    # файлы
    file_lba = {}
    for n in files:
        file_lba[n[0]] = sector
        sector += max(1, (n[3] + SECTOR - 1) // SECTOR)

    total_sectors = sector

    # таблицы путей с настоящими LBA (root, blobs, sha256)
    def fill_pt(base, endian, primary, dir_lbas):
        data = bytearray(base)
        pos = 0
        for d in dirs:
            name_len = data[pos]
            rec_len = 1 + 1 + 4 + 2 + name_len
            if name_len % 2:
                rec_len += 1
            data[pos + 2:pos + 6] = struct.pack(endian + "I", dir_lbas[d[0]])
            pos += rec_len
        return bytes(data)

    pt_data = [
        fill_pt(pt_p_l, "<", True, dir_lba_p),
        fill_pt(pt_p_m, ">", True, dir_lba_p),
        fill_pt(pt_j_l, "<", False, dir_lba_j),
        fill_pt(pt_j_m, ">", False, dir_lba_j),
    ]

    # строим содержимое каталогов
    def make_dir(dirpath, parent_path, primary, dir_lbas, dir_sizes):
        self_lba = dir_lbas[dirpath]
        parent_lba = dir_lbas[parent_path] if parent_path else self_lba
        out = bytearray()
        out += dir_record(b"\x00", self_lba, dir_sizes[dirpath], True)
        out += dir_record(b"\x01", parent_lba, dir_sizes[parent_path] if parent_path else dir_sizes[dirpath], True)
        items = []
        for n in nodes:
            parent = n[0].rsplit("/", 1)[0] if "/" in n[0] else ""
            if parent != dirpath:
                continue
            if n[1] == "dir":
                items.append((n[4] if primary else n[5], n[0], True, dir_lbas[n[0]], dir_sizes[n[0]]))
            else:
                items.append((n[4] if primary else n[5], n[0], False, file_lba[n[0]], n[3]))
        items.sort(key=lambda x: x[0].lower())
        for name, key, is_dir, lba, size in items:
            nb = name.encode("ascii") if primary else joliet(name)
            out += dir_record(nb, lba, size, is_dir)
        return bytes(out)

    dirs_data = {}
    for d in dirs:
        parent = d[0].rsplit("/", 1)[0] if "/" in d[0] else ""
        dirs_data[("p", d[0])] = make_dir(d[0], parent, True, dir_lba_p, dir_sizes_p)
        dirs_data[("j", d[0])] = make_dir(d[0], parent, False, dir_lba_j, dir_sizes_j)

    def volume_descriptor(kind, is_joliet):
        vd = bytearray(SECTOR)
        vd[0] = kind
        if kind == 255:
            vd[1:6] = b"CD001"
            vd[6] = 1
            return bytes(vd)
        vd[1:6] = b"CD001"
        vd[6] = 1
        sysid = b"STEAD" + b" " * 27
        vid_text = "STEADIMG"
        if is_joliet:
            vid = joliet(vid_text).ljust(32, b"\x00")[:32]
            esc = b"%/E" + b"\x00" * 29
        else:
            vid = vid_text.encode("ascii").ljust(32, b" ")
            esc = b"\x00" * 32
        vd[8:40] = sysid
        vd[40:72] = vid
        vd[80:88] = b32(total_sectors)
        vd[88:120] = esc
        vd[120:124] = b16(1)
        vd[124:128] = b16(1)
        vd[128:132] = b16(SECTOR)
        vd[132:140] = b32(len(pt_data[0]))
        # L и M таблицы: primary — 0/1, joliet — 2/3
        base = 2 if is_joliet else 0
        vd[140:144] = struct.pack("<I", pt_lbas[base])
        vd[148:152] = struct.pack(">I", pt_lbas[base + 1])
        root_lba = dir_lba_j[""] if is_joliet else dir_lba_p[""]
        root_size = dir_sizes_j[""] if is_joliet else dir_sizes_p[""]
        root = dir_record(b"\x00", root_lba, root_size, True)
        root = root.ljust(34, b"\x00")[:34]
        vd[156:190] = root
        volset = ("STEAD" if not is_joliet else "STEAD").encode("ascii") if not is_joliet else joliet("STEAD")
        vd[190:318] = volset.ljust(128, b"\x00" if is_joliet else b" ")[:128]
        for off in (318, 446, 574):
            vd[off:off + 128] = b" " * 128 if not is_joliet else b"\x00" * 128
        vd[702:739] = b" " * 37
        vd[739:776] = b" " * 37
        vd[776:813] = b" " * 37
        # даты: 17 байт, простой формат
        def date17():
            return b"2026121500000000\x00"
        for off in (813, 830, 847, 864):
            vd[off:off + 17] = date17()
        vd[881] = 1
        return bytes(vd)

    image = bytearray(total_sectors * SECTOR)
    image[16 * SECTOR:17 * SECTOR] = volume_descriptor(1, False)
    image[17 * SECTOR:18 * SECTOR] = volume_descriptor(2, True)
    image[18 * SECTOR:19 * SECTOR] = volume_descriptor(255, True)
    for lba, data in zip(pt_lbas, pt_data):
        image[lba * SECTOR:lba * SECTOR + len(data)] = data
    for d in dirs:
        p = dirs_data[("p", d[0])]
        image[dir_lba_p[d[0]] * SECTOR:dir_lba_p[d[0]] * SECTOR + len(p)] = p
        j = dirs_data[("j", d[0])]
        image[dir_lba_j[d[0]] * SECTOR:dir_lba_j[d[0]] * SECTOR + len(j)] = j
    for n in files:
        with open(n[2], "rb") as f:
            data = f.read()
        lba = file_lba[n[0]]
        image[lba * SECTOR:lba * SECTOR + len(data)] = data

    tmp = out_path + ".tmp"
    with open(tmp, "wb") as f:
        f.write(image)
    os.replace(tmp, out_path)
    return total_sectors * SECTOR


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print("usage: make-oci-iso.py <oci-layout-dir> <out.iso>", file=sys.stderr)
        sys.exit(2)
    size = build(sys.argv[1], sys.argv[2])
    print(f"ISO записан: {sys.argv[2]} ({size} Б)")
