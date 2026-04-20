#!/bin/bash
# install-cc-hook.sh — Install the Continuity Camera hook into launchd
# Run with: sudo bash install-cc-hook.sh

set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DYLIB_DST="/usr/local/lib/cc-wired-hook.dylib"
CCA_LABEL="com.apple.cmio.ContinuityCaptureAgent"
RAPPORTD_LABEL="com.apple.rapportd"
ENABLE_SYSTEM_BOOTSTRAP=0

if [[ "${1:-}" == "--system-bootstrap" ]]; then
    ENABLE_SYSTEM_BOOTSTRAP=1
fi

if [[ "$EUID" -ne 0 ]]; then
    echo "Run this script with sudo." >&2
    exit 1
fi

echo "Installing Continuity Camera wired hook..."

mkdir -p "$(dirname "$DYLIB_DST")"

if [[ -f "$SCRIPT_DIR/cc-wired-hook.dylib" ]]; then
    DYLIB_SRC="$SCRIPT_DIR/cc-wired-hook.dylib"
elif [[ -f "$DYLIB_DST" ]]; then
    DYLIB_SRC="$DYLIB_DST"
else
    echo "Missing hook binary. Expected $SCRIPT_DIR/cc-wired-hook.dylib or $DYLIB_DST" >&2
    exit 1
fi

cp "$DYLIB_SRC" "$DYLIB_DST"
chmod 644 "$DYLIB_DST"
chown root:wheel "$DYLIB_DST"
echo "  Installed $DYLIB_DST"

target_uid="${SUDO_UID:-}"
if [[ -z "$target_uid" ]]; then
    console_user="$(stat -f %Su /dev/console)"
    if [[ -n "$console_user" && "$console_user" != "root" ]]; then
        target_uid="$(id -u "$console_user")"
    fi
fi

if [[ -n "$target_uid" ]]; then
    launchctl asuser "$target_uid" launchctl setenv DYLD_INSERT_LIBRARIES "$DYLIB_DST"
    launchctl kickstart -k "gui/$target_uid/$CCA_LABEL" >/dev/null 2>&1 || true
    echo "  Updated gui/$target_uid launchd environment"
else
    echo "  Warning: no logged-in Aqua user found; setenv was not applied"
fi

if [[ "$ENABLE_SYSTEM_BOOTSTRAP" -eq 1 ]]; then
    launchctl setenv DYLD_INSERT_LIBRARIES "$DYLIB_DST"
    launchctl kickstart -k "system/$RAPPORTD_LABEL" >/dev/null 2>&1 || true
    echo "  Updated system launchd environment and restarted $RAPPORTD_LABEL"
fi

echo ""
echo "Done! Restart CCA with:"
echo "  launchctl kickstart -k gui/\$(id -u)/$CCA_LABEL"
if [[ "$ENABLE_SYSTEM_BOOTSTRAP" -eq 0 ]]; then
    echo ""
    echo "To also inject the hook into rapportd for stream-path testing, run:"
    echo "  sudo bash $0 --system-bootstrap"
fi
