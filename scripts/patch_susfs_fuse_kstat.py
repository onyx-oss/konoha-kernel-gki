#!/usr/bin/env python3
import sys
from pathlib import Path

if len(sys.argv) != 2:
    raise SystemExit("Usage: patch_susfs_fuse_kstat.py <fs/susfs.c>")

path = Path(sys.argv[1])
if not path.is_file():
    raise SystemExit(f"ERROR: source not found: {path}")

src = path.read_text()

start_marker = "int susfs_sus_kstat_spoof_vfs_statfs("
end_marker = "\nvoid susfs_sus_kstat_spoof_inotify_fdinfo("

if src.count(start_marker) != 1 or src.count(end_marker) != 1:
    raise SystemExit("ERROR: KSTAT function boundaries missing or duplicated.")

if '#include "fuse/fuse_i.h"' not in src:
    raise SystemExit("ERROR: fuse/fuse_i.h include is missing.")

start = src.index(start_marker)
end = src.index(end_marker, start)

old_function = src[start:end]

required = (
    "struct fuse_inode *fi = NULL;",
    "if (!inode || !buf || !is_fuse)",
    "if (!fi || !fi->inode.i_sb)",
    "entry->target_dev == target_inode->i_sb->s_dev",
    "entry->is_fuse == *is_fuse",
)

if all(item in old_function for item in required):
    print("[=] SUSFS FUSE-KSTAT implementation already verified.")
    sys.exit(0)

if (
    "struct fuse_inode *fi" in old_function
    or "entry->is_fuse == *is_fuse" in old_function
    or "if (!inode || !buf || !is_fuse)" in old_function
):
    raise SystemExit("ERROR: Partial or unexpected FUSE-KSTAT patch detected.")

if "entry->target_dev == inode->i_sb->s_dev" not in old_function:
    raise SystemExit("ERROR: Upstream KSTAT implementation did not match expected pattern.")

new_function = r'''int susfs_sus_kstat_spoof_vfs_statfs(struct inode *inode, struct kstatfs *buf, bool *is_fuse) {
        struct st_susfs_sus_kstat_hlist *entry = NULL;
        struct fuse_inode *fi = NULL;
        struct inode *target_inode = inode;

        if (!inode || !buf || !is_fuse)
                return -EINVAL;

        if (*is_fuse) {
                fi = get_fuse_inode(inode);
                if (!fi || !fi->inode.i_sb)
                        return -EINVAL;
                target_inode = &fi->inode;
        }

        rcu_read_lock();
        hash_for_each_possible_rcu(SUS_KSTAT_HLIST, entry, node, target_inode->i_ino) {
                if (entry->target_dev == target_inode->i_sb->s_dev &&
                    entry->is_fuse == *is_fuse) {
                        SUSFS_LOGI("spoofing kstat for vfs_statfs, target_ino: %lu, target_dev: %u\n",
                                   target_inode->i_ino, target_inode->i_sb->s_dev);
                        memcpy(buf, &entry->spoofed_kstatfs, sizeof(struct kstatfs));
                        rcu_read_unlock();
                        return 0;
                }
        }
        rcu_read_unlock();
        return -EINVAL;
}'''

path.write_text(src[:start] + new_function + src[end:])
print("[+] SUSFS FUSE-KSTAT patch applied.")
