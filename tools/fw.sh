#!/usr/bin/env bash
# Build and flash the firmware for the Waveshare ESP32-S3-Touch-LCD-5.
#
#   tools/fw.sh build      apply our SDK patches, then build
#   tools/fw.sh flash      build, then flash the board over USB
#   tools/fw.sh monitor    show the board's console (Ctrl-] to quit; --no-reset
#                          attaches without restarting the board)
#
# Needs ESP-IDF v6.0.1 (~/esp/esp-idf-v6.0.1, or IDF_EXPORT=/path/to/export.sh)
# and your SDK token in sdk_token.local (one line, mgst_...; git-ignored).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SDK="$ROOT/third_party/muse-gadget-sdk"
ESP32="$SDK/esp32"
PATCHES="$ROOT/patches/muse-gadget-sdk"
BOARD=lcd5
BUILD="$ESP32/build-muse-waveshare-s3-lcd5"
TOKEN_FILE="$ROOT/sdk_token.local"

die() { echo "fw.sh: $*" >&2; exit 1; }

# Our changes to the SDK live as patches in this repo (the SDK is a pinned
# submodule, not a fork). Apply each one unless it's already in place.
#
# A copy of what was applied is kept in the SDK's git directory. When a patch
# changes (a pull), the old copies are taken back out first, provided that
# leaves the SDK checkout clean, i.e. it held nothing but our patches; and the
# build's sdkconfig is dropped, since it keeps its own values over the
# overlays the new patches may have changed.
APPLIED=""
unapply_old() { # DIR: take the patches in DIR back out, last first
    [[ -d "$1" ]] || return 1
    local old=() p i j
    for p in "$1"/*.patch; do old+=("$p"); done
    for ((i = ${#old[@]} - 1; i >= 0; i--)); do
        if ! git -C "$SDK" apply --reverse "${old[i]}" 2>/dev/null; then
            for ((j = i + 1; j < ${#old[@]}; j++)); do git -C "$SDK" apply "${old[j]}"; done
            return 1 # not these: put back what came out
        fi
    done
    [[ -z "$(git -C "$SDK" status --porcelain)" ]] && return 0
    for p in "${old[@]}"; do git -C "$SDK" apply "$p"; done
    return 1
}

# Before the copy was kept: try the patches as earlier commits had them.
unapply_committed() {
    local rev tmp p ok=1
    tmp="$(mktemp -d)"
    for rev in $(git -C "$ROOT" log --format=%H -n 20 -- patches/muse-gadget-sdk); do
        rm -rf "$tmp"/*
        for p in $(git -C "$ROOT" ls-tree --name-only "$rev" patches/muse-gadget-sdk/); do
            git -C "$ROOT" show "$rev:$p" > "$tmp/$(basename "$p")"
        done
        if unapply_old "$tmp"; then ok=0; break; fi
    done
    rm -rf "$tmp"
    return $ok
}

all_applied() {
    local p
    for p in "$PATCHES"/*.patch; do
        git -C "$SDK" apply --reverse --check "$p" 2>/dev/null || return 1
    done
}

apply_patches() {
    git -C "$ROOT" submodule update --init third_party/muse-gadget-sdk
    APPLIED="$(git -C "$SDK" rev-parse --absolute-git-dir)/fw-applied-patches"
    if [[ -n "$(git -C "$SDK" status --porcelain)" ]] && ! all_applied; then
        if [[ -d "$APPLIED" ]]; then
            unapply_old "$APPLIED"
        else
            unapply_committed
        fi || die "the SDK patches changed, and the SDK checkout has other local changes"
        echo "fw.sh: took out the previous SDK patches"
        rm -f "$BUILD/sdkconfig"
    fi
    local p
    for p in "$PATCHES"/*.patch; do
        if git -C "$SDK" apply --reverse --check "$p" 2>/dev/null; then
            continue # already applied
        fi
        git -C "$SDK" apply --check "$p" 2>/dev/null \
            || die "$(basename "$p") doesn't apply: the SDK checkout has other local changes"
        git -C "$SDK" apply "$p"
        echo "fw.sh: applied $(basename "$p")"
    done
    rm -rf "$APPLIED" && cp -R "$PATCHES" "$APPLIED"
    # An sdkconfig keeps its values over the overlays: start it again from
    # them when ours changed since.
    if [[ -f "$BUILD/sdkconfig" && "$ROOT/firmware/sdkconfig.todo" -nt "$BUILD/sdkconfig" ]]; then
        rm -f "$BUILD/sdkconfig"
    fi
}

# Hand the token to the build without printing it or letting git see it.
# A fresh build takes it from a private overlay; an existing sdkconfig keeps
# its own values over defaults, so update the line in place there.
token_overlay() {
    [[ -s "$TOKEN_FILE" ]] || die "put your SDK token in $TOKEN_FILE (gadgets.muse.ai > Account > SDK tokens)"
    mkdir -p "$BUILD"
    python3 - "$TOKEN_FILE" "$BUILD" <<'PY'
import os, re, sys
token_file, build = sys.argv[1], sys.argv[2]
token = open(token_file).read().strip()
if not re.fullmatch(r"mgst_[A-Za-z0-9_-]*[AEIMQUYcgkosw048]", token) or len(token) != 48:
    sys.exit("fw.sh: sdk_token.local doesn't look like an SDK token (48 characters, mgst_...)")
line = f'CONFIG_GADGET_SDK_TOKEN="{token}"\n'
overlay = os.path.join(build, "sdkconfig.token")
fd = os.open(overlay, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    f.write(line)
cfg = os.path.join(build, "sdkconfig")
if os.path.exists(cfg):
    text = open(cfg).read()
    new = re.sub(r'^CONFIG_GADGET_SDK_TOKEN=.*\n', line, text, flags=re.M)
    if new == text and line not in text:
        new = text + line
    if new != text:
        open(cfg, "w").write(new)
PY
    export MUSE_EXTRA_DEFAULTS="$ROOT/firmware/sdkconfig.todo;$BUILD/sdkconfig.token"
    export MUSE_EXTRA_COMPONENT_DIRS="$ROOT/components"
}

idf_env() {
    if [[ -n "${IDF_EXPORT:-}" ]]; then
        # shellcheck disable=SC1090
        . "$IDF_EXPORT" >/dev/null 2>&1
    elif ! command -v idf.py >/dev/null 2>&1; then
        local d
        for d in "$HOME/.espressif/esp-idf-v6.0.1" "$HOME/esp/esp-idf-v6.0.1"; do
            # shellcheck disable=SC1091
            [[ -f "$d/export.sh" ]] && { . "$d/export.sh" >/dev/null 2>&1; break; }
        done
    fi
    command -v idf.py >/dev/null 2>&1 || die "ESP-IDF v6.0.1 not found (see docs/05-open-questions-and-build.md)"
}

build() {
    apply_patches
    token_overlay
    "$ESP32/tools/muse/board.sh" build "$BOARD"
}

case "${1:-}" in
build)
    build
    ;;
flash)
    build
    "$ESP32/tools/muse/board.sh" flash "$BOARD" "${2:-}"
    ;;
monitor)
    # tools/fw.sh monitor [PORT] [--no-reset ...]: options go to idf.py monitor.
    shift
    sel=""
    if [[ $# -gt 0 && "$1" != -* ]]; then
        sel="$1"
        shift
    fi
    idf_env
    port="$(python3 "$ESP32/tools/muse/ports.py" "$BOARD" $sel)"
    cd "$ESP32" && exec idf.py -B "$BUILD" -p "$port" monitor "$@"
    ;;
*)
    sed -n '2,9p' "$0"
    exit 2
    ;;
esac
