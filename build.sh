#!/bin/bash
set -e

# Do not run git checkout from an EXIT trap. The build must never discard
# pre-existing user/source changes. CI uses a disposable checkout instead.

# ==========================================
# Konoha Kernel Build Script
# Usage: ./build.sh [key=value ...]
#   hz=100|250|500|1000       Timer frequency (default: 250)
#   hardened=on|off       CPU mitigations (default: on)
#   variant=stock|root|susfs  Build variant (default: stock)
#   root=bakasu|ksu-next|ksu|sukisu|yukisu|resukisu|mambosu|apatch|folkpatch  Root solution (default: bakasu)
#   kpm=on|off            KPM support (default: off, sukisu/resukisu only)
#   kpm_superkey=STRING   KPM SuperKey (required if kpm=on)
#   kpm_patch=on|off      Inject kpimg with kptools (default: on; resukisu defaults off)
#   lto=thin|full|none    LTO type (default: thin)
#   autofdo=on|off        AutoFDO (default: off; requires a matching profile)
#   droidspaces=on|off    Droidspaces support (default: off)
#   nethunter=on|off      Kali NetHunter support (default: off)
#   baseband_guard=on|off Optional Baseband-guard integration (default: off)
#   defconfig=NAME       Kernel defconfig (default: generic_le_defconfig)
# ==========================================

VERSION="1.1"

# Parse CLI arguments (key=value)
for arg in "$@"; do
    case "$arg" in
        hz=*)       HZ="${arg#*=}" ;;
        hardened=*) HARDENED="${arg#*=}" ;;
        variant=*)  VARIANT="${arg#*=}" ;;
        root=*)     ROOT="${arg#*=}" ;;
        kpm=*)      KPM="${arg#*=}" ;;
        kpm_superkey=*) KPM_SUPERKEY="${arg#*=}" ;;
        kpm_patch=*) KPM_PATCH="${arg#*=}" ;;
        lto=*)      LTO_TYPE="${arg#*=}" ;;
        autofdo=*)  AUTOFDO="${arg#*=}" ;;
        bypasscharging=*) BYPASSCHARGING="${arg#*=}" ;;
        htsr=*) HTSR="${arg#*=}" ;;
        wifi_exploit=*) WIFI_EXPLOIT="${arg#*=}" ;;
        kgsl_exploit=*) KGSL_EXPLOIT="${arg#*=}" ;;
        data_exploit=*) DATA_EXPLOIT="${arg#*=}" ;;
        droidspaces=*) DROIDSPACES="${arg#*=}" ;;
        nethunter=*) NETHUNTER="${arg#*=}" ;;
        baseband_guard=*) BASEBAND_GUARD="${arg#*=}" ;;
        defconfig=*) DEFCONFIG="${arg#*=}" ;;
        debug=*) DEBUG_MODE="${arg#*=}" ;;
        kernel_name=*) KERNEL_NAME="${arg#*=}" ;;
        spoof_uname=*) SPOOF_UNAME="${arg#*=}" ;;

    esac
done


echo "Applying Custom Kernel Name and Spoof Uname..."
DEFCONFIG="${DEFCONFIG:-generic_le_defconfig}"
DEFCONFIG_FILE="$(pwd)/arch/arm64/configs/$DEFCONFIG"
if [ ! -f "$DEFCONFIG_FILE" ]; then
    echo "[-] Defconfig not found: $DEFCONFIG_FILE"
    exit 1
fi
# Kernel name is applied to the generated output config after device fragments.

# ==========================================
# Non-Interactive Mode (Defaults)
# ==========================================
if [ "$#" -gt 0 ]; then
    NON_INTERACTIVE=1
    [ -z "$HZ" ] && HZ=500
    [ -z "$HARDENED" ] && HARDENED="on"
    [ -z "$VARIANT" ] && VARIANT="stock"
    [ -z "$ROOT" ] && [ "$VARIANT" != "stock" ] && ROOT="bakasu"
    [ -z "$KPM" ] && KPM="off"
    [ -z "$LTO_TYPE" ] && LTO_TYPE="thin"
    [ -z "$BYPASSCHARGING" ] && BYPASSCHARGING="off"
    [ -z "$DROIDSPACES" ] && DROIDSPACES="off"
    [ -z "$NETHUNTER" ] && NETHUNTER="off"
    [ -z "$BASEBAND_GUARD" ] && BASEBAND_GUARD="off"
    [ -z "$DEBUG_MODE" ] && DEBUG_MODE="off"
else
    NON_INTERACTIVE=0
fi

if [ "$VARIANT" != "stock" ] && [ "$ROOT" == "none" ]; then
    echo "[-] Root Method 'none' is only valid for stock builds."
    exit 2
fi

case "$ROOT" in
    none|bakasu|ksu|ksu-next|sukisu|yukisu|resukisu|mambosu|apatch|folkpatch)
        ;;
    *)
        echo "[-] Invalid Root Method: $ROOT"
        exit 2
        ;;
esac

# ==========================================
# Paths
# ==========================================
KERNEL_DIR=$(pwd)

# Build-owned temporary directories.
MODULES_STAGE_DIR=""
TEMP_DIR=""
NH_MODULE_STAGE=""

cleanup_build_dirs() {
    local build_status=$?
    trap - EXIT
    local dir

    for dir in "$MODULES_STAGE_DIR" "$TEMP_DIR" "$NH_MODULE_STAGE"; do
        [ -n "$dir" ] || continue

        case "$dir" in
            "$KERNEL_DIR"/.nethunter-modules.*|\
            "$KERNEL_DIR"/.anykernel_temp.*|\
            "$KERNEL_DIR"/.nethunter-module-package.*)
                rm -rf -- "$dir" || printf \
                    '[-] Warning: failed to remove temporary directory: %s\n' \
                    "$dir" >&2
                ;;
            *)
                printf '[-] Warning: refusing unexpected cleanup path: %s\n' \
                    "$dir" >&2
                ;;
        esac
    done

    exit "$build_status"
}

trap cleanup_build_dirs EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
MAIN=$(readlink -f "$KERNEL_DIR/..")
CLANG_DIR="$MAIN/toolchains/clang"
OUT_DIR="$KERNEL_DIR/out"
ZIMAGE_DIR="$OUT_DIR/arch/arm64/boot"
MODULES_DIR="$KERNEL_DIR/.root_modules"
ROOT_MODULE_DIR=""
BAKASU_SOURCE_DIR="${BAKASU_SOURCE_DIR:-}"
BUILD_START=$(date +"%s")

# ==========================================
# Interactive Menus (only if not set via CLI/env)
# ==========================================

# Performance profile is fixed at 500 Hz.
if [ -z "$HZ" ]; then
    HZ=500
fi

if [ "$HZ" != "500" ]; then
    echo "[-] This project supports Performance profile only (500 Hz). Requested HZ=$HZ"
    exit 1
fi

# 2. Hardened Security
if [ -z "$HARDENED" ]; then
    echo "=========================================="
    echo "         Hardened Security Mode           "
    echo "=========================================="
    echo " 1) OFF (not recommended)"
    echo " 2) ON  (CPU mitigations enabled; default)"
    read -p "Enter choice [1-2] (default 2): " _c
    [ "${_c:-2}" == "1" ] && HARDENED="off" || HARDENED="on"
fi

# 3. Build Variant
if [ -z "$VARIANT" ]; then
    echo "=========================================="
    echo "          Select Build Variant            "
    echo "=========================================="
    echo " 1) Non-Root (Stock - default)"
    echo " 2) Root Only"
    echo " 3) Root + SUSFS"
    read -p "Enter choice [1-3] (default 1): " _c
    case "${_c:-1}" in 2) VARIANT="root" ;; 3) VARIANT="susfs" ;; *) VARIANT="stock" ;; esac
fi

# 4. Root Solution (only for root/susfs)
if [ "$VARIANT" != "stock" ] && [ -z "$ROOT" ]; then
    echo "=========================================="
    echo "         Select Root Solution             "
    echo "=========================================="
    echo " 1) BakaSU (default)"
    echo " 2) KernelSU-Next"
    echo " 3) KernelSU (Official)"
    echo " 4) Sukisu"
    echo " 5) YukiSU"
    echo " 6) ReSukiSU"
    echo " 7) MamboSU"
    echo " 8) APatch (KernelPatch)"
    echo " 9) FolkPatch (KernelPatch)"
    read -p "Enter choice [1-8] (default 1): " _c
    case "${_c:-1}" in 2) ROOT="ksu-next" ;; 3) ROOT="ksu" ;; 4) ROOT="sukisu" ;; 5) ROOT="yukisu" ;; 6) ROOT="resukisu" ;; 7) ROOT="mambosu" ;; 8) ROOT="apatch" ;; 9) ROOT="folkpatch" ;; *) ROOT="bakasu" ;; esac
fi

# 5. KPM (only for sukisu/yukisu/resukisu/apatch/folkpatch)
KPM_SUPPORTED_ROOTS="sukisu yukisu resukisu apatch folkpatch"
if [ "$VARIANT" != "stock" ] && echo "$KPM_SUPPORTED_ROOTS" | grep -qw "$ROOT"; then
    if [ -z "$KPM" ]; then
        echo "=========================================="
        echo "        KPM (Kernel Patch Module)         "
        echo "=========================================="
        echo " 1) OFF (default - standard root)"
        echo " 2) ON  (enable KPM module support)"
        read -p "Enter choice [1-2] (default 1): " _c
        [ "${_c:-1}" == "2" ] && KPM="on" || KPM="off"
    fi
    if [ "$KPM" == "on" ] && [ -z "$KPM_SUPERKEY" ]; then
        if [ -t 0 ] && [ "$NON_INTERACTIVE" != "1" ]; then
            read -p "Enter KPM SuperKey (or leave empty to auto-generate): " KPM_SUPERKEY
        fi
        if [ -z "$KPM_SUPERKEY" ]; then
            KPM_SUPERKEY=$(tr -dc 'a-zA-Z0-9' < /dev/urandom | head -c 16)
            echo "[+] Auto-generated SuperKey: $KPM_SUPERKEY"
        fi
    fi
else
    [ "$KPM" == "on" ] && [ "$VARIANT" != "stock" ] && \
        echo "[!] KPM not supported by $ROOT — forcing off"
    KPM="off"
