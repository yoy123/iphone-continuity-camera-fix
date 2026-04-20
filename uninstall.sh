#!/bin/bash
# Uninstall iPhone Continuity Camera fix for Mac Pro 5,1 (OCLP)
set -e

echo "=== Uninstalling iPhone CC fix ==="

# 1. Unload launch agents/daemons
echo "Unloading launch agents/daemons..."
launchctl bootout gui/$(id -u)/com.local.iphone-usb-fix 2>/dev/null && echo "  Unloaded iphone-usb-fix (user)" || echo "  iphone-usb-fix (user) not loaded"
sudo launchctl bootout system/com.local.iphone-cc-kick 2>/dev/null && echo "  Unloaded iphone-cc-kick (system)" || echo "  iphone-cc-kick (system) not loaded"
sudo launchctl bootout system/com.local.iphone-en3-up 2>/dev/null && echo "  Unloaded iphone-en3-up (system)" || echo "  iphone-en3-up not loaded"

# 2. Restore original usbmuxd if backup exists
USBMUXD="/System/Library/PrivateFrameworks/MobileDevice.framework/Versions/A/Resources/usbmuxd"
USBMUXD_BAK="${USBMUXD}.bak"
if [[ -f "$USBMUXD_BAK" ]]; then
    echo "Restoring original usbmuxd from backup..."
    sudo cp "$USBMUXD_BAK" "$USBMUXD"
    sudo chmod 755 "$USBMUXD"
    sudo codesign -f -s - "$USBMUXD" 2>/dev/null || true
    echo "  Restored original usbmuxd"
    echo "  (Backup kept at $USBMUXD_BAK — remove manually if desired)"
else
    echo "  No usbmuxd backup found at $USBMUXD_BAK — skipping"
fi

# 3. Remove files
echo "Removing files..."
sudo rm -f /usr/local/lib/cc-wired-hook.dylib && echo "  Removed cc-wired-hook.dylib" || true
sudo rm -f /usr/local/lib/usbmuxd-cdc-hook.dylib && echo "  Removed usbmuxd-cdc-hook.dylib" || true
sudo rm -f /Library/LaunchDaemons/com.local.iphone-cc-kick.plist && echo "  Removed iphone-cc-kick.plist" || true
sudo rm -f /Library/LaunchDaemons/com.local.iphone-en3-up.plist && echo "  Removed iphone-en3-up.plist" || true
rm -f ~/Library/LaunchAgents/com.local.iphone-usb-fix.plist && echo "  Removed iphone-usb-fix.plist" || true
sudo rm -f /usr/local/bin/iphone-usb-fix-launcher && echo "  Removed iphone-usb-fix-launcher" || true
sudo rm -f /usr/local/bin/iphone-usb-fix-runner && echo "  Removed iphone-usb-fix-runner" || true
sudo rm -f /usr/local/bin/iphone-usb-fix.py && echo "  Removed iphone-usb-fix.py" || true

# 4. Remove libexec dir if exists
sudo rm -rf /usr/local/libexec/iphone-usb-fix 2>/dev/null && echo "  Removed libexec/iphone-usb-fix" || true

# 5. Restart usbmuxd and kill CCA
echo "Restarting usbmuxd..."
sudo launchctl kickstart -k system/com.apple.usbmuxd 2>/dev/null && echo "  Restarted usbmuxd" || true
killall ContinuityCaptureAgent 2>/dev/null && echo "  Killed ContinuityCaptureAgent" || echo "  ContinuityCaptureAgent not running"

echo ""
echo "=== Uninstall complete ==="
echo "A reboot is recommended to fully restore the original state."
