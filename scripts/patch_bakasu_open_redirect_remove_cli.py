#!/usr/bin/env python3

from datetime import datetime
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
WORK = ROOT / ".root_modules/BakaSU-OpenRedirectRemove"
EXPECTED_COMMIT = "963810b7a14406599ced98b8d64107921b01a951"

def fail(message):
    print(f"[ERROR] {message}", file=sys.stderr)
    raise SystemExit(1)

def main():
    cli_path = WORK / "userspace/ksud/src/android/susfs/config/cli.rs"

    if not cli_path.is_file():
        fail(f"File tidak ditemukan: {cli_path}")

    commit = subprocess.check_output(
        ["git", "-C", str(WORK), "rev-parse", "HEAD"],
        text=True
    ).strip()

    if commit != EXPECTED_COMMIT:
        fail(f"Commit worktree berubah: {commit}")

    s = cli_path.read_text()

    old_import = (
        "use crate::android::susfs::{config::model::Config, enums::UidScheme};"
    )
    new_import = (
        "use crate::android::susfs::{"
        "api::prelude as api, config::model::Config, enums::UidScheme};"
    )

    if new_import not in s:
        if s.count(old_import) != 1:
            fail("Import CLI tidak sesuai.")
        s = s.replace(old_import, new_import, 1)

    old_remove = """        OpenRedirectConfigCommand::Remove { target_path } => update_config(|config| {
            config.remove_open_redirect(&target_path);
            Ok(())
        }),
"""
    new_remove = """        OpenRedirectConfigCommand::Remove { target_path } => {
            let mut config = Config::read_or_default();

            let old_rule = config.open_redirect.get(target_path.as_str()).map(|item| {
                (
                    item.target_path.clone(),
                    item.redirected_path.clone(),
                    item.uid_scheme,
                )
            });

            let kernel_target = old_rule
                .as_ref()
                .map(|item| item.0.as_str())
                .unwrap_or(target_path.as_str());

            api::remove_open_redirect(kernel_target)?;

            if old_rule.is_none() {
                return Ok(());
            }

            config.remove_open_redirect(&target_path);

            if let Err(save_error) = config.save() {
                if let Some((old_target, old_redirect, old_uid_scheme)) = old_rule {
                    if let Err(rollback_error) =
                        api::add_open_redirect(&old_target, &old_redirect, &old_uid_scheme)
                    {
                        return Err(anyhow!(
                            "SUSFS config save failed: {save_error:#}; \
                             kernel rollback also failed: {rollback_error:#}"
                        ));
                    }
                }

                return Err(save_error.context(
                    "Failed to save SUSFS config after Open Redirect REMOVE; \
                     previous kernel rule was restored when available"
                ));
            }

            Ok(())
        },
"""
    if new_remove not in s:
        if s.count(old_remove) != 1:
            fail("CLI Remove anchor tidak ditemukan tepat satu kali.")
        s = s.replace(old_remove, new_remove, 1)

    if "use anyhow::{anyhow, Context, Result, bail};" not in s:
        old_anyhow = "use anyhow::{Context, Result, bail};"
        if s.count(old_anyhow) != 1:
            fail("Import anyhow tidak sesuai.")
        s = s.replace(
            old_anyhow,
            "use anyhow::{anyhow, Context, Result, bail};",
            1
        )

    backup_dir = Path.home() / (
        "onyx-bakasu-open-redirect-cli-"
        + datetime.now().strftime("%Y%m%d-%H%M%S")
    )
    backup_dir.mkdir(parents=True, exist_ok=False)
    shutil.copy2(cli_path, backup_dir / "cli.rs")
    cli_path.write_text(s)

    print("[OK] CLI REMOVE now calls kernel API.")
    print("[OK] Config save failure attempts kernel rollback.")
    print(f"[BACKUP] {backup_dir}")
    print(f"[WORKTREE] {WORK}")

if __name__ == "__main__":
    main()