fi

# ReSukiSU + runtime kpimg patch is unstable on some devices.
# Keep KPM compile-time enabled, but default to no post-build injection.
if [ "$KPM" == "on" ] && [ -z "$KPM_PATCH" ]; then
    [ "$ROOT" == "resukisu" ] && KPM_PATCH="off" || KPM_PATCH="on"
fi

# 6. LTO Type
if [ -z "$LTO_TYPE" ]; then
    echo "=========================================="
    echo "           Select LTO Type                "
    echo "=========================================="
    echo " 1) THIN (default - faster build)"
    echo " 2) FULL (slower, slightly better perf)"
    echo " 3) NONE (no LTO)"
    read -p "Enter choice [1-3] (default 1): " _c
    case "${_c:-1}" in 2) LTO_TYPE="full" ;; 3) LTO_TYPE="none" ;; *) LTO_TYPE="thin" ;; esac
fi

# KPM builds are more stable with thin LTO.
if [ "$KPM" == "on" ] && [ "$LTO_TYPE" == "full" ]; then
    echo "[!] KPM with FULL LTO is unstable, forcing LTO=thin"
    LTO_TYPE="thin"
fi
# 7. Bypass Charging
if [ -z "$BYPASSCHARGING" ]; then
    echo "=========================================="
    echo "         Bypass Charging (MCA)            "
    echo "=========================================="
    echo " 1) OFF (default - standard charging)"
    echo " 2) ON  (Override limits / Bypass charging)"
    read -p "Enter choice [1-2] (default 1): " _c
    [ "${_c:-1}" == "2" ] && BYPASSCHARGING="on" || BYPASSCHARGING="off"
fi

# 8. Droidspaces
if [ -z "$DROIDSPACES" ]; then
    echo "=========================================="
    echo "            Droidspaces Support           "
    echo "=========================================="
    echo " 1) OFF (default)"
    echo " 2) ON  (Add configs and kABI patches)"
    read -p "Enter choice [1-2] (default 1): " _c
    [ "${_c:-1}" == "2" ] && DROIDSPACES="on" || DROIDSPACES="off"
fi

# 9. NetHunter
if [ -z "$NETHUNTER" ]; then
    echo "=========================================="
    echo "         Kali NetHunter Support            "
    echo "=========================================="
    echo " 1) OFF (default)"
    echo " 2) ON  (WiFi injection, HID, USB adapters)"
    read -p "Enter choice [1-2] (default 1): " _c
    [ "${_c:-1}" == "2" ] && NETHUNTER="on" || NETHUNTER="off"
fi

# 10. Debug Mode
if [ -z "$DEBUG_MODE" ]; then
    echo "=========================================="
    echo "               Debug Mode                 "
    echo "=========================================="
    echo " 1) OFF (default - full optimizations)"
    echo " 2) ON  (nokaslr, no icf/merge-constants)"
    read -p "Enter choice [1-2] (default 1): " _c
    [ "${_c:-1}" == "2" ] && DEBUG_MODE="on" || DEBUG_MODE="off"
fi

# Security-first defaults: optional exploit/performance patches stay disabled.
[ -z "$HTSR" ] && HTSR="off"
[ -z "$WIFI_EXPLOIT" ] && WIFI_EXPLOIT="off"
[ -z "$KGSL_EXPLOIT" ] && KGSL_EXPLOIT="off"
[ -z "$DATA_EXPLOIT" ] && DATA_EXPLOIT="off"
[ -z "$AUTOFDO" ] && AUTOFDO="off"
[ -z "$BASEBAND_GUARD" ] && BASEBAND_GUARD="off"

# Reject invalid boolean inputs instead of silently falling back.
for setting in HARDENED KPM BYPASSCHARGING DROIDSPACES NETHUNTER BASEBAND_GUARD HTSR WIFI_EXPLOIT KGSL_EXPLOIT DATA_EXPLOIT AUTOFDO DEBUG_MODE SPOOF_UNAME; do
    value="${!setting}"
    if [ -n "$value" ] && [ "$value" != "on" ] && [ "$value" != "off" ]; then
        echo "[-] Invalid value for ${setting}: ${value} (expected on/off)"
        exit 2
    fi
done

# ==========================================
# Resolve Root Solution
# ==========================================
case "$ROOT" in
    bakasu)   ROOT_REPO="https://github.com/Baka-SU/BakaSU.git"; REPO_NAME="BakaSU"; BRANCH="main"; ROOT_COMMIT="963810b7a14406599ced98b8d64107921b01a951" ;;
    ksu)      ROOT_REPO="https://github.com/tiann/KernelSU.git"; REPO_NAME="KernelSU"; BRANCH="main" ;;
    sukisu)   ROOT_REPO="https://github.com/sukisu-ultra/sukisu-ultra.git"; REPO_NAME="sukisu-ultra"; BRANCH="main" ;;
    yukisu)   ROOT_REPO="https://github.com/Anatdx/YukiSU.git"; REPO_NAME="YukiSU"; BRANCH="main" ;;
    resukisu) ROOT_REPO="https://github.com/ReSukiSU/ReSukiSU.git"; REPO_NAME="ReSukiSU"; BRANCH="main" ;;
    mambosu)  ROOT_REPO="https://github.com/RapliVx/KernelSU.git"; REPO_NAME="MamboSU"; BRANCH="master" ;;
    apatch)   REPO_NAME="APatch" ;;
    folkpatch) REPO_NAME="FolkPatch" ;;
    none)     ROOT_REPO=""; REPO_NAME="None"; BRANCH="" ;;
    ksu-next) ROOT_REPO="https://github.com/KernelSU-Next/KernelSU-Next.git"; REPO_NAME="KernelSU-Next"; BRANCH="dev" ;;
esac



# ==========================================
# Prepare Root Module
# ==========================================
remove_existing_kernelsu_link() {
    local link="$KERNEL_DIR/drivers/kernelsu"
    local entries

    # Symlink lama aman dihapus tanpa menyentuh targetnya.
    if [ -L "$link" ]; then
        rm -f -- "$link"
        return $?
    fi

    # Tidak ada yang perlu dihapus.
    if [ ! -e "$link" ]; then
        return 0
    fi

    # Hanya izinkan placeholder resmi yang benar-benar kosong.
    if [ -d "$link" ] &&
       [ -f "$link/Kconfig" ] &&
       [ -f "$link/Makefile" ] &&
       [ ! -L "$link/Kconfig" ] &&
       [ ! -L "$link/Makefile" ] &&
       [ ! -s "$link/Kconfig" ] &&
       [ ! -s "$link/Makefile" ]; then

        entries=$(find "$link" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort) || return 1

        if [ "$entries" = "$(printf 'Kconfig\nMakefile')" ]; then
            rm -f -- "$link/Kconfig" "$link/Makefile" &&
                rmdir -- "$link"
            return $?
        fi
    fi

    echo "[-] Refusing to remove an unrecognized drivers/kernelsu path."
    return 1
}

if [ "$VARIANT" == "stock" ]; then
    remove_existing_kernelsu_link || exit 1
    mkdir -p "$KERNEL_DIR/drivers/kernelsu"
    touch "$KERNEL_DIR/drivers/kernelsu/Kconfig"
    touch "$KERNEL_DIR/drivers/kernelsu/Makefile"
elif [ "$ROOT" == "apatch" ] || [ "$ROOT" == "folkpatch" ]; then
    remove_existing_kernelsu_link || exit 1
    echo "[+] Using $REPO_NAME (binary patcher) — creating dummy KernelSU module"
    mkdir -p "$KERNEL_DIR/drivers/kernelsu"
    touch "$KERNEL_DIR/drivers/kernelsu/Kconfig"
    touch "$KERNEL_DIR/drivers/kernelsu/Makefile"
    # Force KPM for APatch/FolkPatch
    KPM="on"
