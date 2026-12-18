#!/usr/bin/env python3
import sys
from pathlib import Path

if len(sys.argv) != 2:
    raise SystemExit("Usage: patch_susfs_open_redirect_statfs.py <fs/susfs.c>")

path = Path(sys.argv[1])
if not path.is_file():
    raise SystemExit(f"ERROR: source not found: {path}")

src = path.read_text()

signature = "susfs_open_redirect_spoof_vfs_statfs("
anchor = "int susfs_open_redirect_spoof_vfs_readlink("

implementation = r'''
int susfs_open_redirect_spoof_vfs_statfs(struct inode *inode,
                                         struct kstatfs *buf)
{
        struct st_susfs_open_redirect_hlist *entry = NULL;
        int srcu_idx;

        if (!inode || !inode->i_sb || !buf)
                return -EINVAL;

        srcu_idx = srcu_read_lock(&susfs_srcu_open_redirect);

        hash_for_each_possible_rcu(OPEN_REDIRECT_HLIST, entry, node,
                                   inode->i_ino,
                                   srcu_read_lock_held(&susfs_srcu_open_redirect)) {
                if (entry->target_ino != inode->i_ino ||
                    entry->target_dev != inode->i_sb->s_dev)
                        continue;

                switch (entry->info.uid_scheme) {
                case UID_NON_APP_PROC:
                        if (current_uid().val % 100000 < 10000)
                                break;
                        goto out_srcu_read_unlock;

                case UID_ROOT_PROC_EXCEPT_SU_PROC:
                        if (current_uid().val == 0 &&
                            !susfs_is_current_ksu_domain())
                                break;
                        goto out_srcu_read_unlock;

                case UID_NON_SU_PROC:
                        if (!susfs_is_current_ksu_domain())
                                break;
                        goto out_srcu_read_unlock;

                case UID_UMOUNTED_APP_PROC:
                        if (susfs_is_current_proc_umounted_app())
                                break;
                        goto out_srcu_read_unlock;

                case UID_UMOUNTED_PROC:
                        if (susfs_is_current_proc_umounted())
                                break;
                        goto out_srcu_read_unlock;

                default:
                        goto out_srcu_read_unlock;
                }

                memcpy(buf, &entry->spoofed_kstatfs,
                       sizeof(struct kstatfs));

                srcu_read_unlock(&susfs_srcu_open_redirect, srcu_idx);
                return 0;
        }

out_srcu_read_unlock:
        srcu_read_unlock(&susfs_srcu_open_redirect, srcu_idx);
        return -ENOENT;
}

'''

count = src.count(signature)

if count == 1:
    start = src.index(signature)
    body = src[start:src.find("\nint ", start + 1)]
    required = (
        "hash_for_each_possible_rcu",
        "srcu_read_lock_held",
        "entry->target_dev",
        "entry->spoofed_kstatfs",
        "srcu_read_unlock",
    )
    missing = [item for item in required if item not in body]
    if missing:
        raise SystemExit(f"ERROR: existing implementation failed validation: {missing}")
    print("[=] Open Redirect VFS statfs implementation verified")

elif count > 1:
    raise SystemExit("ERROR: duplicate Open Redirect VFS statfs implementations")

else:
    if src.count(anchor) != 1:
        raise SystemExit("ERROR: insertion anchor missing or duplicated")

    if "DEFINE_SRCU(susfs_srcu_open_redirect);" not in src:
        raise SystemExit("ERROR: SUSFS Open Redirect SRCU declaration missing")

    src = src.replace(anchor, implementation + anchor, 1)
    path.write_text(src)
    print("[+] Open Redirect VFS statfs implementation added")

print("[+] SUSFS Open Redirect statfs patch PASS")
