#!/usr/bin/env python3
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_PATCH = ROOT / ".root_modules/susfs4ksu/kernel_patches/50_add_susfs_in_gki-android15-6.6.patch"
PATCH = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else DEFAULT_PATCH
NS = ROOT / "fs/proc_namespace.c"
FD = ROOT / "fs/proc/fd.c"

def fail(message):
    print(f"ERROR: {message}", file=sys.stderr)
    raise SystemExit(1)

def extract_namespace_patch():
    if not PATCH.is_file():
        fail(f"File patch SUSFS tidak ditemukan: {PATCH}")

    text = PATCH.read_text()
    marker = "diff --git a/fs/proc_namespace.c b/fs/proc_namespace.c\n"
    start = text.find(marker)
    if start < 0:
        fail("proc_namespace patch tidak ditemukan")

    end = text.find("\ndiff --git ", start + len(marker))
    if end < 0:
        fail("batas akhir proc_namespace patch tidak ditemukan")

    return text[start:end]

def added_function(patch, name):
    lines = patch.splitlines()
    start = None

    for i, line in enumerate(lines):
        if line.startswith("+static int " + name + "("):
            start = i
            break

    if start is None:
        fail(f"fungsi resmi {name} tidak ditemukan")

    result = []
    depth = 0
    opened = False

    for line in lines[start:]:
        if not line.startswith("+"):
            break

        code_line = line[1:]
        result.append(code_line)

        depth += code_line.count("{") - code_line.count("}")
        if "{" in code_line:
            opened = True

        if opened and depth == 0:
            return "\n".join(result)

    fail(f"ekstraksi fungsi {name} tidak lengkap")

def replace_once(text, old, new, label):
    count = text.count(old)
    if count != 1:
        fail(f"{label}: pola ditemukan {count} kali, seharusnya 1")
    return text.replace(old, new, 1)

def patch_namespace():
    s = NS.read_text()
    patch = extract_namespace_patch()

    if "susfs_show_vfsmnt" in s:
        print("INFO: SUS Mount namespace sudah dipatch")
        return

    old_decl = """extern bool susfs_hide_sus_mnts_for_non_su_procs;
extern bool susfs_is_current_ksu_domain(void);"""

    new_decl = """extern struct static_key_false susfs_is_hide_sus_mnts_for_non_su_procs_enabled;
extern bool susfs_is_current_ksu_domain(void);"""

    s = replace_once(s, old_decl, new_decl, "deklarasi SUS Mount")

    filters = [
        ("show_vfsmnt", "show_mountinfo"),
        ("show_mountinfo", "show_vfsstat"),
        ("show_vfsstat", "mounts_open_common"),
    ]

    for function, next_function in filters:
        pattern = (
            r"(?<=\n)([ \t]*)#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n"
            r".*?"
            r"\1#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n"
        )
        start = s.find("static int " + function + "(")
        end = s.find("static int " + next_function + "(", start + 1)
        if start < 0 or end < 0:
            fail(f"batas fungsi {function} tidak ditemukan")

        section = s[start:end]
        section2, count = re.subn(pattern, "", section, count=1, flags=re.S)
        if count != 1:
            fail(f"filter lama dalam {function} tidak ditemukan")
        s = s[:start] + section2 + s[end:]

    # Ambil tiga fungsi dari patch resmi SUSFS v2.4.0.
    funcs = [
        added_function(patch, "susfs_show_vfsmnt"),
        added_function(patch, "susfs_show_mountinfo"),
        added_function(patch, "susfs_show_vfsstat"),
    ]

    anchor = "static int mounts_open_common("
    if s.count(anchor) != 1:
        fail("anchor mounts_open_common tidak unik")

    s = s.replace(
        anchor,
        "#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n"
        + "\n\n".join(funcs)
        + "\n#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n\n"
        + anchor,
        1,
    )

    open_blocks = [
        ("mounts_open", "show_vfsmnt", "susfs_show_vfsmnt"),
        ("mountinfo_open", "show_mountinfo", "susfs_show_mountinfo"),
        ("mountstats_open", "show_vfsstat", "susfs_show_vfsstat"),
    ]

    for opener, original, susfs in open_blocks:
        old = (
            f"static int {opener}(struct inode *inode, struct file *file)\n"
            "{\n"
            f"\treturn mounts_open_common(inode, file, {original});\n"
            "}"
        )
        # Source Kono-Ha menggunakan empat spasi.
        if old not in s:
            old = (
                f"static int {opener}(struct inode *inode, struct file *file)\n"
                "{\n"
                f"    return mounts_open_common(inode, file, {original});\n"
                "}"
            )

        new = (
            f"static int {opener}(struct inode *inode, struct file *file)\n"
            "{\n"
            "#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n"
            "    if (static_branch_likely(&susfs_is_hide_sus_mnts_for_non_su_procs_enabled)) {\n"
            "        if (likely(!susfs_is_current_ksu_domain()))\n"
            f"            return mounts_open_common(inode, file, {susfs});\n"
            "    }\n"
            "#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n"
            f"    return mounts_open_common(inode, file, {original});\n"
            "}"
        )
        s = replace_once(s, old, new, opener)

    NS.write_text(s)
    print("OK: proc_namespace.c menggunakan SUSFS v2.4.0")