else
    mkdir -p "$MODULES_DIR"
    if [ "$ROOT" == "bakasu" ]; then
        BAKASU_DIR="$MODULES_DIR/$REPO_NAME"
        ROOT_MODULE_DIR="$BAKASU_DIR"

        # Automatically prepare the pinned BakaSU source with audited patches.
        # The same build.sh path is used locally and by GitHub Actions.
        if [ -z "$BAKASU_SOURCE_DIR" ]; then
            echo "[+] Preparing pinned BakaSU with Open Redirect REMOVE..."
            BAKASU_SOURCE_DIR="$("$KERNEL_DIR/scripts/prepare_bakasu.sh")" || {
                echo "[-] Failed to prepare BakaSU source."
                exit 1
            }
        fi

        if [ -n "$BAKASU_SOURCE_DIR" ]; then
            echo "[+] Validating explicit BakaSU source worktree..."

            BAKASU_DIR=$(readlink -f "$BAKASU_SOURCE_DIR") || {
                echo "[-] Cannot resolve BAKASU_SOURCE_DIR."
                exit 1
            }

            if [ ! -d "$BAKASU_DIR" ]; then
                echo "[-] BAKASU_SOURCE_DIR does not exist: $BAKASU_DIR"
                exit 1
            fi

            BAKASU_TOP=$(git -C "$BAKASU_DIR" rev-parse --show-toplevel 2>/dev/null) || {
                echo "[-] BAKASU_SOURCE_DIR is not a Git worktree."
                exit 1
            }

            if [ "$BAKASU_TOP" != "$BAKASU_DIR" ]; then
                echo "[-] BAKASU_SOURCE_DIR must point to the worktree root."
                exit 1
            fi

            BAKASU_REMOTE=$(git -C "$BAKASU_DIR" remote get-url origin) || {
                echo "[-] Cannot read BakaSU origin remote."
                exit 1
            }

            if [ "$BAKASU_REMOTE" != "$ROOT_REPO" ]; then
                echo "[-] BakaSU remote mismatch: $BAKASU_REMOTE"
                exit 1
            fi

            ACTUAL_ROOT_COMMIT=$(git -C "$BAKASU_DIR" rev-parse HEAD) || exit 1
            if [ "$ACTUAL_ROOT_COMMIT" != "$ROOT_COMMIT" ]; then
                echo "[-] BakaSU commit mismatch."
                echo "    Expected: $ROOT_COMMIT"
                echo "    Actual:   $ACTUAL_ROOT_COMMIT"
                exit 1
            fi

            if [ ! -f "$BAKASU_DIR/kernel/Kbuild" ] ||
               [ ! -f "$BAKASU_DIR/kernel/supercall/dispatch.c" ] ||
               [ ! -d "$BAKASU_DIR/userspace/ksud/src" ]; then
                echo "[-] BakaSU source tree is incomplete."
                exit 1
            fi

            if ! grep -qF 'kernelsu-objs += supercall/dispatch.o' \
                "$BAKASU_DIR/kernel/Kbuild"; then
                echo "[-] BakaSU dispatch is not included by Kbuild."
                exit 1
            fi

            if ! grep -qF 'case CMD_SUSFS_REMOVE_OPEN_REDIRECT:' \
                "$BAKASU_DIR/kernel/supercall/dispatch.c" ||
               ! grep -qF 'susfs_remove_open_redirect(arg);' \
                "$BAKASU_DIR/kernel/supercall/dispatch.c"; then
                echo "[-] BakaSU REMOVE dispatch patch is missing."
                exit 1
            fi

            ROOT_MODULE_DIR="$BAKASU_DIR"

            if [ -n "$(git -C "$BAKASU_DIR" status --porcelain)" ]; then
                echo "[+] Local BakaSU changes detected; preserving them."
            else
                echo "[!] Selected BakaSU worktree is clean."
            fi

            echo "[+] Explicit BakaSU source: $ROOT_MODULE_DIR"
            echo "[+] BakaSU pinned commit: $ACTUAL_ROOT_COMMIT"
        else
            if [ ! -d "$BAKASU_DIR/.git" ]; then
                if [ -e "$BAKASU_DIR" ]; then
                    echo "[-] BakaSU destination exists but is not a Git repository."
                    exit 1
                fi
                echo "[+] Cloning BakaSU..."
                git clone -b "$BRANCH" "$ROOT_REPO" "$BAKASU_DIR" || exit 1
            fi

            BAKASU_REMOTE=$(git -C "$BAKASU_DIR" remote get-url origin) || exit 1
            if [ "$BAKASU_REMOTE" != "$ROOT_REPO" ]; then
                echo "[-] BakaSU remote mismatch: $BAKASU_REMOTE"
                exit 1
            fi

            if [ -n "$(git -C "$BAKASU_DIR" status --porcelain)" ]; then
                echo "[-] BakaSU working tree is not clean. Refusing to overwrite changes."
                exit 1
            fi

            if ! git -C "$BAKASU_DIR" cat-file -e "${ROOT_COMMIT}^{commit}" 2>/dev/null; then
                git -C "$BAKASU_DIR" fetch origin "$ROOT_COMMIT" || exit 1
            fi

            git -C "$BAKASU_DIR" checkout --detach "$ROOT_COMMIT" || exit 1

            ACTUAL_ROOT_COMMIT=$(git -C "$BAKASU_DIR" rev-parse HEAD)
            if [ "$ACTUAL_ROOT_COMMIT" != "$ROOT_COMMIT" ]; then
                echo "[-] BakaSU commit mismatch."
                exit 1
            fi

            ROOT_MODULE_DIR="$BAKASU_DIR"
            echo "[+] BakaSU pinned: $ACTUAL_ROOT_COMMIT"
        fi
    else
        ROOT_MODULE_DIR="$MODULES_DIR/$REPO_NAME"

        if [ ! -d "$ROOT_MODULE_DIR" ]; then
            echo "[+] Cloning $REPO_NAME..."
            git clone -b "$BRANCH" "$ROOT_REPO" "$ROOT_MODULE_DIR" || exit 1
        else
            echo "[+] Updating $REPO_NAME..."
            (cd "$ROOT_MODULE_DIR" && git fetch origin && git reset --hard "origin/$BRANCH" || true)
        fi
    fi

    # Apply SUSFS
    if [ "$VARIANT" == "susfs" ]; then
        # Use an isolated checkout so the user's existing SUSFS clone and
        # its local FUSE/KSTAT changes are never reset or overwritten.
        SUSFS_COMMIT="3d9d5d0e84b7c488ad38f3c2975d3eb94a79fe6f"
        SUSFS_REPO="https://gitlab.com/simonpunk/susfs4ksu.git"
        SUSFS_DIR="$MODULES_DIR/susfs4ksu-build-pinned-3d9d5d0e"

        if [ ! -d "$SUSFS_DIR/.git" ]; then
            if [ -e "$SUSFS_DIR" ]; then
                echo "[-] Pinned SUSFS destination exists but is not a Git repository."
                exit 1
            fi
            git clone -b gki-android15-6.6-dev "$SUSFS_REPO" "$SUSFS_DIR" || exit 1
        fi

        SUSFS_REMOTE=$(git -C "$SUSFS_DIR" remote get-url origin) || exit 1
        if [ "$SUSFS_REMOTE" != "$SUSFS_REPO" ]; then
            echo "[-] SUSFS remote mismatch: $SUSFS_REMOTE"
            exit 1
        fi

        if [ -n "$(git -C "$SUSFS_DIR" status --porcelain)" ]; then
            echo "[-] Pinned SUSFS working tree is not clean. Refusing to overwrite changes."
            exit 1
        fi

        if ! git -C "$SUSFS_DIR" cat-file -e "${SUSFS_COMMIT}^{commit}" 2>/dev/null; then
            git -C "$SUSFS_DIR" fetch origin "$SUSFS_COMMIT" || exit 1
        fi

        git -C "$SUSFS_DIR" checkout --detach "$SUSFS_COMMIT" || exit 1

        ACTUAL_SUSFS_COMMIT=$(git -C "$SUSFS_DIR" rev-parse HEAD)
        if [ "$ACTUAL_SUSFS_COMMIT" != "$SUSFS_COMMIT" ]; then
            echo "[-] SUSFS commit mismatch."
            exit 1
        fi
        echo "[+] SUSFS pinned: $ACTUAL_SUSFS_COMMIT"

        echo "[+] Injecting SUSFS kernel sources..."
        cp "$SUSFS_DIR/kernel_patches/fs/susfs.c" "$KERNEL_DIR/fs/susfs.c"

        # Preserve the audited FUSE-aware SUS_KSTAT statfs handling.
        python3 "$KERNEL_DIR/scripts/patch_susfs_fuse_kstat.py" \
            "$KERNEL_DIR/fs/susfs.c" || exit 1

        # Fix SUSFS v2.4.0 AVC static-key symbol typo.
        sed -i 's/susfs_is_avc_log_spoofing_enable)/susfs_is_avc_log_spoofing_enabled)/g' "$KERNEL_DIR/fs/susfs.c"
        # Apply SRCU lockdep conditions to SUSFS Open Redirect iterators.
        python3 "$KERNEL_DIR/scripts/patch_susfs_srcu.py" "$KERNEL_DIR/fs/susfs.c" || exit 1
        cp "$SUSFS_DIR/kernel_patches/include/linux/susfs.h" "$KERNEL_DIR/include/linux/susfs.h"
        [ -f "$SUSFS_DIR/kernel_patches/include/linux/susfs_def.h" ] && \
            cp "$SUSFS_DIR/kernel_patches/include/linux/susfs_def.h" "$KERNEL_DIR/include/linux/susfs_def.h"

        # ReSukiSU and BakaSU provide native SUSFS compatibility and initialization.
        FS_MAKEFILE="$KERNEL_DIR/fs/Makefile"
        if [ "$ROOT" == "resukisu" ] || [ "$ROOT" == "bakasu" ]; then
            if grep -qF 'obj-$(CONFIG_KSU_SUSFS) += susfs.o susfs_ksu_compat.o' "$FS_MAKEFILE"; then
                sed -i \
                    's|obj-$(CONFIG_KSU_SUSFS) += susfs.o susfs_ksu_compat.o|obj-$(CONFIG_KSU_SUSFS) += susfs.o|' \
                    "$FS_MAKEFILE"
            fi
            echo "[+] $REPO_NAME native SUSFS: compatibility object disabled."
        else
            if grep -qF 'obj-$(CONFIG_KSU_SUSFS) += susfs.o' "$FS_MAKEFILE" &&
               ! grep -qF 'obj-$(CONFIG_KSU_SUSFS) += susfs.o susfs_ksu_compat.o' "$FS_MAKEFILE"; then
                sed -i \
                    's|obj-$(CONFIG_KSU_SUSFS) += susfs.o|obj-$(CONFIG_KSU_SUSFS) += susfs.o susfs_ksu_compat.o|' \
                    "$FS_MAKEFILE"
            fi
        fi

        # Fix susfs_def.h: the 6b1badb version uses 'current', 'current_uid()',
        # 'test_ti_thread_flag()', etc. but doesn't include the required headers.
        SUSFS_DEF_H="$KERNEL_DIR/include/linux/susfs_def.h"
        if [ -f "$SUSFS_DEF_H" ] && ! grep -q "linux/sched.h" "$SUSFS_DEF_H" 2>/dev/null; then
            sed -i '/#include <linux\/bits.h>/a\
#include <linux\/sched.h>\
#include <linux\/thread_info.h>\
#include <linux\/cred.h>\
#include <asm\/current.h>' "$SUSFS_DEF_H"
        fi

        # Apply ReSukiSU-compatible SUSFS KSTAT integration.
        python3 "$KERNEL_DIR/scripts/patch_susfs_kstat.py" "$KERNEL_DIR" || exit 1
        python3 "$KERNEL_DIR/scripts/patch_susfs_open_redirect_statfs.py" "$KERNEL_DIR/fs/susfs.c" || exit 1
        # Apply SUSFS v2.4.0 proc namespace and fdinfo compatibility.
        python3 "$KERNEL_DIR/scripts/patch_susfs_proc_compat.py" \
            "$SUSFS_DIR/kernel_patches/50_add_susfs_in_gki-android15-6.6.patch" || exit 1
        # Install audited Open Redirect REMOVE implementation.
        python3 "$KERNEL_DIR/scripts/patch_susfs_open_redirect_remove.py" || exit 1

        if grep -q "config KSU_SUSFS" "$ROOT_MODULE_DIR/kernel/Kconfig" 2>/dev/null; then
            echo "[+] $REPO_NAME already has native SUSFS integration. Skipping patch..."
        else
            echo "[+] Patching $REPO_NAME for SUSFS..."
            (cd "$ROOT_MODULE_DIR" && \
             patch -p1 --forward -f --reject-file=- < "$SUSFS_DIR/kernel_patches/KernelSU/10_enable_susfs_for_ksu.patch" || true)
        fi

        # Always run fixup — repairs partial patch failures and adds missing hooks
        # (Moved to after root module preparation)
    fi

    # Some forks (e.g. SukiSU-Ultra) keep UAPI headers outside kernel/.
    # Expose them under kernel/uapi so includes like "uapi/supercall.h" resolve.
    if [ ! -d "$ROOT_MODULE_DIR/kernel/uapi" ] && [ -d "$ROOT_MODULE_DIR/uapi" ]; then
        ln -sfn ../uapi "$ROOT_MODULE_DIR/kernel/uapi"
    fi

    # SukiSU / YukiSU KPM header compatibility fixes
    if { [ "$ROOT" == "sukisu" ] || [ "$ROOT" == "yukisu" ]; } && [ "$KPM" == "on" ]; then
        KPM_HEADER="$ROOT_MODULE_DIR/kernel/kpm/kpm.h"
        KPM_COMPACT="$ROOT_MODULE_DIR/kernel/kpm/compact.c"
        SUPERCALL_UAPI="$ROOT_MODULE_DIR/uapi/supercall.h"
        ALLOWLIST_H="$ROOT_MODULE_DIR/kernel/policy/allowlist.h"
        KSU_KBUILD="$ROOT_MODULE_DIR/kernel/Kbuild"

        if [ -f "$KPM_HEADER" ] && grep -q '#include "uapi/supercall.h"' "$KPM_HEADER" 2>/dev/null; then
            sed -i 's|#include "uapi/supercall.h"|#include "../../uapi/supercall.h"|' "$KPM_HEADER"
            echo "[+] Patched SukiSU KPM header include path"
        fi
        if [ -f "$SUPERCALL_UAPI" ] && grep -q '#include "uapi/app_profile.h"' "$SUPERCALL_UAPI" 2>/dev/null; then
            sed -i 's|#include "uapi/app_profile.h"|#include "app_profile.h"|' "$SUPERCALL_UAPI"
            echo "[+] Patched SukiSU supercall UAPI include path"
        fi
        if [ -f "$KPM_COMPACT" ] && grep -q '#include "policy/allowlist.h"' "$KPM_COMPACT" 2>/dev/null; then
            sed -i 's|#include "policy/allowlist.h"|#include "../policy/allowlist.h"|' "$KPM_COMPACT"
        fi
        if [ -f "$KPM_COMPACT" ] && grep -q '#include "manager/manager_identity.h"' "$KPM_COMPACT" 2>/dev/null; then
            sed -i 's|#include "manager/manager_identity.h"|#include "../manager/manager_identity.h"|' "$KPM_COMPACT"
        fi
        if [ -f "$ALLOWLIST_H" ] && grep -q '#include "uapi/app_profile.h"' "$ALLOWLIST_H" 2>/dev/null; then
            sed -i 's|#include "uapi/app_profile.h"|#include "../uapi/app_profile.h"|' "$ALLOWLIST_H"
        fi
        if [ -f "$KSU_KBUILD" ] && ! grep -q '\-I$(KSU_KERNEL_DIR)/\.\.' "$KSU_KBUILD" 2>/dev/null; then
            sed -i 's|ccflags-y += -I$(KSU_KERNEL_DIR) -I$(KSU_KERNEL_DIR)/include|ccflags-y += -I$(KSU_KERNEL_DIR) -I$(KSU_KERNEL_DIR)/include -I$(KSU_KERNEL_DIR)/..|' "$KSU_KBUILD"
        fi
        [ -f "$KPM_COMPACT" ] && echo "[+] Patched SukiSU KPM compact include paths"
    fi

    # Verify KernelSU-Next source before symlinking
