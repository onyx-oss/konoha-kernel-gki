#!/usr/bin/env python3
import re
from pathlib import Path
import sys

root = Path(sys.argv[1]).resolve()
statfs = root / "fs/statfs.c"

if not statfs.is_file():
    sys.exit("ERROR: fs/statfs.c tidak ditemukan")

src = statfs.read_text()

# 1. Pastikan header SUSFS tersedia untuk konfigurasi KSU_SUSFS.
old_include = """#if defined(CONFIG_KSU_SUSFS_SUS_MOUNT) || defined(CONFIG_KSU_SUSFS_OPEN_REDIRECT)
#include <linux/susfs_def.h>
#endif // #if defined(CONFIG_KSU_SUSFS_SUS_MOUNT) || defined(CONFIG_KSU_SUSFS_OPEN_REDIRECT)"""

new_include = """#ifdef CONFIG_KSU_SUSFS
#include <linux/susfs_def.h>
#endif // CONFIG_KSU_SUSFS"""

if old_include in src:
    src = src.replace(old_include, new_include, 1)
elif new_include not in src:
    sys.exit("ERROR: include SUSFS tidak ditemukan; tidak mengubah file.")

# 2. Tambahkan deklarasi fungsi KSTAT sebelum helper.
extern_block = """#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT
extern bool susfs_is_inode_sus_kstat(struct inode *inode, bool *out_is_fuse);
extern int susfs_sus_kstat_spoof_vfs_statfs(struct inode *inode, struct kstatfs *buf, bool *is_fuse);
#endif // CONFIG_KSU_SUSFS_SUS_KSTAT

"""

if "extern bool susfs_is_inode_sus_kstat" not in src:
    anchor = """int vfs_get_fsid(struct dentry *dentry, __kernel_fsid_t *fsid)"""
    if src.count(anchor) != 1:
        sys.exit("ERROR: lokasi deklarasi extern tidak ditemukan.")
    src = src.replace(anchor, extern_block + anchor, 1)

# 3. Tambahkan helper setelah statfs_by_dentry().
helper = r'''
#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT
static int susfs_statfs_by_dentry(struct dentry *dentry,
                                  struct vfsmount *mnt,
                                  struct kstatfs *buf,
                                  bool *is_fuse)
{
        int retval;

        if (!dentry->d_sb->s_op->statfs)
                return -ENOSYS;

        memset(buf, 0, sizeof(*buf));
        retval = security_sb_statfs(dentry);
        if (retval)
                return retval;

        if (!susfs_sus_kstat_spoof_vfs_statfs(
                    d_backing_inode(dentry), buf, is_fuse)) {
                if (buf->f_frsize == 0)
                        buf->f_frsize = buf->f_bsize;
                return 0;
        }

        retval = dentry->d_sb->s_op->statfs(dentry, buf);
        if (retval == 0) {
                buf->f_flags = calculate_f_flags(mnt);
                if (buf->f_frsize == 0)
                        buf->f_frsize = buf->f_bsize;
        }

        return retval;
}
#endif // CONFIG_KSU_SUSFS_SUS_KSTAT

'''

if "static int susfs_statfs_by_dentry(" not in src:
    anchor = """int vfs_get_fsid(struct dentry *dentry, __kernel_fsid_t *fsid)"""
    if src.count(anchor) != 1:
        sys.exit("ERROR: lokasi penyisipan helper tidak unik.")
    src = src.replace(anchor, helper + anchor, 1)

# 4. Tambahkan pemeriksaan KSTAT di awal vfs_statfs().
kstat_call = """#ifdef CONFIG_KSU_SUSFS_SUS_KSTAT
        if (susfs_is_current_app_uid()) {
                struct inode *inode = d_backing_inode(path->dentry);
                bool is_fuse = false;

                if (susfs_is_inode_sus_kstat(inode, &is_fuse))
                        return susfs_statfs_by_dentry(
                                path->dentry, path->mnt, buf, &is_fuse);
        }
#endif // CONFIG_KSU_SUSFS_SUS_KSTAT

"""

if kstat_call.strip() not in src:
    pattern = re.compile(
        r'(int vfs_statfs\s*\(const struct path \*path,\s*'
        r'struct kstatfs \*buf\)\s*\{\s*int error;\s*)'
    )
    src, count = pattern.subn(
        lambda m: m.group(1) + kstat_call,
        src,
        count=1
    )
    if count != 1:
        sys.exit("ERROR: pola awal vfs_statfs tidak ditemukan secara unik.")

# Pastikan struktur SUS_MOUNT dan OPEN_REDIRECT tetap ada.
for required in (
    "CONFIG_KSU_SUSFS_SUS_MOUNT",
    "CONFIG_KSU_SUSFS_OPEN_REDIRECT",
    "susfs_open_redirect_spoof_vfs_statfs",
    "susfs_get_non_sus_vfsmnt_from_vfsmnt",
):
    if required not in src:
        sys.exit(f"ERROR: integrasi lama hilang: {required}")

backup = statfs.with_name("statfs.c.pre-susfs-kstat")
if not backup.exists():
    backup.write_text(statfs.read_text())
    print(f"Backup dibuat: {backup}")

statfs.write_text(src)
print("PASS: SUSFS KSTAT integration applied to fs/statfs.c")
