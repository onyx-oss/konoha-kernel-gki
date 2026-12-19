#!/usr/bin/env bash
set -Eeuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_URL="https://github.com/Baka-SU/BakaSU.git"
BASE_COMMIT="963810b7a14406599ced98b8d64107921b01a951"

PATCH_FILE="$ROOT_DIR/patches/bakasu/0001-open-redirect-remove.patch"
EXPECTED_SHA256="e5bc379d1940ba9fc4d7a2ad69953ea5cb0cfe1a9c98b3858d68f48d23c2f921"

CACHE_ROOT="$ROOT_DIR/.root_modules"
DEST="$CACHE_ROOT/BakaSU-prepared-${BASE_COMMIT:0:12}-${EXPECTED_SHA256:0:12}"

PATCH_FILES=(
    "kernel/supercall/dispatch.c"
    "userspace/ksud/src/android/susfs/api/features/open_redirect.rs"
    "userspace/ksud/src/android/susfs/api/magic.rs"
    "userspace/ksud/src/android/susfs/api/prelude.rs"
    "userspace/ksud/src/android/susfs/config/apply_ops.rs"
    "userspace/ksud/src/android/susfs/config/cli.rs"
    "userspace/ksud/src/android/susfs/config/model.rs"
    "userspace/ksud/src/android/susfs/config/set_ops.rs"
)

log() {
    printf '[BakaSU] %s\n' "$*" >&2
}

fail() {
    log "ERROR: $*"
    exit 1
}

command -v git >/dev/null 2>&1 || fail "Git tidak ditemukan."
command -v sha256sum >/dev/null 2>&1 || fail "sha256sum tidak ditemukan."

[[ -s "$PATCH_FILE" ]] || fail "Patch tidak ditemukan atau kosong: $PATCH_FILE"

ACTUAL_SHA256="$(sha256sum "$PATCH_FILE" | awk '{print $1}')"
[[ "$ACTUAL_SHA256" == "$EXPECTED_SHA256" ]] ||
    fail "SHA-256 patch tidak cocok: $ACTUAL_SHA256"

DIFF_COUNT="$(grep -c '^diff --git ' "$PATCH_FILE" || true)"
[[ "$DIFF_COUNT" == "8" ]] ||
    fail "Patch harus mencakup tepat 8 file; ditemukan $DIFF_COUNT."

mkdir -p "$CACHE_ROOT"

validate_prepared() {
    local dir="$1"
    local head origin changed expected untracked link_target

    [[ -d "$dir/.git" ]] || fail "Direktori bukan repository Git: $dir"

    head="$(git -C "$dir" rev-parse HEAD)"
    [[ "$head" == "$BASE_COMMIT" ]] ||
        fail "Commit source tidak sesuai: $head"

    origin="$(git -C "$dir" remote get-url origin)"
    [[ "$origin" == "$REPO_URL" ]] ||
        fail "Remote origin tidak sesuai: $origin"

    changed="$(git -C "$dir" diff --name-only "$BASE_COMMIT" | LC_ALL=C sort)"
    expected="$(printf '%s\n' "${PATCH_FILES[@]}" | LC_ALL=C sort)"

    [[ "$changed" == "$expected" ]] ||
        fail "Daftar perubahan source tidak sesuai dengan delapan file patch."

    git -C "$dir" diff --cached --quiet ||
        fail "Terdapat perubahan staged yang tidak diharapkan."

    untracked="$(git -C "$dir" ls-files --others --exclude-standard)"

    # build.sh intentionally creates this compatibility symlink.
    # Allow only this exact symlink when its target exists.
    if [[ -L "$dir/kernel/uapi" ]]; then
        link_target="$(readlink "$dir/kernel/uapi")"

        if [[ "$link_target" == "../uapi" && -d "$dir/uapi" ]]; then
            untracked="$(grep -vxF 'kernel/uapi' <<< "$untracked" || true)"
        fi
    fi

    [[ -z "$untracked" ]] ||
        fail "Terdapat file untracked di source hasil persiapan: $untracked"

    git -C "$dir" apply --reverse --check "$PATCH_FILE" >/dev/null 2>&1 ||
        fail "Patch Open Redirect tidak cocok dengan perubahan source."

    git -C "$dir" diff --check "$BASE_COMMIT" -- "${PATCH_FILES[@]}" ||
        fail "Pemeriksaan whitespace gagal."

    log "Source BakaSU dan patch Open Redirect tervalidasi."
}

# Gunakan hasil persiapan sebelumnya jika masih valid.
if [[ -e "$DEST" ]]; then
    log "Direktori hasil persiapan sudah ada; memvalidasi tanpa menimpanya."
    validate_prepared "$DEST"
    printf '%s\n' "$DEST"
    exit 0
fi

STAGE_DIR="$(mktemp -d "$CACHE_ROOT/.bakasu-stage.XXXXXX")"

cleanup() {
    if [[ -n "${STAGE_DIR:-}" && -d "$STAGE_DIR" ]]; then
        rm -rf -- "$STAGE_DIR"
    fi
}
trap cleanup EXIT

SOURCE_DIR="$STAGE_DIR/source"

log "Clone source resmi BakaSU..."
git clone --quiet --no-checkout "$REPO_URL" "$SOURCE_DIR"

log "Checkout commit yang dikunci..."
git -C "$SOURCE_DIR" checkout --quiet --detach "$BASE_COMMIT"

[[ "$(git -C "$SOURCE_DIR" rev-parse HEAD)" == "$BASE_COMMIT" ]] ||
    fail "Gagal mendapatkan commit BakaSU yang ditentukan."

[[ "$(git -C "$SOURCE_DIR" remote get-url origin)" == "$REPO_URL" ]] ||
    fail "Remote source hasil clone tidak sesuai."

log "Memeriksa patch..."
git -C "$SOURCE_DIR" apply --check "$PATCH_FILE"

log "Menerapkan Open Redirect REMOVE..."
git -C "$SOURCE_DIR" apply "$PATCH_FILE"

validate_prepared "$SOURCE_DIR"

# DEST belum pernah ada. Pemindahan ini tidak menimpa source lain.
[[ ! -e "$DEST" ]] || fail "Direktori tujuan muncul saat proses berjalan: $DEST"
mv "$SOURCE_DIR" "$DEST"

log "Persiapan BakaSU selesai."
printf '%s\n' "$DEST"