if [ "$REPO_NAME" = "KernelSU-Next" ]; then
    if [ ! -d "$ROOT_MODULE_DIR/kernel" ]; then
        echo "[-] KernelSU-Next kernel source not found!"
        exit 1
    fi
fi

remove_existing_kernelsu_link || exit 1
echo "[+] Symlinking $REPO_NAME to drivers/kernelsu..."
ln -sfn "$ROOT_MODULE_DIR/kernel" "$KERNEL_DIR/drivers/kernelsu"

# Apply the BakaSU sys_read hook only for BakaSU + SUSFS.
if [ "$VARIANT" == "susfs" ] && [ "$ROOT" == "bakasu" ]; then
    python3 "$KERNEL_DIR/scripts/patch_bakasu_sys_read.py" \
        "$KERNEL_DIR/fs/read_write.c" "$ROOT" || exit 1
fi
# ReSukiSU SELinux output-tree include fix
if [ "$ROOT" == "resukisu" ]; then
    KSU_KBUILD="$KERNEL_DIR/drivers/kernelsu/Kbuild"

    if [ ! -f "$KSU_KBUILD" ]; then
        echo "[-] ReSukiSU Kbuild tidak ditemukan: $KSU_KBUILD"
        exit 1
    fi

    python3 - "$KSU_KBUILD" <<'PY_KBUILD' || exit 1
from pathlib import Path
import sys

p = Path(sys.argv[1])
text = p.read_text()

anchor = "ccflags-y += -I$(srctree)/security/selinux -I$(srctree)/security/selinux/include"
addition = "ccflags-y += -I$(objtree)/security/selinux"

if addition not in text:
    if text.count(anchor) != 1:
        sys.exit("[-] Baris include SELinux ReSukiSU tidak cocok.")
    lines = text.splitlines()
    index = next(i for i, line in enumerate(lines) if line == anchor)
    lines.insert(index + 1, addition)
    p.write_text("\n".join(lines) + ("\n" if text.endswith("\n") else ""))

print("[+] ReSukiSU Kbuild SELinux include path siap.")
PY_KBUILD
fi
fi

# Run SUSFS fixup if needed (after root module is symlinked/created)
if [ "$VARIANT" == "susfs" ] && \
   [ "$ROOT" != "resukisu" ] && [ "$ROOT" != "bakasu" ]; then
    echo "[+] Running SUSFS compatibility fixup ($ROOT)..."
    bash "$KERNEL_DIR/ksu_susfs_fixup.sh" "$KERNEL_DIR/drivers/kernelsu" "$ROOT"
fi

# ==========================================
# Print Config Summary
# ==========================================
echo ""
echo "=========================================="
echo "          Build Configuration             "
echo "=========================================="
echo " Timer:     ${HZ} HZ"
echo " Hardened:  ${HARDENED^^}"
echo " Bypass:    ${BYPASSCHARGING^^}"
echo " HTSR 240Hz: ${HTSR^^}"
echo " WiFi Exploit: ${WIFI_EXPLOIT^^}"
echo " KGSL Exploit: ${KGSL_EXPLOIT^^}"
echo " Data Exploit: ${DATA_EXPLOIT^^}"
echo " Debug Mode:   ${DEBUG_MODE^^}"
echo " NetHunter: ${NETHUNTER^^}"
echo " Baseband-guard: ${BASEBAND_GUARD^^}"
[ "$VARIANT" != "stock" ] && echo " Variant:   ${VARIANT} ($REPO_NAME)" || echo " Variant:   stock"
echo " LTO:       ${LTO_TYPE^^}"
if [ "$VARIANT" != "stock" ]; then
    _ROOT_COMMIT=$(git -C "$ROOT_MODULE_DIR" rev-parse --short HEAD 2>/dev/null || echo "n/a")
    echo " Root:      $REPO_NAME @ $_ROOT_COMMIT"
fi
if [ "$VARIANT" == "susfs" ]; then
    _SUSFS_COMMIT=$(git -C "$SUSFS_DIR" rev-parse --short HEAD 2>/dev/null || echo "n/a")
    echo " SUSFS:     susfs4ksu @ $_SUSFS_COMMIT"
fi
if [ "$KPM" == "on" ]; then
    echo " KPM:       ENABLED"
    echo " KPM Patch: ${KPM_PATCH^^}"
    echo " SuperKey:  ${KPM_SUPERKEY:0:4}****"
fi
echo "=========================================="
echo ""

# ==========================================
# KPM Tools Setup (kptools + kpimg)
# ==========================================
if [ "$KPM" == "on" ] && [ "$KPM_PATCH" != "off" ]; then
    KPM_TOOLS_DIR="$MODULES_DIR/kpm_tools"
    mkdir -p "$KPM_TOOLS_DIR"

    if [ "$ROOT" == "apatch" ] || [ "$ROOT" == "folkpatch" ]; then
        if [ "$ROOT" == "folkpatch" ]; then
            KPM_RELEASE_BASE="https://github.com/LyraVoid/KernelPatch/releases/download/0.13.1"
            KPM_SOURCE_NAME="LyraVoid/KernelPatch (FolkPatch fork) v0.13.1"
            KPIMG_NAME="kpimg-android"
        else
            KPM_RELEASE_BASE="https://github.com/bmax121/KernelPatch/releases/latest/download"
            KPM_SOURCE_NAME="official KernelPatch"
            KPIMG_NAME="kpimg-android"
        fi
    else
        KPM_RELEASE_BASE="https://github.com/SukiSU-Ultra/SukiSU_KernelPatch_patch/releases/latest/download"
        KPIMG_NAME="kpimg"
        KPM_SOURCE_NAME="SukiSU-Ultra/SukiSU_KernelPatch_patch"
    fi

    KPTOOLS_BIN="$KPM_TOOLS_DIR/kptools-linux"
    KPIMG_BIN="$KPM_TOOLS_DIR/$KPIMG_NAME"

    if [ ! -f "$KPTOOLS_BIN" ] || [ ! -f "$KPIMG_BIN" ]; then
        echo "[+] Downloading KPM tools from $KPM_SOURCE_NAME..."
        
        # Download kptools (use stable 0.13.1 for LyraVoid as latest/C18 lacks linux binary)
        if [ "$ROOT" == "folkpatch" ]; then
            KPTOOLS_URL="https://github.com/LyraVoid/KernelPatch/releases/download/0.13.1/kptools-linux"
        else
            KPTOOLS_URL="$KPM_RELEASE_BASE/kptools-linux"
        fi

        curl -LSs -o "$KPTOOLS_BIN" "$KPTOOLS_URL" || \
            { echo "[-] Failed to download kptools-linux!"; exit 1; }
        
        # Download kpimg
        curl -LSs -o "$KPIMG_BIN" "$KPM_RELEASE_BASE/$KPIMG_NAME" || \
            { echo "[-] Failed to download $KPIMG_NAME!"; exit 1; }
        
        chmod +x "$KPTOOLS_BIN"
    else
        echo "[+] KPM tools already cached"
    fi

    chmod +x "$KPTOOLS_BIN"
    echo "[+] KPM tools ready: $(file -b "$KPTOOLS_BIN" | cut -d, -f1-2)"
