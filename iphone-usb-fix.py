#!/usr/bin/env python3
"""
Automatically switches iPhone from PTP-only (config 1) to composite mode
when connected via ASMedia USB controller on macOS with OCLP.
Required because AppleASMediaUSBXHCI driver doesn't support usbmuxd's
kCDCDoNotMatchThisDevice IOKit configuration switch.

USB config map (varies by iOS version):
  iOS 18: Config 4 = PTP + Mux + Valeria + NCM  (full Continuity Camera)
           Config 3 = PTP + Mux only
  iOS 26: Config 5 = PTP + Mux + Valeria + NCM  (full Continuity Camera)
           Config 4 = PTP + Mux + 3x 0xff/0xfd/0x1 (no Valeria/NCM)
           Config 3 = PTP + Mux only

Two-phase approach:
  Phase 1: Switch to any mux config (3/4) so usbmuxd can connect.
  Phase 2: Wait for iPhone to re-enumerate with full config (NCM+Valeria),
           switch to it, wait for NCM interface, then restart CC services.
"""
import usb1
import sys
import time
import subprocess
import logging
import os
import threading

logging.basicConfig(
    level=logging.INFO,
    format='%(asctime)s %(levelname)s %(message)s',
    handlers=[
        logging.FileHandler('/tmp/iphone-usb-fix.log'),
        logging.StreamHandler()
    ]
)

APPLE_VENDOR = 0x05ac
IPHONE_PRODUCT = 0x12a8
CCA_LABEL = 'com.apple.cmio.ContinuityCaptureAgent'
CC_HOOK_DYLIB = '/usr/local/lib/cc-wired-hook.dylib'
CC_HOOK_ENABLED = os.environ.get('IPHONE_USB_FIX_ENABLE_CC_HOOK') == '1'
IPHONE_USB_HARDWARE_PORT = 'iPhone USB'
FOLLOWUP_RESTART_DELAYS = (12,)


def find_best_config(dev):
    """
    Dynamically find the best config: prefers the one with Apple USB Mux + NCM + Valeria.
    Falls back to Mux-only, then highest available.
    Returns (best_full_config, best_mux_only_config).
    """
    best_full = None   # Mux + NCM (Continuity Camera)
    best_mux = None    # Mux only (Finder/idevice, no CC)

    for cfg in dev:
        v = cfg.getConfigurationValue()
        has_mux = False
        has_ncm = False
        has_valeria = False
        for iface in cfg:
            for s in iface:
                cls, sub, proto = s.getClass(), s.getSubClass(), s.getProtocol()
                if cls == 0xff and sub == 0xfe and proto == 0x02:
                    has_mux = True
                if cls == 0x02 and sub == 0x0d:
                    has_ncm = True
                if cls == 0xff and sub == 0x2a:
                    has_valeria = True
        if has_mux and (has_ncm or has_valeria):
            if best_full is None or v > best_full:
                best_full = v
        elif has_mux:
            if best_mux is None or v > best_mux:
                best_mux = v

    return best_full, best_mux


def get_current_config():
    """Read the iPhone's current active USB configuration. Returns None if not found."""
    with usb1.USBContext() as ctx:
        dev = ctx.getByVendorIDAndProductID(APPLE_VENDOR, IPHONE_PRODUCT)
        if not dev:
            return None
        try:
            h = dev.open()
            cfg = h.getConfiguration()
            h.close()
            return cfg
        except Exception:
            return None


def wait_for_stable_config(target_config, timeout=25):
    """
    Poll until iPhone is on target_config for 3 consecutive reads (6 seconds).
    Returns True if settled, False if timed out.
    """
    stable_count = 0
    deadline = time.time() + timeout
    prev_config = None
    while time.time() < deadline:
        with usb1.USBContext() as ctx:
            dev = ctx.getByVendorIDAndProductID(APPLE_VENDOR, IPHONE_PRODUCT)
            if dev:
                try:
                    h = dev.open()
                    cur = h.getConfiguration()
                    h.close()
                    if cur != prev_config:
                        logging.info(f"Config transition: {prev_config} -> {cur}")
                        prev_config = cur
                    if cur == target_config:
                        stable_count += 1
                        if stable_count >= 3:
                            return True
                    else:
                        stable_count = 0
                except Exception:
                    stable_count = 0
            else:
                stable_count = 0
        time.sleep(2)
    return False


