#!/usr/bin/env python3
from pathlib import Path
import sys

if len(sys.argv) != 2:
    sys.exit("Usage: patch_susfs_srcu.py <path-to-susfs.c>")

p = Path(sys.argv[1])
if not p.is_file():
    sys.exit(f"[-] SUSFS source tidak ditemukan: {p}")

text = p.read_text()

original = (
    "hash_for_each_possible_rcu(OPEN_REDIRECT_HLIST, "
    "entry, node, inode->i_ino)"
)
fixed = (
    "hash_for_each_possible_rcu(OPEN_REDIRECT_HLIST, "
    "entry, node, inode->i_ino, "
    "srcu_read_lock_held(&susfs_srcu_open_redirect))"
)

original_count = text.count(original)
fixed_count = text.count(fixed)

if original_count + fixed_count != 4:
    sys.exit(
        f"[-] Jumlah iterator tidak sesuai: "
        f"original={original_count}, fixed={fixed_count}, expected=4"
    )

updated = text.replace(original, fixed)

include = "#include <linux/srcu.h>"
anchor = "#include <linux/rcupdate.h>"

if include not in updated:
    if updated.count(anchor) != 1:
        sys.exit("[-] Lokasi include SRCU tidak ditemukan secara unik.")
    updated = updated.replace(anchor, anchor + "\n" + include, 1)

if updated.count(fixed) != 4 or include not in updated:
    sys.exit("[-] Validasi patch SRCU gagal.")

if updated != text:
    p.write_text(updated)

print("[+] SUSFS SRCU patch applied/verified.")
print("[+] Four Open Redirect iterators use SRCU lockdep condition.")
print("[+] linux/srcu.h include verified.")
