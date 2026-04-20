#!/bin/zsh

set -euo pipefail

SCRIPT_DIR="${0:A:h}"
BUILD_DIR="$SCRIPT_DIR/build"
PAYLOAD_DIR="$BUILD_DIR/payload"
SCRIPTS_DIR="$BUILD_DIR/scripts"
PYINSTALLER_DIR="$BUILD_DIR/pyinstaller"
PYTHON_BIN="$SCRIPT_DIR/.venv/bin/python"
RUNNER_PATH="$PYINSTALLER_DIR/dist/iphone-usb-fix-runner"
CC_HOOK_SOURCE="$SCRIPT_DIR/cc-wired-hook.m"
CC_HOOK_OUTPUT="$BUILD_DIR/cc-wired-hook.dylib"
OUTPUT_PKG="$SCRIPT_DIR/iphone-usb-fix-1.0.0.pkg"

rm -rf "$BUILD_DIR"

if [[ ! -x "$PYTHON_BIN" ]]; then
  echo "Missing build interpreter at $PYTHON_BIN" >&2
  exit 1
fi

mkdir -p "$PYINSTALLER_DIR"

clang \
  -dynamiclib \
  -fno-objc-arc \
  -framework Foundation \
  -framework IOKit \
  -framework CoreMedia \
  -o "$CC_HOOK_OUTPUT" \
  "$CC_HOOK_SOURCE"

PYTHONPATH="$SCRIPT_DIR/vendor" "$PYTHON_BIN" -m PyInstaller \
  --clean \
  --noconfirm \
  --onefile \
  --name iphone-usb-fix-runner \
  --distpath "$PYINSTALLER_DIR/dist" \
  --workpath "$PYINSTALLER_DIR/build" \
  --specpath "$PYINSTALLER_DIR/spec" \
  --paths "$SCRIPT_DIR/vendor" \
  --hidden-import usb1.libusb1 \
  --hidden-import usb1._libusb1 \
  --hidden-import libusb1 \
  --add-binary "$SCRIPT_DIR/vendor/usb1/libusb-1.0.dylib:usb1" \
  "$SCRIPT_DIR/iphone-usb-fix.py"

mkdir -p "$PAYLOAD_DIR/Library/LaunchAgents"
mkdir -p "$PAYLOAD_DIR/Library/LaunchDaemons"
mkdir -p "$PAYLOAD_DIR/usr/local/bin"
mkdir -p "$PAYLOAD_DIR/usr/local/lib"
mkdir -p "$PAYLOAD_DIR/usr/local/libexec/iphone-usb-fix"
mkdir -p "$PAYLOAD_DIR/usr/local/libexec/iphone-usb-fix/vendor"
mkdir -p "$PAYLOAD_DIR/usr/local/share/doc/iphone-usb-fix"
mkdir -p "$SCRIPTS_DIR"

cp "$SCRIPT_DIR/com.local.iphone-usb-fix.plist" "$PAYLOAD_DIR/Library/LaunchAgents/com.local.iphone-usb-fix.plist"
cp "$SCRIPT_DIR/com.local.iphone-cc-kick.plist" "$PAYLOAD_DIR/Library/LaunchDaemons/com.local.iphone-cc-kick.plist"
cp "$SCRIPT_DIR/iphone-usb-fix.py" "$PAYLOAD_DIR/usr/local/bin/iphone-usb-fix.py"
cp "$SCRIPT_DIR/iphone-usb-fix-launcher" "$PAYLOAD_DIR/usr/local/bin/iphone-usb-fix-launcher"
cp "$RUNNER_PATH" "$PAYLOAD_DIR/usr/local/bin/iphone-usb-fix-runner"
cp "$CC_HOOK_OUTPUT" "$PAYLOAD_DIR/usr/local/lib/cc-wired-hook.dylib"
cp "$SCRIPT_DIR/install-cc-hook.sh" "$PAYLOAD_DIR/usr/local/libexec/iphone-usb-fix/install-cc-hook.sh"
cp "$SCRIPT_DIR/iphone-usb-fix-install-python3" "$PAYLOAD_DIR/usr/local/libexec/iphone-usb-fix/install-python3"
cp -R "$SCRIPT_DIR/vendor/." "$PAYLOAD_DIR/usr/local/libexec/iphone-usb-fix/vendor/"
cp "$SCRIPT_DIR/vendor/licenses/libusb1-COPYING" "$PAYLOAD_DIR/usr/local/share/doc/iphone-usb-fix/libusb1-COPYING"
cp "$SCRIPT_DIR/vendor/licenses/libusb1-COPYING.LESSER" "$PAYLOAD_DIR/usr/local/share/doc/iphone-usb-fix/libusb1-COPYING.LESSER"
cp "$SCRIPT_DIR/scripts/postinstall" "$SCRIPTS_DIR/postinstall"

chmod 644 "$PAYLOAD_DIR/Library/LaunchAgents/com.local.iphone-usb-fix.plist"
chmod 644 "$PAYLOAD_DIR/Library/LaunchDaemons/com.local.iphone-cc-kick.plist"
chmod 755 "$PAYLOAD_DIR/usr/local/bin/iphone-usb-fix.py"
chmod 755 "$PAYLOAD_DIR/usr/local/bin/iphone-usb-fix-launcher"
chmod 755 "$PAYLOAD_DIR/usr/local/bin/iphone-usb-fix-runner"
chmod 644 "$PAYLOAD_DIR/usr/local/lib/cc-wired-hook.dylib"
chmod 755 "$PAYLOAD_DIR/usr/local/libexec/iphone-usb-fix/install-cc-hook.sh"
chmod 755 "$PAYLOAD_DIR/usr/local/libexec/iphone-usb-fix/install-python3"
find "$PAYLOAD_DIR/usr/local/libexec/iphone-usb-fix/vendor" -type d -exec chmod 755 {} +
find "$PAYLOAD_DIR/usr/local/libexec/iphone-usb-fix/vendor" -type f -exec chmod 644 {} +
chmod 755 "$PAYLOAD_DIR/usr/local/libexec/iphone-usb-fix/vendor/usb1/libusb-1.0.dylib"
chmod 755 "$SCRIPTS_DIR/postinstall"

pkgbuild \
  --root "$PAYLOAD_DIR" \
  --scripts "$SCRIPTS_DIR" \
  --identifier com.local.iphone-usb-fix \
  --version 1.0.0 \
  --install-location / \
  "$OUTPUT_PKG"

echo "Created $OUTPUT_PKG"