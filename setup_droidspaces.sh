#!/bin/bash
set -euo pipefail

KERNEL_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${1:-out}"

if [[ "$OUT_DIR" != /* ]]; then
    OUT_DIR="$KERNEL_DIR/$OUT_DIR"
fi

CONFIG_FILE="$OUT_DIR/.config"
SCHED_FILE="$KERNEL_DIR/include/linux/sched.h"
PATCH_FILE="$KERNEL_DIR/patches/droidspaces-sysvipc-kabi.patch"

EXPECTED_SHA256="c47ff9ebb015430913058b3a08182b8c379812731613e1b23804eb6fa4e29ea4"

echo "=========================================="
echo "       DroidSpaces Kernel Setup"
echo "=========================================="

[ -f "$CONFIG_FILE" ] || {
    echo "[-] Config not found: $CONFIG_FILE"
    exit 1
}

[ -f "$PATCH_FILE" ] || {
    echo "[-] DroidSpaces KABI patch not found."
    exit 1
}

[ -x "$KERNEL_DIR/scripts/config" ] || {
    echo "[-] scripts/config is missing or not executable."
    exit 1
}

echo "[*] Verifying DroidSpaces patch..."
ACTUAL_SHA256="$(sha256sum "$PATCH_FILE" | awk '{print $1}')"

[ "$ACTUAL_SHA256" = "$EXPECTED_SHA256" ] || {
    echo "[-] DroidSpaces patch checksum mismatch."
    exit 1
}

echo "[*] Checking KABI patch state..."

HAS_SEM=0
HAS_SHM=0

grep -Fq 'ANDROID_KABI_USE(3, struct sysv_sem sysvsem);' "$SCHED_FILE" && HAS_SEM=1
grep -Fq '_ANDROID_KABI_REPLACE(ANDROID_KABI_RESERVE(4); ANDROID_KABI_RESERVE(5), struct sysv_shm sysvshm);' "$SCHED_FILE" && HAS_SHM=1

if [ "$HAS_SEM" -eq 1 ] && [ "$HAS_SHM" -eq 1 ]; then
    echo "[+] DroidSpaces KABI patch is already applied."
elif [ "$HAS_SEM" -eq 0 ] && [ "$HAS_SHM" -eq 0 ]; then
    echo "[*] Testing patch applicability..."
    patch --dry-run --batch --forward -p1 \
        -d "$KERNEL_DIR" < "$PATCH_FILE"

    BACKUP="$(mktemp "${TMPDIR:-/tmp}/sched.h.droidspaces.XXXXXX")"
    cp -p "$SCHED_FILE" "$BACKUP"

    echo "[*] Applying DroidSpaces KABI patch..."
    if ! patch --batch --forward -p1 \
        -d "$KERNEL_DIR" < "$PATCH_FILE"; then
        echo "[-] Patch failed. Restoring sched.h backup."
        cp -p "$BACKUP" "$SCHED_FILE"
        rm -f "$BACKUP"
        exit 1
    fi

    rm -f "$BACKUP"
    echo "[+] DroidSpaces KABI patch applied."
else
    echo "[-] Partial KABI patch detected. Refusing automatic modification."
    exit 1
fi

echo "[*] Enabling DroidSpaces kernel configs..."

CONFIGS=(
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

for cfg in "${CONFIGS[@]}"; do
    "$KERNEL_DIR/scripts/config" --file "$CONFIG_FILE" -e "$cfg"
done

echo "[+] DroidSpaces configuration requested."
echo "[*] Final Kconfig resolution and validation will run in build.sh."