def wait_for_full_config(timeout=30):
    """
    After the mux config is active and usbmuxd connects, the iPhone may
    re-enumerate to expose its full config (with NCM + Valeria for Continuity
    Camera). Poll until that config appears in the descriptors.
    Returns the full config number, or None if it never appeared.
    """
    deadline = time.time() + timeout
    while time.time() < deadline:
        with usb1.USBContext() as ctx:
            dev = ctx.getByVendorIDAndProductID(APPLE_VENDOR, IPHONE_PRODUCT)
            if dev:
                best_full, _ = find_best_config(dev)
                if best_full is not None:
                    logging.info(f"Full config {best_full} now available in descriptors")
                    return best_full
        time.sleep(2)
    return None


def get_hardware_port_interface(port_name):
    """Return the BSD interface name for a Network Hardware Port label."""
    try:
        result = subprocess.run(
            ['networksetup', '-listallhardwareports'],
            capture_output=True, text=True, timeout=5, check=True
        )
    except Exception:
        return None

    current_port = None
    for raw_line in result.stdout.splitlines():
        line = raw_line.strip()
        if line.startswith('Hardware Port: '):
            current_port = line.split(': ', 1)[1]
        elif current_port == port_name and line.startswith('Device: '):
            return line.split(': ', 1)[1]

    return None


def get_interface_details(iface):
    """Return ifconfig output for iface, or None if unavailable."""
    if not iface:
        return None

    try:
        result = subprocess.run(
            ['ifconfig', iface],
            capture_output=True, text=True, timeout=5, check=True
        )
        return result.stdout
    except Exception:
        return None


def wait_for_ncm_interface(timeout=15):
    """
    Wait for the NCM network interface to appear and become active.
    This is the virtual Ethernet link (typically en4+) created by config 5's
    CDC-NCM interfaces — required for remoted's wired device tunnel.
    """
    deadline = time.time() + timeout
    iphone_usb_iface = get_hardware_port_interface(IPHONE_USB_HARDWARE_PORT)
    saw_iphone_usb_iface = False

    while time.time() < deadline:
        try:
            if iphone_usb_iface:
                details = get_interface_details(iphone_usb_iface)
                if details:
                    saw_iphone_usb_iface = True
                    if 'status: active' in details and ('inet6 fe80' in details or 'inet ' in details):
                        logging.info(
                            f"iPhone USB interface {iphone_usb_iface} is active and ready"
                        )
                        return iphone_usb_iface

            result = subprocess.run(
                ['ifconfig', '-l'],
                capture_output=True, text=True, timeout=5
            )
            interfaces = result.stdout.strip().split()

            # Fall back to any active non-primary Ethernet-like interface.
            for iface in interfaces:
                if iface.startswith('en') and iface[2:].isdigit() and iface not in ('en0', 'en1', 'en2'):
                    check = subprocess.run(
                        ['ifconfig', iface],
                        capture_output=True, text=True, timeout=5
                    )
                    output = check.stdout
                    if 'status: active' in output and 'inet6 fe80' in output:
                        logging.info(f"NCM interface {iface} is active with IPv6 link-local")
                        return iface
        except Exception:
            pass
        time.sleep(2)

    if saw_iphone_usb_iface and iphone_usb_iface:
        logging.info(
            f"iPhone USB interface {iphone_usb_iface} exists but is not active yet; continuing anyway"
        )
        return iphone_usb_iface

    return None


def ensure_cc_hook_environment():
    """
    Export the hook dylib into the current GUI launchd bootstrap so the next
    ContinuityCaptureAgent restart loads it without editing Apple's plist.
    """
    if not CC_HOOK_ENABLED:
        logging.info("Continuity Camera hook auto-enable is disabled")
        return False

    if not os.path.exists(CC_HOOK_DYLIB):
        logging.warning(f"Continuity Camera hook dylib not installed at {CC_HOOK_DYLIB}")
        return False

    try:
        subprocess.run(
            ['launchctl', 'setenv', 'DYLD_INSERT_LIBRARIES', CC_HOOK_DYLIB],
            capture_output=True, text=True, timeout=5, check=True
        )
        logging.info(f"Configured launchd DYLD_INSERT_LIBRARIES={CC_HOOK_DYLIB}")
        return True
    except subprocess.CalledProcessError as e:
        message = e.stderr.strip() or e.stdout.strip() or str(e)
        logging.warning(f"Could not configure launchd environment for CCA hook: {message}")
    except Exception as e:
        logging.warning(f"Could not configure launchd environment for CCA hook: {e}")

    return False


