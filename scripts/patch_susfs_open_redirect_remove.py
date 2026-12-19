#!/usr/bin/env python3

from datetime import datetime
from pathlib import Path
import os
import re
import shutil
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent

DEF_PATH = ROOT / "include/linux/susfs_def.h"
HEADER_PATH = ROOT / "include/linux/susfs.h"
SUSFS_PATH = ROOT / "fs/susfs.c"
COMPAT_PATH = ROOT / "fs/susfs_ksu_compat.c"
SNIPPET_PATH = ROOT / "scripts/patches/susfs_remove_open_redirect.c.inc"

SIGNATURE = "void susfs_remove_open_redirect(void __user **user_info)"
COMMAND = "CMD_SUSFS_REMOVE_OPEN_REDIRECT"
COMMAND_DEFINE = "#define CMD_SUSFS_REMOVE_OPEN_REDIRECT 0x555c1"

def fail(message):
    print(f"[ERROR] {message}", file=sys.stderr)
    raise SystemExit(1)

def read_required(path):
    if not path.is_file():
        fail(f"File tidak ditemukan: {path}")
    return path.read_text()

def validate_remove_function(function):
    required = (
        "reverse_match_count != 1",
        "duplicate reverse partner detected",
        "synchronize_srcu(&susfs_srcu_open_redirect)",
        "hash_del_rcu(&pairs[i].forward->node)",
        "hash_del_rcu(&pairs[i].reverse->node)",
    )
    missing = [item for item in required if item not in function]
    if missing:
        fail("Implementasi REMOVE bukan versi yang diaudit: " + ", ".join(missing))

def atomic_write(path, content):
    fd, temp_name = tempfile.mkstemp(
        prefix=path.name + ".",
        suffix=".tmp",
        dir=path.parent,
    )
    try:
        with os.fdopen(fd, "w") as handle:
            handle.write(content)
        os.replace(temp_name, path)
    except Exception:
        try:
            os.unlink(temp_name)
        except FileNotFoundError:
            pass
        raise

