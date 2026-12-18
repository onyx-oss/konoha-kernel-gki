#!/usr/bin/env python3

from datetime import datetime
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
WORK = ROOT / ".root_modules/BakaSU-OpenRedirectRemove"
EXPECTED_COMMIT = "963810b7a14406599ced98b8d64107921b01a951"

FILES = [
    WORK / "kernel/supercall/dispatch.c",
    WORK / "userspace/ksud/src/android/susfs/api/magic.rs",
    WORK / "userspace/ksud/src/android/susfs/api/features/open_redirect.rs",
    WORK / "userspace/ksud/src/android/susfs/api/prelude.rs",
]

def fail(message):
    print(f"[ERROR] {message}", file=sys.stderr)
    raise SystemExit(1)

def replace_once(text, old, new, label):
    count = text.count(old)
    if count != 1:
        fail(f"{label}: anchor harus tepat 1 kali, ditemukan {count}")
    return text.replace(old, new, 1)

def git(*args):
    return subprocess.check_output(
        ["git", "-C", str(WORK), *args],
        text=True
    ).strip()

def main():
    if not (WORK / ".git").exists():
        fail(f"Worktree tidak ditemukan: {WORK}")

    commit = git("rev-parse", "HEAD")
    if commit != EXPECTED_COMMIT:
        fail(f"Commit worktree tidak sesuai: {commit}")

    if git("status", "--porcelain"):
        fail("Worktree sudah memiliki perubahan. Tidak akan menimpanya.")

    dispatch_path, magic_path, api_path, prelude_path = FILES

    contents = {}
    for path in FILES:
        if not path.is_file():
            fail(f"File tidak ditemukan: {path}")
        contents[path] = path.read_text()

    dispatch = contents[dispatch_path]
    magic = contents[magic_path]
    api = contents[api_path]
    prelude = contents[prelude_path]

    # BakaSU kernel dispatch.
    dispatch_anchor = """#ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT
    case CMD_SUSFS_ADD_OPEN_REDIRECT: {
        susfs_add_open_redirect(arg);
        return 0;
    }
#endif //#ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT
"""
    dispatch_replacement = """#ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT
    case CMD_SUSFS_ADD_OPEN_REDIRECT: {
        susfs_add_open_redirect(arg);
        return 0;
    }
    case CMD_SUSFS_REMOVE_OPEN_REDIRECT: {
        susfs_remove_open_redirect(arg);
        return 0;
    }
#endif //#ifdef CONFIG_KSU_SUSFS_OPEN_REDIRECT
"""
    dispatch = replace_once(
        dispatch, dispatch_anchor, dispatch_replacement,
        "BakaSU dispatch"
    )

    # Userspace command ID.
    magic_anchor = (
        "pub(super) const CMD_SUSFS_ADD_OPEN_REDIRECT: u64 = 0x555c0;\n"
    )
    magic = replace_once(
        magic,
        magic_anchor,
        magic_anchor
        + "pub(super) const CMD_SUSFS_REMOVE_OPEN_REDIRECT: u64 = 0x555c1;\n",
        "BakaSU magic.rs"
    )

    # Userspace ABI and API.
    if "pub fn remove_open_redirect(" in api:
        fail("API REMOVE sudah ada; tidak akan menimpa implementasi.")

    if not api.rstrip().endswith("}"):
        fail("Akhir file open_redirect.rs tidak sesuai dugaan.")

    api_addition = r'''

#[repr(C)]
struct SusfsOpenRedirectRemove {
    target_pathname: [u8; SUSFS_MAX_LEN_PATHNAME],
    err: i32,
}

impl Default for SusfsOpenRedirectRemove {
    fn default() -> Self {
        Self {
            target_pathname: [0; SUSFS_MAX_LEN_PATHNAME],
            err: 0,
        }
    }
}

/*
 * Match ADD's canonical path when the target exists. If it has already
 * been removed, canonicalize its parent and retain the final path component.
 */
fn canonicalize_target_for_remove(target_path: &str) -> Result<std::path::PathBuf> {
    use std::path::Path;

    let path = Path::new(target_path);

    match fs::canonicalize(path) {
        Ok(path) => Ok(path),
        Err(original_error) => {
            let file_name = path.file_name().ok_or_else(|| {
                anyhow!(
                    "Invalid Open Redirect target '{}': {}",
                    target_path,
                    original_error
                )
            })?;

            let parent = path
                .parent()
                .filter(|parent| !parent.as_os_str().is_empty())
                .unwrap_or_else(|| Path::new("."));

            Ok(fs::canonicalize(parent)?.join(file_name))
        }
    }
}

pub fn remove_open_redirect(target_path: &str) -> Result<()> {
    let abs_target = canonicalize_target_for_remove(target_path)?;
    let abs_target = abs_target
        .to_str()
        .ok_or(anyhow!("Invalid target path encoding!"))?;

    if abs_target.as_bytes().len() >= SUSFS_MAX_LEN_PATHNAME {
        return Err(anyhow!(
            "Open Redirect target path is too long (maximum 255 bytes)"
        ));
    }

    let mut info = SusfsOpenRedirectRemove::default();

    str_to_c_array(abs_target, &mut info.target_pathname);
    info.err = ERR_CMD_NOT_SUPPORTED;

    susfsctl(CMD_SUSFS_REMOVE_OPEN_REDIRECT, &mut info);

    // The requested state is already achieved if the kernel has no entry.
    if info.err == -libc::ENOENT {
        return Ok(());
    }

    parse_err(CMD_SUSFS_REMOVE_OPEN_REDIRECT, info.err)?;
    Ok(())
}
'''
    api = api.rstrip() + "\n" + api_addition

    # Export REMOVE through the existing API prelude.
    prelude_anchor = "    open_redirect::add_open_redirect,\n"
    prelude = replace_once(
        prelude,
        prelude_anchor,
        "    open_redirect::{add_open_redirect, remove_open_redirect},\n",
        "API prelude"
    )

    updated = {
        dispatch_path: dispatch,
        magic_path: magic,
        api_path: api,
        prelude_path: prelude,
    }

    backup_dir = Path.home() / (
        "onyx-bakasu-open-redirect-api-"
        + datetime.now().strftime("%Y%m%d-%H%M%S")
    )
    backup_dir.mkdir(parents=True, exist_ok=False)

    for path in FILES:
        destination = backup_dir / path.relative_to(WORK)
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(path, destination)

    for path, text in updated.items():
        path.write_text(text)

    print("[OK] BakaSU Open Redirect REMOVE dispatch/API terpasang.")
    print(f"[BACKUP] {backup_dir}")
    print(f"[WORKTREE] {WORK}")
    print(f"[COMMIT] {commit}")

if __name__ == "__main__":
    main()