fi

# ==========================================
# Optional Baseband-guard Setup
# Disabled until compatibility with this Kera LE source is audited.
# ==========================================
if [ "$BASEBAND_GUARD" == "on" ]; then
    BBG_DIR="$KERNEL_DIR/Baseband-guard"
    if [ ! -d "$BBG_DIR" ]; then
        echo "[+] Cloning Baseband-guard..."
        git clone https://github.com/vc-teahouse/Baseband-guard.git "$BBG_DIR"
    fi
    echo "[+] Running Baseband-guard setup (experimental)..."
    (cd "$KERNEL_DIR" && sh "$BBG_DIR/setup.sh")
else
    echo "[+] Baseband-guard skipped (default: off)."
fi

# ==========================================
# Toolchain Setup
# ==========================================
check_clang() {
    if [ -n "$CLANG_PATH" ] && [ -f "$CLANG_PATH/bin/clang" ]; then
        export PATH="$CLANG_PATH/bin:$PATH"
        CLANG_BIN="$CLANG_PATH/bin/clang"
    elif [ -d "$CLANG_DIR" ] && [ -f "$CLANG_DIR/bin/clang" ]; then
        export PATH="$CLANG_DIR/bin:$PATH"
        CLANG_BIN="$CLANG_DIR/bin/clang"
    elif command -v clang > /dev/null 2>&1; then
        CLANG_BIN=$(command -v clang)
    else
        return 1
    fi
    COMPILER_VER=$("$CLANG_BIN" --version | head -n 1 | perl -pe 's/\(http.*?\)//gs' | sed -e 's/  */ /g' -e 's/[[:space:]]*$//')
    export KBUILD_COMPILER_STRING="$COMPILER_VER"
    echo "Found Clang: $KBUILD_COMPILER_STRING"
    return 0
}

export ARCH=arm64 SUBARCH=arm64

# Conservative compiler tuning. Keep security-sensitive code-generation
# defaults from the kernel build system; do not disable stack protectors,
# PAC/BTI, SLS, or null-pointer checks.
EXTREME_CLANG_FLAGS=(
    -O2
    -mcpu=cortex-x4
    -mtune=cortex-x4
)
KERNEL_KCFLAGS="${EXTREME_CLANG_FLAGS[*]}"

if [ "$BYPASSCHARGING" == "on" ]; then
    KERNEL_KCFLAGS="$KERNEL_KCFLAGS -DCONFIG_MCA_BYPASS=1"
fi
if [ "$HTSR" == "on" ]; then
    KERNEL_KCFLAGS="$KERNEL_KCFLAGS -DCONFIG_HTSR_240=1"
fi
if [ "$WIFI_EXPLOIT" == "on" ]; then
    KERNEL_KCFLAGS="$KERNEL_KCFLAGS -DCONFIG_WIFI_EXPLOIT=1"
fi
if [ "$KGSL_EXPLOIT" == "on" ]; then
    KERNEL_KCFLAGS="$KERNEL_KCFLAGS -DCONFIG_KGSL_EXPLOIT=1"
fi
if [ "$DATA_EXPLOIT" == "on" ]; then
    KERNEL_KCFLAGS="$KERNEL_KCFLAGS -DCONFIG_DATA_EXPLOIT=1"
fi

# Keep the kernel toolchain's normal optimization and linker semantics.
# Avoid global constant merging and identical-code folding in this device build.
KERNEL_LDFLAGS=""

if ! check_clang; then
    echo "[-] No Clang toolchain found!"
    exit 1
fi

# ==========================================
# Kernel Config
# ==========================================
mkdir -p "$OUT_DIR"
echo "[+] Using defconfig: $DEFCONFIG"
make O="$OUT_DIR" CC=clang LLVM=1 LLVM_IAS=1 KCFLAGS="$KERNEL_KCFLAGS" LDFLAGS="$KERNEL_LDFLAGS" "$DEFCONFIG" || exit 1

# Apply the POCO F7 KERA LE performance device configuration.
KERA_LE_FRAGMENT="$KERNEL_DIR/arch/arm64/configs/vendor/kera_le.config"
if [ ! -f "$KERA_LE_FRAGMENT" ]; then
    echo "[-] KERA LE config fragment not found: $KERA_LE_FRAGMENT"
    exit 1
fi

echo "[+] Merging KERA LE device configuration..."
KCONFIG_CONFIG="$OUT_DIR/.config" \
    "$KERNEL_DIR/scripts/kconfig/merge_config.sh" -m -r -y \
    "$OUT_DIR/.config" "$KERA_LE_FRAGMENT" || exit 1

# Apply custom kernel naming after the device fragment.
if [ "$SPOOF_UNAME" == "on" ]; then
    scripts/config --file "$OUT_DIR/.config" --set-str CONFIG_LOCALVERSION ""
else
    KERNEL_NAME="${KERNEL_NAME:--Onyx-Elite-NetHunter}"
    scripts/config --file "$OUT_DIR/.config" --set-str CONFIG_LOCALVERSION "$KERNEL_NAME"
fi

# Root config
case "$VARIANT" in
    stock) scripts/config --file "$OUT_DIR/.config" -d CONFIG_KSU -d CONFIG_KSU_SUSFS -d CONFIG_KPM ;;
    root)  scripts/config --file "$OUT_DIR/.config" -e CONFIG_KSU -d CONFIG_KSU_SUSFS ;;
        susfs)
        scripts/config --file "$OUT_DIR/.config" \
            -e CONFIG_KSU \
            -e CONFIG_KSU_SUSFS \
            -e CONFIG_KSU_SUSFS_SUS_MAP \
            -d CONFIG_KSU_TRACEPOINT_HOOK \
            -d CONFIG_KSU_MANUAL_HOOK
        ;;
esac

# Root/KPM config
if [ "$ROOT" == "apatch" ] || [ "$ROOT" == "folkpatch" ]; then
    scripts/config --file "$OUT_DIR/.config" -d CONFIG_KSU
    scripts/config --file "$OUT_DIR/.config" -e CONFIG_KPM -e CONFIG_KALLSYMS -e CONFIG_KALLSYMS_ALL
elif [ "$KPM" == "on" ]; then
    scripts/config --file "$OUT_DIR/.config" -e CONFIG_KPM -e CONFIG_KALLSYMS -e CONFIG_KALLSYMS_ALL
else
    scripts/config --file "$OUT_DIR/.config" -d CONFIG_KPM
fi

# Performance profile: enforce 500 Hz only.
scripts/config --file "$OUT_DIR/.config" \
    -d CONFIG_HZ_300 \
    -d CONFIG_HZ_250 \
    -d CONFIG_HZ_100 \
    -d CONFIG_HZ_1000 \
    -e CONFIG_HZ_500 \
    --set-val CONFIG_HZ 500 \
    -d CONFIG_RCU_LAZY || exit 1

# Hardened config
if [ "$HARDENED" == "on" ]; then
    scripts/config --file "$OUT_DIR/.config" -e CONFIG_CPU_MITIGATIONS -e CONFIG_MITIGATE_SPECTRE_BRANCH_HISTORY
else
    scripts/config --file "$OUT_DIR/.config" -d CONFIG_CPU_MITIGATIONS -d CONFIG_MITIGATE_SPECTRE_BRANCH_HISTORY
fi

# LTO config
case "$LTO_TYPE" in
    full) scripts/config --file "$OUT_DIR/.config" -d CONFIG_LTO_NONE -d CONFIG_LTO_CLANG_THIN -e CONFIG_LTO_CLANG -e CONFIG_LTO_CLANG_FULL ;;
    none) scripts/config --file "$OUT_DIR/.config" -d CONFIG_LTO_CLANG -d CONFIG_LTO_CLANG_FULL -d CONFIG_LTO_CLANG_THIN -e CONFIG_LTO_NONE ;;
    *)    scripts/config --file "$OUT_DIR/.config" -d CONFIG_LTO_NONE -d CONFIG_LTO_CLANG_FULL -e CONFIG_LTO_CLANG -e CONFIG_LTO_CLANG_THIN ;;
esac

# Request BBR as the default TCP congestion control and enable FQ qdiscs.
# Verify BBR_VERSION and the final .config in CI before installing the kernel.
scripts/config --file "$OUT_DIR/.config" \
    -e CONFIG_TCP_CONG_ADVANCED \
    -e CONFIG_TCP_CONG_BBR \
    -e CONFIG_DEFAULT_BBR \
    -e CONFIG_NET_SCH_FQ \
    -e CONFIG_NET_SCH_FQ_CODEL \
    --set-str CONFIG_DEFAULT_TCP_CONG "bbr"

# AutoFDO
AFDO_PROFILE=""
if [ "$AUTOFDO" == "on" ]; then
    scripts/config --file "$OUT_DIR/.config" -e CONFIG_AUTOFDO_CLANG
    AFDO_PROFILE="$KERNEL_DIR/android/gki/aarch64/afdo/kernel.afdo"
    [ ! -f "$AFDO_PROFILE" ] && { echo "[-] AutoFDO profile not found!"; exit 1; }
fi

# Preserve upstream debug, sanitizer, KASAN, Bluetooth debugfs, and allocator
# initialization settings for this first device-specific build. Do not append
# boot arguments that disable those protections or randomization.

# Setup Droidspaces Support
if [ "$DROIDSPACES" == "on" ]; then
    ./setup_droidspaces.sh "$OUT_DIR"
fi

# Setup NetHunter Support
if [ "$NETHUNTER" == "on" ]; then
    # NetHunter config-only setup; wireless source files are not modified.

    ./nethunter_patch.sh "$OUT_DIR"
fi