def main():
    paths = (DEF_PATH, HEADER_PATH, SUSFS_PATH, COMPAT_PATH)
    contents = {path: read_required(path) for path in paths}

    if not SNIPPET_PATH.is_file():
        fail(f"Snippet implementasi tidak ditemukan: {SNIPPET_PATH}")

    snippet = SNIPPET_PATH.read_text().rstrip() + "\n"
    if snippet.count(SIGNATURE) != 1:
        fail("Snippet harus berisi tepat satu fungsi REMOVE.")
    validate_remove_function(snippet)

    def_text = contents[DEF_PATH]
    header_text = contents[HEADER_PATH]
    susfs_text = contents[SUSFS_PATH]
    compat_text = contents[COMPAT_PATH]

    # 1. Command ID: validasi berdasarkan file definisinya sendiri.
    define_matches = re.findall(
        r"(?m)^#define\s+CMD_SUSFS_REMOVE_OPEN_REDIRECT\s+(0x[0-9a-fA-F]+)\s*$",
        def_text,
    )
    if len(define_matches) > 1:
        fail("Definisi command REMOVE duplikat di susfs_def.h.")
    if define_matches:
        if define_matches[0].lower() != "0x555c1":
            fail("Command REMOVE sudah ada tetapi ID bukan 0x555c1.")
    else:
        if COMMAND in def_text:
            fail("Marker command ditemukan tetapi definisinya tidak valid.")
        add_anchor = "#define CMD_SUSFS_ADD_OPEN_REDIRECT 0x555c0"
        if def_text.count(add_anchor) != 1:
            fail("Anchor ADD_OPEN_REDIRECT tidak ditemukan tepat satu kali.")
        def_text = def_text.replace(
            add_anchor, add_anchor + "\n" + COMMAND_DEFINE, 1
        )

    # 2. ABI struct dan prototype: kedua marker harus berada di susfs.h.
    struct_marker = "struct st_susfs_open_redirect_remove"
    struct_count = header_text.count(struct_marker)
    proto_count = header_text.count(SIGNATURE + ";")

    if struct_count > 1 or proto_count > 1:
        fail("Struct atau prototype REMOVE duplikat di susfs.h.")

    if bool(struct_count) != bool(proto_count):
        fail("Struct/prototype REMOVE hanya terpasang sebagian di susfs.h.")

    if not struct_count:
        open_struct = "struct st_susfs_open_redirect_hlist {"
        if header_text.count(open_struct) != 1:
            fail("Anchor st_susfs_open_redirect_hlist tidak ditemukan tepat satu kali.")

        open_guard = "#ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT"
        guard = "#endif // #ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT"

        start = header_text.index(open_struct)
        open_start = header_text.rfind(open_guard, 0, start)
        end = header_text.find(guard, start)

        # SUSFS uses this same guard for enum, structs, and prototypes.
        # Validate the nearest enclosing block, not its global occurrence count.
        if (
            open_start < 0
            or end < 0
            or header_text.find(guard, open_start, start) >= 0
        ):
            fail("Penutup blok STRUCT CONFIG_KSU_SUSFS_OPEN_REDIRECT tidak valid.")

        new_struct = (
            "\nstruct st_susfs_open_redirect_remove {\n"
            "\tchar target_pathname[SUSFS_MAX_LEN_PATHNAME];\n"
            "\tint err;\n"
            "};\n"
        )
        header_text = header_text[:end] + new_struct + "\n" + header_text[end:]

        proto_anchor = "void susfs_add_open_redirect(void __user **user_info);"
        if header_text.count(proto_anchor) != 1:
            fail("Prototype ADD_OPEN_REDIRECT tidak ditemukan tepat satu kali.")
        header_text = header_text.replace(
            proto_anchor,
            proto_anchor + "\nvoid susfs_remove_open_redirect(void __user **user_info);",
            1,
        )

    # 3. Implementasi kernel: gunakan snippet hasil ekstraksi yang diaudit.
    function_count = susfs_text.count(SIGNATURE)
    if function_count > 1:
        fail("Fungsi REMOVE duplikat di fs/susfs.c.")

    if function_count == 1:
        start = susfs_text.index(SIGNATURE)
        brace = susfs_text.find("{", start)
        if brace < 0:
            fail("Body fungsi REMOVE yang sudah ada tidak ditemukan.")
        depth = 0
        end = None
        for pos in range(brace, len(susfs_text)):
            if susfs_text[pos] == "{":
                depth += 1
            elif susfs_text[pos] == "}":
                depth -= 1
                if depth == 0:
                    end = pos + 1
                    break
        if end is None:
            fail("Body fungsi REMOVE yang sudah ada tidak seimbang.")
        validate_remove_function(susfs_text[start:end])
    else:
        function_anchor = (
            "struct filename *susfs_open_redirect_spoof_do_sys_openat"
            "(struct inode *inode) {"
        )
        if susfs_text.count(function_anchor) != 1:
            fail("Anchor Open Redirect hook tidak ditemukan tepat satu kali.")
        susfs_text = susfs_text.replace(
            function_anchor, snippet + "\n" + function_anchor, 1
        )

    # 4. Compat dispatch: jangan menganggap marker di file lain sebagai bukti.
    dispatch_pattern = re.compile(
        r"(?m)^[ \t]*case CMD_SUSFS_REMOVE_OPEN_REDIRECT:\s*\n"
        r"[ \t]*susfs_remove_open_redirect\(arg\);\s*\n"
        r"[ \t]*return 0;"
    )
    dispatch_matches = list(dispatch_pattern.finditer(compat_text))
    marker_count = compat_text.count("case CMD_SUSFS_REMOVE_OPEN_REDIRECT:")

    if marker_count > 1 or len(dispatch_matches) > 1:
        fail("Dispatch REMOVE duplikat di fs/susfs_ksu_compat.c.")
    if marker_count == 1 and len(dispatch_matches) != 1:
        fail("Dispatch REMOVE ditemukan tetapi bentuknya tidak valid.")

    if marker_count == 0:
        add_pattern = re.compile(
            r"(?m)^(?P<i>[ \t]*)case CMD_SUSFS_ADD_OPEN_REDIRECT:\s*\n"
            r"(?P<j>[ \t]*)susfs_add_open_redirect\(arg\);\s*\n"
            r"(?P<k>[ \t]*)return 0;"
        )
        matches = list(add_pattern.finditer(compat_text))
        if len(matches) != 1:
            fail("Dispatch ADD Open Redirect tidak ditemukan tepat satu kali.")
        match = matches[0]
        inserted = (
            match.group(0)
            + "\n"
            + match.group("i") + "case CMD_SUSFS_REMOVE_OPEN_REDIRECT:\n"
            + match.group("j") + "susfs_remove_open_redirect(arg);\n"
            + match.group("k") + "return 0;"
        )
        compat_text = (
            compat_text[:match.start()]
            + inserted
            + compat_text[match.end():]
        )

    updated = {
        DEF_PATH: def_text,
        HEADER_PATH: header_text,
        SUSFS_PATH: susfs_text,
        COMPAT_PATH: compat_text,
    }

    changed = [path for path in paths if updated[path] != contents[path]]
    if not changed:
        print("[OK] Kernel Open Redirect REMOVE sudah terpasang dan lolos validasi.")
        print("[OK] Implementasi yang ada cocok dengan snippet REMOVE yang diaudit.")
        return

    backup_dir = Path.home() / (
        "onyx-open-redirect-remove-kernel-"
        + datetime.now().strftime("%Y%m%d-%H%M%S-%f")
    )
    backup_dir.mkdir(parents=True, exist_ok=False)

    for path in changed:
        destination = backup_dir / path.relative_to(ROOT)
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, destination)

    for path in changed:
        atomic_write(path, updated[path])

    print("[OK] Kernel Open Redirect REMOVE berhasil dipatch.")
    print(f"[BACKUP] {backup_dir}")
    print("[INFO] Command ID: 0x555c1")
    print("[INFO] Reverse counterpart harus cocok tepat satu kali.")
    print("[INFO] Duplikasi pasangan reverse ditolak sebelum penghapusan.")
    print("[INFO] SRCU grace period dijalankan sebelum kfree().")

if __name__ == "__main__":
    main()