def restart_continuity_capture_agent():
    """Restart ContinuityCaptureAgent from the current GUI bootstrap."""
    user_label = f'gui/{os.getuid()}/{CCA_LABEL}'

    try:
        subprocess.run(
            ['launchctl', 'kickstart', '-k', user_label],
            capture_output=True, text=True, timeout=5, check=True
        )
        logging.info("Restarted ContinuityCaptureAgent via launchctl kickstart")
        return
    except subprocess.CalledProcessError as e:
        message = e.stderr.strip() or e.stdout.strip() or str(e)
        logging.warning(f"launchctl kickstart failed for ContinuityCaptureAgent: {message}")
    except Exception as e:
        logging.warning(f"Could not restart ContinuityCaptureAgent via launchctl: {e}")

    try:
        subprocess.run(
            ['killall', 'ContinuityCaptureAgent'],
            capture_output=True, timeout=5
        )
        logging.info("Restarted ContinuityCaptureAgent via killall fallback")
    except Exception as e:
        logging.warning(f"Could not restart ContinuityCaptureAgent: {e}")


def trigger_ios_screen_capture_assistant_restart():
    """Restart the screen capture assistant so Valeria re-enumeration is retried."""
    trigger = '/tmp/iphone-cc-kick'
    try:
        if os.path.exists(trigger):
            os.remove(trigger)
        with open(trigger, 'w') as f:
            f.write(f'{time.time()}\n')
        logging.info("Triggered iOSScreenCaptureAssistant restart via WatchPaths")
    except Exception as e:
        logging.warning(f"Could not write CC kick trigger: {e}")

    try:
        subprocess.run(
            ['sudo', '-n', 'killall', 'iOSScreenCaptureAssistant'],
            capture_output=True, text=True, timeout=5, check=True
        )
        logging.info("Killed iOSScreenCaptureAssistant (launchd will respawn)")
    except subprocess.CalledProcessError as e:
        message = e.stderr.strip() or e.stdout.strip()
        if message:
            logging.info(f"Skipping direct iOSScreenCaptureAssistant kill: {message}")
    except Exception:
        pass


def schedule_followup_continuity_restart():
    """
    Retry the Continuity stack after companion-link has time to complete its
    secondary wired pairing over the NCM/Enet path.
    """
    def worker():
        elapsed = 0
        for delay in FOLLOWUP_RESTART_DELAYS:
            time.sleep(max(0, delay - elapsed))
            elapsed = delay
            logging.info(f"Follow-up Continuity restart after {delay}s")
            ensure_cc_hook_environment()
            restart_continuity_capture_agent()
            trigger_ios_screen_capture_assistant_restart()

    thread = threading.Thread(target=worker, daemon=True)
    thread.start()


def restart_continuity_services():
    """
    Restart ContinuityCaptureAgent so it re-discovers the iPhone as a wired
    device through remoted's NCM tunnel. Also poke iOSScreenCaptureAssistant.
    """
    ensure_cc_hook_environment()
    restart_continuity_capture_agent()
    trigger_ios_screen_capture_assistant_restart()
    schedule_followup_continuity_restart()


def switch_to_config(config_num):
    """Switch iPhone to a specific USB configuration. Returns True on success."""
    with usb1.USBContext() as ctx:
        dev = ctx.getByVendorIDAndProductID(APPLE_VENDOR, IPHONE_PRODUCT)
        if not dev:
            return False
        handle = dev.open()
        try:
            handle.detachKernelDriver(0)
        except Exception:
            pass
        try:
            handle.setConfiguration(config_num)
            handle.close()
            return True
        except usb1.USBError as e:
            logging.warning(f"setConfiguration({config_num}) failed: {e}")
            try:
                handle.close()
            except Exception:
                pass
            return False


