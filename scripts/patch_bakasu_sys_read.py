#!/usr/bin/env python3
import re
import sys
from pathlib import Path

if len(sys.argv) != 3:
    raise SystemExit("Usage: patch_bakasu_sys_read.py <read_write.c> <root>")

path = Path(sys.argv[1])
root = sys.argv[2].lower()

if not path.is_file():
    raise SystemExit(f"ERROR: file not found: {path}")

old_decl = re.compile(
    r'extern\s+__attribute__\(\(cold\)\)\s+'
    r'void\s+ksu_handle_sys_read\s*'
    r'\(\s*unsigned\s+int\s+fd\s*\)\s*;'
)

new_decl = re.compile(
    r'extern\s+__attribute__\(\(cold\)\)\s+'
    r'int\s+ksu_handle_sys_read\s*'
    r'\(\s*unsigned\s+int\s+fd\s*,\s*'
    r'char\s+__user\s*\*\*\s*buf_ptr\s*,\s*'
    r'size_t\s*\*\s*count_ptr\s*\)\s*;'
)

old_call = re.compile(
    r'(?m)^([ \t]*)ksu_handle_sys_read\s*\(\s*fd\s*\)\s*;[ \t]*$'
)

new_call = re.compile(
    r'(?m)^([ \t]*)ksu_handle_sys_read\s*'
    r'\(\s*fd\s*,\s*&buf\s*,\s*&count\s*\)\s*;[ \t]*$'
)

text = path.read_text()

old_d = list(old_decl.finditer(text))
new_d = list(new_decl.finditer(text))
old_c = list(old_call.finditer(text))
new_c = list(new_call.finditer(text))

if root == "bakasu":
    if len(new_d) == 1 and len(new_c) == 1:
        print("[OK] BakaSU sys_read hook already configured.")
        sys.exit(0)

    if len(old_d) != 1 or len(old_c) != 1 or new_d or new_c:
        raise SystemExit("[ERROR] Unexpected BakaSU source pattern. No changes made.")

    text, n = old_decl.subn(
        lambda _: (
            "extern __attribute__((cold)) "
            "int ksu_handle_sys_read(unsigned int fd, "
            "char __user **buf_ptr, size_t *count_ptr);"
        ),
        text,
        count=1
    )
    if n != 1:
        raise SystemExit("[ERROR] Declaration replacement failed.")

    text, n = old_call.subn(
        lambda m: m.group(1) + "ksu_handle_sys_read(fd, &buf, &count);",
        text,
        count=1
    )

else:
    if len(old_d) == 1 and len(old_c) == 1:
        print(f"[OK] {root} sys_read hook already configured.")
        sys.exit(0)

    if len(new_d) != 1 or len(new_c) != 1 or old_d or old_c:
        raise SystemExit("[ERROR] Unexpected non-BakaSU source pattern. No changes made.")

    text, n = new_decl.subn(
        lambda _: (
            "extern __attribute__((cold)) "
            "void ksu_handle_sys_read(unsigned int fd);"
        ),
        text,
        count=1
    )
    if n != 1:
        raise SystemExit("[ERROR] Declaration revert failed.")

    text, n = new_call.subn(
        lambda m: m.group(1) + "ksu_handle_sys_read(fd);",
        text,
        count=1
    )

if n != 1:
    raise SystemExit("[ERROR] Call replacement failed. No file written.")

path.write_text(text)
print(f"[OK] sys_read hook configured for {root}.")
