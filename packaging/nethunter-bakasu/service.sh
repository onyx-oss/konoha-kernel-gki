#!/system/bin/sh
# Onyx Elite NetHunter - BakaSU module loader

MODDIR="${0%/*}"
LOG="$MODDIR/nethunter-load.log"
EXPECTED_RELEASE="$(cat "$MODDIR/kernel.release" 2>/dev/null)"
CURRENT_RELEASE="$(uname -r 2>/dev/null)"
MODPROBE="/system/bin/modprobe"

log_msg() {
    printf '%s %s\n' "$(date '+%F %T' 2>/dev/null)" "$*" >> "$LOG"
}

if [ -z "$EXPECTED_RELEASE" ] || [ "$CURRENT_RELEASE" != "$EXPECTED_RELEASE" ]; then
    log_msg "ERROR: kernel release mismatch; expected=$EXPECTED_RELEASE running=$CURRENT_RELEASE"
    exit 0
fi

MODULE_ROOT="$MODDIR/lib/modules/$CURRENT_RELEASE"

if [ ! -s "$MODULE_ROOT/modules.dep" ]; then
    log_msg "ERROR: modules.dep missing: $MODULE_ROOT"
    exit 0
fi

if [ ! -x "$MODPROBE" ]; then
    log_msg "ERROR: Android modprobe unavailable: $MODPROBE"
    exit 0
fi

load_module() {
    module="$1"

    if awk -v m="$module" '$1 == m { found=1 } END { exit !found }' /proc/modules; then
        log_msg "Already loaded: $module"
        return 0
    fi

    "$MODPROBE" -d "$MODULE_ROOT" "$module" >> "$LOG" 2>&1
    result=$?

    if [ "$result" -eq 0 ]; then
        log_msg "Loaded: $module"
    else
        log_msg "WARNING: unable to load $module (status=$result)"
    fi

    return 0
}

log_msg "Starting NetHunter module loader for $CURRENT_RELEASE"

for module in \
    bluetooth \
    hci_uart \
    btqca \
    cfg80211 \
    mac80211 \
    rtl8xxxu \
    ath9k_htc \
    rt2800usb \
    btusb \
    hci_vhci
do
    load_module "$module"
done

log_msg "NetHunter module loader finished"
exit 0