def handle_iphone_connect():
    """
    Full connection handler: two-phase config switch + CC service restart.
    Phase 1: Get to a mux config so usbmuxd can connect.
    Phase 2: Wait for full config (NCM+Valeria), switch to it, restart CC.
    """
    with usb1.USBContext() as ctx:
        dev = ctx.getByVendorIDAndProductID(APPLE_VENDOR, IPHONE_PRODUCT)
        if not dev:
            return False

        best_full, best_mux = find_best_config(dev)

        # Read current config
        try:
            handle = dev.open()
            current_config = handle.getConfiguration()
            handle.close()
        except Exception:
            current_config = None

    # --- Phase 1: Get to a mux config ---
    if best_full is not None and current_config == best_full:
        logging.info(f"iPhone already on best full config {current_config}")
        # Skip to NCM wait
    elif best_full is not None and current_config != best_full:
        # Full config available — go straight to it
        logging.info(f"iPhone on config {current_config}, switching to full config {best_full}")
        if switch_to_config(best_full):
            label = "PTP + Mux + NCM + Valeria"
            logging.info(f"Switched to config {best_full} ({label})")
            logging.info(f"Waiting for config {best_full} to stabilize...")
            wait_for_stable_config(best_full, timeout=20)
        else:
            logging.warning(f"Failed to switch to full config {best_full}")
            return False
    else:
        # Full config not available yet — use mux-only first
        mux_target = best_mux
        if mux_target is None:
            logging.error("No usable composite config found on this iPhone")
            return False

        if current_config == mux_target:
            logging.info(f"iPhone already on mux config {mux_target}")
        else:
            logging.info(f"iPhone on config {current_config}, switching to mux config {mux_target} "
                         f"(full config not yet available)")
            if switch_to_config(mux_target):
                logging.info(f"Switched to mux config {mux_target} (PTP + Mux)")
                logging.info(f"Waiting for config {mux_target} to stabilize...")
                wait_for_stable_config(mux_target, timeout=20)
            else:
                logging.error(f"Failed to switch to mux config {mux_target}")
                return False

        # --- Phase 2: Wait for full config to become available ---
        logging.info("Phase 2: Waiting for iPhone to expose full config (NCM+Valeria)...")
        full_cfg = wait_for_full_config(timeout=30)
        if full_cfg is not None:
            cur = get_current_config()
            if cur == full_cfg:
                logging.info(f"iPhone already transitioned to full config {full_cfg}")
            else:
                logging.info(f"Switching from config {cur} to full config {full_cfg}")
                if switch_to_config(full_cfg):
                    logging.info(f"Switched to full config {full_cfg} (PTP + Mux + NCM + Valeria)")
                    wait_for_stable_config(full_cfg, timeout=20)
                else:
                    logging.warning(f"Failed to switch to full config {full_cfg}, staying on mux-only")
        else:
            logging.info("Full config never appeared in descriptors; trying the wired iPhone USB path anyway")

    # --- Phase 3: Wait for NCM interface ---
    logging.info("Phase 3: Waiting for NCM interface to come up...")
    ncm_iface = wait_for_ncm_interface(timeout=15)
    if ncm_iface:
        logging.info(f"NCM tunnel ready on {ncm_iface}")
    else:
        logging.warning("NCM interface did not come up — remoted wired tunnel may not work")

    # --- Phase 4: Restart Continuity Camera services ---
    # Give remoted a moment to complete the NCM handshake
    time.sleep(3)
    logging.info("Phase 4: Restarting Continuity Camera services...")
    restart_continuity_services()

    return True


if __name__ == '__main__':
    logging.info("iPhone USB fix: checking for device...")

    if len(sys.argv) > 1 and sys.argv[1] == '--watch':
        logging.info("Watch mode: polling for iPhone every 2s")
        last_seen = False
        last_switch_time = 0
        REENUMERATION_WINDOW = 60

        while True:
            with usb1.USBContext() as ctx:
                dev = ctx.getByVendorIDAndProductID(APPLE_VENDOR, IPHONE_PRODUCT)
                now = time.time()
                if dev and not last_seen:
                    logging.info(f"iPhone detected on Bus {dev.getBusNumber()}")
                    time.sleep(1)  # Let IOKit settle
                    handle_iphone_connect()
                    last_seen = True
                    last_switch_time = now
                elif not dev:
                    if last_seen and (now - last_switch_time) > REENUMERATION_WINDOW:
                        logging.info("iPhone disconnected")
                        last_seen = False
            time.sleep(2)
    else:
        success = handle_iphone_connect()
        sys.exit(0 if success else 1)