# Embed RTL8188EUS firmware for the NetHunter RTL8XXXU driver.
if [ "$NETHUNTER" == "on" ]; then
    RTL8188EU_FW="$KERNEL_DIR/firmware/rtlwifi/rtl8188eufw.bin"
    RTL8188EU_LICENSE="$KERNEL_DIR/firmware/LICENCE.rtlwifi_firmware.txt"
    RTL8188EU_FW_SHA256="2ff74315287529dec2e50eb57d6e0c97d2116f28ae166773ccdf93b6360000c4"

    if [ ! -f "$RTL8188EU_FW" ] || [ ! -f "$RTL8188EU_LICENSE" ]; then
        echo "[-] RTL8188EUS firmware or license file is missing."
        exit 1
    fi

    if ! printf '%s  %s\n' "$RTL8188EU_FW_SHA256" "$RTL8188EU_FW" | sha256sum -c - >/dev/null; then
        echo "[-] RTL8188EUS firmware SHA256 verification failed."
        exit 1
    fi

    scripts/config --file "$OUT_DIR/.config" -e CONFIG_FW_LOADER --set-str CONFIG_EXTRA_FIRMWARE "rtlwifi/rtl8188eufw.bin" --set-str CONFIG_EXTRA_FIRMWARE_DIR "firmware" || exit 1

    echo "[+] RTL8188EUS firmware validated and enabled."
fi

# Apply SUSFS uname spoof only when explicitly requested.
if [ "$VARIANT" == "susfs" ]; then
    if [ "$SPOOF_UNAME" == "on" ]; then
        scripts/config --file "$OUT_DIR/.config" -e CONFIG_KSU_SUSFS_SPOOF_UNAME
    elif [ "$SPOOF_UNAME" == "off" ]; then
        scripts/config --file "$OUT_DIR/.config" -d CONFIG_KSU_SUSFS_SPOOF_UNAME
    fi
fi

# Ensure NTSync is built into the kernel.
scripts/config --file "$OUT_DIR/.config" -e CONFIG_NTSYNC || {
    echo "[-] Failed to enable CONFIG_NTSYNC."
    exit 1
}

# Single olddefconfig to finalize all changes
make O="$OUT_DIR" CC=clang LLVM=1 LLVM_IAS=1 olddefconfig || exit 1

# Fail closed if NTSync is not retained as built-in.
if ! grep -qx 'CONFIG_NTSYNC=y' "$OUT_DIR/.config"; then
    echo "[-] CONFIG_NTSYNC=y was not retained after olddefconfig."
    exit 1
fi

# Fail closed if built-in RTL8188EUS firmware configuration was not retained.
if [ "$NETHUNTER" == "on" ]; then
    echo "[+] Validating built-in RTL8188EUS firmware..."

    RTL8188EU_FW="$KERNEL_DIR/firmware/rtlwifi/rtl8188eufw.bin"
    RTL8188EU_LICENSE="$KERNEL_DIR/firmware/LICENCE.rtlwifi_firmware.txt"
    RTL8188EU_FW_SHA256="2ff74315287529dec2e50eb57d6e0c97d2116f28ae166773ccdf93b6360000c4"

    if ! grep -Fxq 'CONFIG_FW_LOADER=y' "$OUT_DIR/.config"; then
        echo "[-] CONFIG_FW_LOADER=y was not retained after olddefconfig."
        exit 1
    fi

    if ! grep -Fxq 'CONFIG_EXTRA_FIRMWARE="rtlwifi/rtl8188eufw.bin"' "$OUT_DIR/.config"; then
        echo "[-] RTL8188EUS CONFIG_EXTRA_FIRMWARE setting is missing."
        exit 1
    fi

    if ! grep -Fxq 'CONFIG_EXTRA_FIRMWARE_DIR="firmware"' "$OUT_DIR/.config"; then
        echo "[-] CONFIG_EXTRA_FIRMWARE_DIR is incorrect."
        exit 1
    fi

    if [ ! -f "$RTL8188EU_FW" ] || [ ! -f "$RTL8188EU_LICENSE" ]; then
        echo "[-] RTL8188EUS firmware or license file is missing."
        exit 1
    fi

    if ! printf '%s  %s\n' "$RTL8188EU_FW_SHA256" "$RTL8188EU_FW" | sha256sum -c - >/dev/null; then
        echo "[-] RTL8188EUS firmware SHA256 verification failed."
        exit 1
    fi

    echo "[+] Built-in RTL8188EUS firmware configuration validated."
fi

# Fail closed if the requested DroidSpaces configuration was not retained.
if [ "$DROIDSPACES" == "on" ]; then
    echo "[+] Validating DroidSpaces configuration..."

    DROIDSPACES_REQUIRED=(
        CONFIG_SYSVIPC
        CONFIG_ANDROID_KABI_RESERVE
        CONFIG_POSIX_MQUEUE
        CONFIG_IPC_NS
        CONFIG_PID_NS
        CONFIG_DEVTMPFS
        CONFIG_NETFILTER_XT_MATCH_ADDRTYPE
        CONFIG_IP_NF_TARGET_REJECT
        CONFIG_IP6_NF_TARGET_REJECT
        CONFIG_NETFILTER_XT_TARGET_LOG
        CONFIG_NETFILTER_XT_MATCH_RECENT
        CONFIG_IP_SET
        CONFIG_IP_SET_HASH_IP
        CONFIG_IP_SET_HASH_NET
        CONFIG_NETFILTER_XT_SET
        CONFIG_TMPFS_POSIX_ACL
        CONFIG_TMPFS_XATTR
    )

    for required in "${DROIDSPACES_REQUIRED[@]}"; do
        if ! grep -qx "${required}=y" "$OUT_DIR/.config"; then
            echo "[-] DroidSpaces requirement ${required}=y is missing after olddefconfig."
            exit 1
        fi
    done

    if ! grep -Fq 'ANDROID_KABI_USE(3, struct sysv_sem sysvsem);' \
        "$KERNEL_DIR/include/linux/sched.h"; then
        echo "[-] DroidSpaces SYSVIPC KABI patch is missing."
        exit 1
    fi

    if ! grep -Fq '_ANDROID_KABI_REPLACE(ANDROID_KABI_RESERVE(4); ANDROID_KABI_RESERVE(5), struct sysv_shm sysvshm);' \
        "$KERNEL_DIR/include/linux/sched.h"; then
        echo "[-] DroidSpaces SYSVIPC KABI shared-memory patch is missing."
        exit 1
    fi

    echo "[+] DroidSpaces configuration and KABI patch validated."
fi

# Fail closed if the requested NetHunter configuration was not retained.
if [ "$NETHUNTER" == "on" ]; then
    echo "[+] Validating NetHunter configuration..."

    NETHUNTER_REQUIRED_Y=(
        CONFIG_WIRELESS
        CONFIG_WIRELESS_EXT
        CONFIG_WEXT_CORE
        CONFIG_WEXT_PROC
        CONFIG_WEXT_PRIV
        CONFIG_CFG80211_WEXT
        CONFIG_RTL8XXXU_UNTESTED
        CONFIG_RT2800USB_RT3573
        CONFIG_RT2800USB_RT53XX
        CONFIG_RT2800USB_RT55XX
        CONFIG_RT2800USB_UNKNOWN
        CONFIG_ATH9K_HTC_DEBUGFS
        CONFIG_NEW_LEDS
        CONFIG_LEDS_CLASS
        CONFIG_WLAN_VENDOR_ATH
        CONFIG_WLAN_VENDOR_RALINK
        CONFIG_WLAN_VENDOR_REALTEK
        CONFIG_USB_GADGET
        CONFIG_USB_CONFIGFS
        CONFIG_USB_F_FS
        CONFIG_USB_F_HID
        CONFIG_USB_CONFIGFS_RNDIS
        CONFIG_USB_CONFIGFS_ECM
        CONFIG_USB_CONFIGFS_EEM
        CONFIG_USB_CONFIGFS_MASS_STORAGE
        CONFIG_USB_CONFIGFS_F_HID
        CONFIG_USB_CONFIGFS_SERIAL
        CONFIG_USB_CONFIGFS_ACM
        CONFIG_USB_SERIAL_GENERIC
        CONFIG_BRIDGE
        CONFIG_TUN
        CONFIG_VETH
        CONFIG_DUMMY
        CONFIG_PACKET
        CONFIG_USB_STORAGE
    )

    NETHUNTER_REQUIRED_M=(
        CONFIG_CFG80211
        CONFIG_MAC80211
        CONFIG_RTL8XXXU
        CONFIG_ATH_COMMON
        CONFIG_ATH9K_HW
        CONFIG_ATH9K_COMMON
        CONFIG_ATH9K_HTC
        CONFIG_RT2X00
        CONFIG_RT2800USB
        CONFIG_RT2800_LIB
        CONFIG_RT2X00_LIB_USB
        CONFIG_RT2X00_LIB
        CONFIG_BT_HCIBTUSB
        CONFIG_BT_HCIVHCI
        CONFIG_USB_NET_CDC_SUBSET
        CONFIG_USB_NET_RNDIS_HOST
        CONFIG_USB_SERIAL
        CONFIG_USB_SERIAL_CH341
        CONFIG_USB_SERIAL_CP210X
        CONFIG_USB_SERIAL_FTDI_SIO
        CONFIG_USB_SERIAL_PL2303
        CONFIG_USB_SERIAL_OPTION
        CONFIG_USB_ACM
        CONFIG_PACKET_DIAG
        CONFIG_CIFS
        CONFIG_NFS_FS
        CONFIG_NFS_V3
        CONFIG_NFS_V4
        CONFIG_LOCKD
        CONFIG_SUNRPC
    )

    for required in "${NETHUNTER_REQUIRED_Y[@]}"; do
        if ! grep -qx "${required}=y" "$OUT_DIR/.config"; then
            echo "[-] NetHunter requirement ${required}=y is missing after olddefconfig."
            exit 1
        fi
    done

    for required in "${NETHUNTER_REQUIRED_M[@]}"; do
        if ! grep -qx "${required}=m" "$OUT_DIR/.config"; then
            echo "[-] NetHunter requirement ${required}=m is missing after olddefconfig."
            exit 1
        fi
    done

    # Verify RTL8188EUS firmware remains configured as built-in.
    if ! grep -qx 'CONFIG_FW_LOADER=y' "$OUT_DIR/.config"; then
        echo "[-] CONFIG_FW_LOADER=y was not retained."
        exit 1
    fi

    if ! grep -Fqx 'CONFIG_EXTRA_FIRMWARE="rtlwifi/rtl8188eufw.bin"' "$OUT_DIR/.config"; then
        echo "[-] RTL8188EUS built-in firmware setting was not retained."
        exit 1
    fi

    if ! grep -Fqx 'CONFIG_EXTRA_FIRMWARE_DIR="firmware"' "$OUT_DIR/.config"; then
        echo "[-] RTL8188EUS firmware directory setting was not retained."
        exit 1
    fi

    echo "[+] NetHunter configuration validated."