def patch_fd():
    s = FD.read_text()

    # Remove unsupported Open Redirect fdinfo declaration.
    declaration = re.compile(
        r"#ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT\n"
        r"extern int susfs_open_redirect_spoof_seq_show\(.*?\);\n"
        r"#endif // #ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT\n"
    )
    s, decl_count = declaration.subn("", s, count=1)

    # Remove variables used only by the unsupported API.
    variables = re.compile(
        r"#ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT\n"
        r"[ \t]*int mnt_id = 0;\n"
        r"[ \t]*unsigned long ino = 0;\n"
        r"#endif // #ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT\n"
    )
    s, var_count = variables.subn("", s, count=1)

    # Remove only the unsupported Open Redirect fdinfo implementation.
    block = re.compile(
        r"#ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT\n"
        r"[ \t]*if \(SUSFS_IS_INODE_OPEN_REDIRECT\(file_inode\(file\)\)\) \{\n"
        r".*?"
        r"[ \t]*\}\n"
        r"#endif // #ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT\n",
        re.S,
    )
    s, block_count = block.subn("", s, count=1)

    if "susfs_open_redirect_spoof_seq_show" in s:
        fail("API Open Redirect fdinfo lama masih ditemukan")

    # Narrow the susfs_def.h include guard to SUS Mount only.
    include_pattern = re.compile(
        r"#if defined\(CONFIG_KSU_SUSFS_SUS_MOUNT\) \|\| "
        r"defined\(CONFIG_KSU_SUSFS_OPEN_REDIRECT\)\n"
        r"(#include <linux/susfs_def\.h>)\n"
        r"#endif // #if defined\(CONFIG_KSU_SUSFS_SUS_MOUNT\) \|\| "
        r"defined\(CONFIG_KSU_SUSFS_OPEN_REDIRECT\)"
    )
    s, include_count = include_pattern.subn(
        "#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\n"
        r"\1" + "\n#endif // #ifdef CONFIG_KSU_SUSFS_SUS_MOUNT",
        s,
        count=1,
    )

    # The shared orig_flow labels are needed only by SUS Mount.
    label_pattern = re.compile(
        r"#if defined\(CONFIG_KSU_SUSFS_SUS_MOUNT\) \|\| "
        r"defined\(CONFIG_KSU_SUSFS_OPEN_REDIRECT\)(\n[ \t]*orig_flow:)"
    )
    s, label_count = label_pattern.subn(
        "#ifdef CONFIG_KSU_SUSFS_SUS_MOUNT\\1",
        s,
        count=1,
    )

    if "susfs_open_redirect_spoof_seq_show" in s:
        fail("API Open Redirect fdinfo lama masih ditemukan")

    FD.write_text(s)
    print(
        "OK: fs/proc/fd.c kompatibel dengan SUSFS v2.4.0 "
        f"(declaration={decl_count}, variables={var_count}, "
        f"block={block_count}, include={include_count}, labels={label_count})"
    )

patch_namespace()
patch_fd()