fi

# Validate fixed Performance HZ after olddefconfig.
if [ "$HZ" != "500" ]; then
    echo "[-] Expected Performance profile HZ=500, received HZ=$HZ."
    exit 1
fi
EXPECTED_HZ=500

if ! grep -qx "CONFIG_HZ_${EXPECTED_HZ}=y" "$OUT_DIR/.config"; then
    echo "[-] CONFIG_HZ_${EXPECTED_HZ}=y was not retained."
    exit 1
fi

if ! grep -qx "CONFIG_HZ=${EXPECTED_HZ}" "$OUT_DIR/.config"; then
    echo "[-] CONFIG_HZ=${EXPECTED_HZ} was not retained."
    exit 1
fi
# Generate SELinux headers required by ReSukiSU
if [ "$ROOT" == "resukisu" ]; then
    echo "[+] Generating SELinux headers for ReSukiSU..."
    make O="$OUT_DIR" ARCH=arm64 CC=clang LLVM=1 LLVM_IAS=1 security/selinux/ || {
        echo "[-] Failed to generate SELinux headers."
        exit 1
    }
fi

# Fail closed if Kconfig does not retain the requested BBR/FQ configuration.
for required in CONFIG_TCP_CONG_ADVANCED CONFIG_TCP_CONG_BBR CONFIG_DEFAULT_BBR CONFIG_NET_SCH_FQ; do
    if ! grep -qx "${required}=y" "$OUT_DIR/.config"; then
        echo "[-] Required networking option ${required}=y is missing after olddefconfig."
        exit 1
    fi
done
if ! grep -Eq '^CONFIG_DEFAULT_TCP_CONG="bbr"$' "$OUT_DIR/.config"; then
    echo '[-] Default TCP congestion control is not BBR after olddefconfig.'
    exit 1
fi

# ==========================================
# Build
# ==========================================
CPUS="${BUILD_JOBS:-$(nproc --all)}"
if ! [[ "$CPUS" =~ ^[1-9][0-9]*$ ]]; then
    echo "[-] BUILD_JOBS must be a positive integer (received: $CPUS)"
    exit 2
fi
MAKE_ARGS=(
    "-j${CPUS}" "O=${OUT_DIR}" "CC=clang" "LD=ld.lld" "AR=llvm-ar" "NM=llvm-nm"
    "OBJCOPY=llvm-objcopy" "OBJDUMP=llvm-objdump" "STRIP=llvm-strip"
    "LLVM=1" "LLVM_IAS=1" "KCFLAGS=${KERNEL_KCFLAGS}" "LDFLAGS=${KERNEL_LDFLAGS}"
)
[ -n "$AFDO_PROFILE" ] && MAKE_ARGS+=("CLANG_AUTOFDO_PROFILE=${AFDO_PROFILE}")

echo "[+] Building with ${CPUS} threads..."
make "${MAKE_ARGS[@]}" || { echo "[-] Build failed!"; exit 1; }

# Build and stage loadable modules for the separate NetHunter module ZIP.
MODULES_RELEASE_DIR=""
KERNEL_RELEASE=""

if [ "$NETHUNTER" == "on" ]; then
    echo "=========================================="
    echo "[+] Building NetHunter kernel modules..."
    echo "=========================================="

    DEPMOD_BIN="$(command -v depmod)" || {
        echo "[-] depmod is required to prepare the module dependency database."
        exit 1
    }

    make "${MAKE_ARGS[@]}" modules || {
        echo "[-] NetHunter kernel module compilation failed."
        exit 1
    }

    KERNEL_RELEASE=$(make O="$OUT_DIR" ARCH=arm64 CC=clang LLVM=1 LLVM_IAS=1 -s kernelrelease) || {
        echo "[-] Could not determine kernel release."
        exit 1
    }

    [ -n "$KERNEL_RELEASE" ] || {
        echo "[-] Kernel release string is empty."
        exit 1
    }

    MODULES_STAGE_DIR="$(mktemp -d "$KERNEL_DIR/.nethunter-modules.XXXXXX")" || {
        echo "[-] Could not create a unique modules staging directory."
        exit 1
    }

    echo "[+] Installing modules into staging directory..."
    make "${MAKE_ARGS[@]}" \
        INSTALL_MOD_PATH="$MODULES_STAGE_DIR" \
        DEPMOD="$DEPMOD_BIN" \
        modules_install || {
            echo "[-] modules_install failed."
            exit 1
        }

    MODULES_RELEASE_DIR="$MODULES_STAGE_DIR/lib/modules/$KERNEL_RELEASE"

    if [ ! -d "$MODULES_RELEASE_DIR" ]; then
        echo "[-] Installed module directory not found: $MODULES_RELEASE_DIR"
        exit 1
    fi

    if [ ! -s "$MODULES_RELEASE_DIR/modules.dep" ]; then
        echo "[-] modules.dep was not generated."
        exit 1
    fi

    # Verify the modules required by the NetHunter Wi-Fi/Bluetooth package.
    REQUIRED_NETHUNTER_MODULES=(
        bluetooth
        btusb
        hci_uart
        btqca
        hci_vhci
        cfg80211
        mac80211
        rtl8xxxu
    )

    for module in "${REQUIRED_NETHUNTER_MODULES[@]}"; do
        if ! find "$MODULES_RELEASE_DIR" -type f \
            \( -name "${module}.ko" -o -name "${module}.ko.xz" -o -name "${module}.ko.zst" \) \
            -print -quit | grep -q .; then
            echo "[-] Required NetHunter module is missing: ${module}"
            exit 1
        fi
    done

    MODULE_COUNT=$(find "$MODULES_RELEASE_DIR" -type f \
        \( -name '*.ko' -o -name '*.ko.xz' -o -name '*.ko.zst' \) | wc -l)

    echo "[+] NetHunter module staging validated."
    echo "[+] Kernel release: $KERNEL_RELEASE"
    echo "[+] Staged module count: $MODULE_COUNT"
    echo "[+] Staging directory: $MODULES_RELEASE_DIR"
fi

# ==========================================
# KPM Post-Build Patching
# ==========================================
if [ "$KPM" == "on" ] && [ "$KPM_PATCH" != "off" ]; then
    echo "=========================================="
    echo "[+] Patching kernel Image with KernelPatch..."
    echo "=========================================="

    # kptools operates on the raw (uncompressed) Image
    RAW_IMAGE="$ZIMAGE_DIR/Image"
    if [ ! -f "$RAW_IMAGE" ]; then
        if [ -f "$ZIMAGE_DIR/Image.gz" ]; then
            echo "[+] Decompressing Image.gz for KPM patching..."
            gzip -dk "$ZIMAGE_DIR/Image.gz"
        else
            echo "[-] No kernel Image found for KPM patching!"; exit 1
        fi
    fi

    cp "$RAW_IMAGE" "${RAW_IMAGE}.orig"
    "$KPTOOLS_BIN" -p -i "${RAW_IMAGE}.orig" -S "$KPM_SUPERKEY" -k "$KPIMG_BIN" -o "$RAW_IMAGE"
    KPM_RC=$?
    rm -f "${RAW_IMAGE}.orig"

    if [ $KPM_RC -ne 0 ]; then
        echo "[-] KPM patching failed (exit code: $KPM_RC)!"
        exit 1
    fi

    # Re-compress if the build originally produced Image.gz
    if [ -f "$ZIMAGE_DIR/Image.gz" ]; then
        echo "[+] Re-compressing patched Image → Image.gz"
        gzip -nkf "$RAW_IMAGE"
    fi

    echo "[+] KPM patching successful"
    echo "[+] SuperKey: $KPM_SUPERKEY"
elif [ "$KPM" == "on" ]; then
    echo "[!] KPM runtime patching skipped (kpm_patch=off)"
fi

# ==========================================
# Package
# ==========================================
OUTPUT_PREFIX="Onyx-Elite-NetHunter"

# Preserve previous ZIPs and release artifacts.
# Use a unique temporary directory for this build.
TIME=$(date "+%Y%m%d-%H%M%S")
TEMP_DIR="$(mktemp -d "$KERNEL_DIR/.anykernel_temp.${TIME}.XXXXXX")" || {
    echo "[-] Failed to create a unique temporary packaging directory."
    exit 1
}

[ ! -d "$KERNEL_DIR/anykernel" ] && { echo "[-] anykernel directory not found!"; exit 1; }
cp -r "$KERNEL_DIR/anykernel" "$TEMP_DIR"

# Copy kernel image
for img in Image.gz-dtb Image.gz Image; do
    [ -f "$ZIMAGE_DIR/$img" ] && { cp -v "$ZIMAGE_DIR/$img" "$TEMP_DIR/"; break; }
done


# Include RTL8188EUS firmware redistribution license in NetHunter packages.
if [ "$NETHUNTER" == "on" ]; then
    RTL8188EU_LICENSE="$KERNEL_DIR/firmware/LICENCE.rtlwifi_firmware.txt"

    if [ ! -f "$RTL8188EU_LICENSE" ]; then
        echo "[-] RTL8188EUS firmware license file is missing."
        exit 1
    fi

    install -m 0644 "$RTL8188EU_LICENSE" "$TEMP_DIR/LICENCE.rtlwifi_firmware.txt" || exit 1
    echo "[+] RTL8188EUS firmware license added to package."
fi

# Build filename
ZIP_SUFFIX=""
if [ "$VARIANT" == "stock" ]; then
    ZIP_SUFFIX="-stock"
elif [ "$VARIANT" == "root" ]; then
    ZIP_SUFFIX="-root-$REPO_NAME"
elif [ "$VARIANT" == "susfs" ]; then
    ZIP_SUFFIX="-susfs-$REPO_NAME-v2.4.0"
fi

[ "$KPM" == "on" ] && ZIP_SUFFIX="${ZIP_SUFFIX}-kpm"
[ "$HARDENED" == "on" ] && ZIP_SUFFIX="${ZIP_SUFFIX}-hardened"
[ "$BYPASSCHARGING" == "on" ] && ZIP_SUFFIX="${ZIP_SUFFIX}-bypasscharging"
[ "$DROIDSPACES" == "on" ] && ZIP_SUFFIX="${ZIP_SUFFIX}-droidspaces"
[ "$NETHUNTER" == "on" ] && ZIP_SUFFIX="${ZIP_SUFFIX}-nethunter"
[ "$HTSR" == "off" ] && ZIP_SUFFIX="${ZIP_SUFFIX}-nohtsr"
[ "$WIFI_EXPLOIT" == "off" ] && ZIP_SUFFIX="${ZIP_SUFFIX}-nowifi"
[ "$KGSL_EXPLOIT" == "off" ] && ZIP_SUFFIX="${ZIP_SUFFIX}-nokgsl"
[ "$DATA_EXPLOIT" == "off" ] && ZIP_SUFFIX="${ZIP_SUFFIX}-nodata"

HZ_LABEL=""
case "$HZ" in 100) HZ_LABEL="-powersave" ;; 500) HZ_LABEL="-performance" ;; 1000) HZ_LABEL="-ultra-performance" ;; *) HZ_LABEL="-balance" ;; esac

ZIP_NAME="${OUTPUT_PREFIX}-${VERSION}${ZIP_SUFFIX}${HZ_LABEL}-$TIME.zip"

if [ -e "$KERNEL_DIR/$ZIP_NAME" ]; then
    echo "[-] Refusing to overwrite existing kernel ZIP: $ZIP_NAME"
    exit 1
fi

(
    cd "$TEMP_DIR" &&
    zip -r9 "$KERNEL_DIR/$ZIP_NAME" * -x .git README.md '*placeholder' > /dev/null
) || {
    echo "[-] Kernel ZIP packaging failed."
    exit 1
}

# Remove only this build's unique temporary directory.
rm -rf -- "$TEMP_DIR"
TEMP_DIR=""

# Copy to release dir without replacing previous artifacts.
mkdir -p "$KERNEL_DIR/Onyx-Elite-NetHunter-Release"

if [ -e "$KERNEL_DIR/Onyx-Elite-NetHunter-Release/$ZIP_NAME" ]; then
    echo "[-] Refusing to overwrite existing release artifact: $ZIP_NAME"
    exit 1
fi

cp "$KERNEL_DIR/$ZIP_NAME" "$KERNEL_DIR/Onyx-Elite-NetHunter-Release/" || exit 1

# Package NetHunter kernel modules and RTL8188EUS firmware
# into one regular BakaSU module ZIP.
if [ "$NETHUNTER" == "on" ]; then
    NH_MODULE_SOURCE="$KERNEL_DIR/packaging/nethunter-bakasu"
    RTL8188EU_SOURCE="$KERNEL_DIR/packaging/rtl8188eus-firmware"
    RTL8188EU_FW="$RTL8188EU_SOURCE/system/odm/firmware/o10u/rtlwifi/rtl8188eufw.bin"
    RTL8188EU_LICENSE="$RTL8188EU_SOURCE/LICENCE.rtlwifi_firmware.txt"
    RTL8188EU_SHA256="2ff74315287529dec2e50eb57d6e0c97d2116f28ae166773ccdf93b6360000c4"

    NH_MODULE_ZIP="$KERNEL_DIR/Onyx-Elite-NetHunter-Release/Onyx-Elite-NetHunter-BakaSU-Module-v1.0.0-$TIME.zip"

    echo "[+] Packaging combined NetHunter BakaSU module..."

    if [ ! -s "$NH_MODULE_SOURCE/module.prop" ] ||
       [ ! -f "$RTL8188EU_FW" ] ||
       [ ! -f "$RTL8188EU_LICENSE" ] ||
       [ ! -d "$MODULES_RELEASE_DIR" ] ||
       [ ! -s "$MODULES_RELEASE_DIR/modules.dep" ]; then
        echo "[-] NetHunter module source, staged modules, or firmware is missing."
        exit 1
    fi

    if ! grep -Fxq 'id=onyx_nethunter' "$NH_MODULE_SOURCE/module.prop"; then
        echo "[-] NetHunter module ID is invalid."
        exit 1
    fi

    if ! printf '%s  %s\n' "$RTL8188EU_SHA256" "$RTL8188EU_FW" | sha256sum -c - >/dev/null; then
        echo "[-] RTL8188EUS source firmware SHA256 verification failed."
        exit 1
    fi

    REQUIRED_NETHUNTER_MODULES=(
        bluetooth btusb hci_uart btqca hci_vhci cfg80211 mac80211 rtl8xxxu
    )

    for module in "${REQUIRED_NETHUNTER_MODULES[@]}"; do
        if ! find "$MODULES_RELEASE_DIR" -type f \
            \( -name "${module}.ko" -o -name "${module}.ko.xz" -o -name "${module}.ko.zst" \) \
            -print -quit | grep -q .; then
            echo "[-] Required NetHunter module is missing: $module"
            exit 1
        fi
    done

    if [ -e "$NH_MODULE_ZIP" ]; then
        echo "[-] Refusing to overwrite existing NetHunter module ZIP."
        exit 1
    fi

    NH_MODULE_STAGE="$(mktemp -d "$KERNEL_DIR/.nethunter-module-package.${TIME}.XXXXXX")" || {
        echo "[-] Could not create NetHunter module staging directory."
        exit 1
    }

    mkdir -p \
        "$NH_MODULE_STAGE/lib/modules/$KERNEL_RELEASE" \
        "$NH_MODULE_STAGE/system/odm/firmware/o10u/rtlwifi" || exit 1

    install -m 0644 "$NH_MODULE_SOURCE/module.prop" \
        "$NH_MODULE_STAGE/module.prop" || exit 1
    install -m 0755 "$NH_MODULE_SOURCE/service.sh" \
        "$NH_MODULE_STAGE/service.sh" || exit 1

    cp -a "$MODULES_RELEASE_DIR/." \
        "$NH_MODULE_STAGE/lib/modules/$KERNEL_RELEASE/" || exit 1

    install -m 0644 "$RTL8188EU_FW" \
        "$NH_MODULE_STAGE/system/odm/firmware/o10u/rtlwifi/rtl8188eufw.bin" || exit 1

    install -m 0644 "$RTL8188EU_LICENSE" \
        "$NH_MODULE_STAGE/LICENCE.rtlwifi_firmware.txt" || exit 1

    printf '%s\n' "$KERNEL_RELEASE" > "$NH_MODULE_STAGE/kernel.release"

    PACKAGE_FW_SHA256=$(sha256sum \
        "$NH_MODULE_STAGE/system/odm/firmware/o10u/rtlwifi/rtl8188eufw.bin" | awk '{print $1}')

    if [ "$PACKAGE_FW_SHA256" != "$RTL8188EU_SHA256" ]; then
        echo "[-] Firmware in NetHunter staging directory failed SHA256 verification."
        exit 1
    fi

    (
        cd "$NH_MODULE_STAGE" &&
        zip -q -r1 "$NH_MODULE_ZIP" \
            module.prop kernel.release service.sh lib system LICENCE.rtlwifi_firmware.txt
    ) || {
        echo "[-] NetHunter BakaSU module ZIP creation failed."
        exit 1
    }

    unzip -tq "$NH_MODULE_ZIP" >/dev/null || {
        echo "[-] NetHunter BakaSU module ZIP integrity check failed."
        exit 1
    }

    if ! unzip -Z1 "$NH_MODULE_ZIP" | grep -Fxq "lib/modules/$KERNEL_RELEASE/modules.dep"; then
        echo "[-] modules.dep is missing from the NetHunter ZIP."
        exit 1
    fi

    PACKAGE_FW_SHA256=$(unzip -p "$NH_MODULE_ZIP" \
        system/odm/firmware/o10u/rtlwifi/rtl8188eufw.bin | sha256sum | awk '{print $1}')

    if [ "$PACKAGE_FW_SHA256" != "$RTL8188EU_SHA256" ]; then
        echo "[-] Firmware inside NetHunter ZIP failed SHA256 verification."
        exit 1
    fi

    rm -rf -- "$NH_MODULE_STAGE"
NH_MODULE_STAGE=""

    echo "[+] Combined NetHunter BakaSU module packaged and verified."
    echo "[+] Kernel release: $KERNEL_RELEASE"
    echo "[+] Included kernel modules: $(find "$MODULES_RELEASE_DIR" -type f \
        \( -name '*.ko' -o -name '*.ko.xz' -o -name '*.ko.zst' \) | wc -l)"
    echo "[+] Included RTL8188EUS firmware and license."
    echo "[+] NetHunter module ZIP: $NH_MODULE_ZIP"

    if [ "$GITHUB_ACTIONS" == "true" ]; then
        echo "NETHUNTER_MODULE_ZIP_PATH=$NH_MODULE_ZIP" >> "$GITHUB_ENV"
        echo "NETHUNTER_MODULE_ZIP_NAME=$(basename "$NH_MODULE_ZIP")" >> "$GITHUB_ENV"
    fi
fi

# GitHub Actions outputs
if [ "$GITHUB_ACTIONS" == "true" ]; then
    echo "ZIP_PATH=$KERNEL_DIR/$ZIP_NAME" >> "$GITHUB_ENV"
    echo "ZIP_NAME=$ZIP_NAME" >> "$GITHUB_ENV"
    [ "$KPM" == "on" ] && echo "KPM_SUPERKEY=$KPM_SUPERKEY" >> "$GITHUB_ENV"
    [ -n "$KERNEL_RELEASE" ] && echo "KERNEL_RELEASE=$KERNEL_RELEASE" >> "$GITHUB_ENV"
fi

BUILD_END=$(date +"%s")
DIFF=$((BUILD_END - BUILD_START))
echo -e "\n=========================================="
echo "Build completed in $((DIFF / 60))m $((DIFF % 60))s"
echo "Output: $KERNEL_DIR/$ZIP_NAME"
echo "=========================================="
