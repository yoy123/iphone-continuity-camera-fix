#!/usr/bin/env python3
"""Find and patch deviceRequiresMuxConfiguration in usbmuxd."""
import subprocess, struct, sys, os, shutil

USBMUXD = '/System/Library/PrivateFrameworks/MobileDevice.framework/Versions/A/Resources/usbmuxd'

data = bytearray(subprocess.check_output(
    ['lipo', '-thin', 'x86_64', '-output', '/dev/stdout', USBMUXD],
    stderr=subprocess.DEVNULL))

# Find function start near 0xcc94 (where deviceRequiresMuxConfiguration string is referenced)
func_start = None
for k in range(0xcc94, max(0, 0xcc94-512), -1):
    if data[k] == 0x55 and (k == 0 or data[k-1] in (0xc3, 0xcc, 0x90, 0xcb)):
        func_start = k
        break

if func_start is None:
    print("Could not find function start")
    sys.exit(1)

print(f"Function deviceRequiresMuxConfiguration starts at file offset 0x{func_start:x}")

# Dump 400 bytes for analysis
for off in range(0, 400, 16):
    addr = func_start + off
    chunk = data[addr:addr+16]
    hexstr = ' '.join(f'{b:02x}' for b in chunk)
    print(f'  0x{addr:04x}: {hexstr}')

# The simplest patch: replace function prologue with:
#   mov eax, 1   (b8 01 00 00 00)
#   ret          (c3)
# This makes deviceRequiresMuxConfiguration always return true

print(f"\nOriginal first 6 bytes: {data[func_start:func_start+6].hex()}")
print(f"Patch: b8 01 00 00 00 c3  (mov eax, 1; ret)")

if '--patch' in sys.argv:
    # Create patched x86_64 slice
    patched = bytearray(data)
    patched[func_start:func_start+6] = b'\xb8\x01\x00\x00\x00\xc3'
    
    # Write patched slice
    patched_slice = '/tmp/usbmuxd-patched-x86_64'
    with open(patched_slice, 'wb') as f:
        f.write(patched)
    
    # Extract arm64 and arm64e slices
    for arch in ['arm64', 'arm64e']:
        subprocess.run(['lipo', '-thin', arch, '-output', f'/tmp/usbmuxd-{arch}', USBMUXD],
                      stderr=subprocess.DEVNULL, check=True)
    
    # Recombine with lipo
    patched_output = '/tmp/usbmuxd-patched'
    subprocess.run(['lipo', '-create',
                   patched_slice,
                   '/tmp/usbmuxd-arm64',
                   '/tmp/usbmuxd-arm64e',
                   '-output', patched_output], check=True)
    
    # Backup original
    backup = USBMUXD + '.bak'
    if not os.path.exists(backup):
        shutil.copy2(USBMUXD, backup)
        print(f"Backed up original to {backup}")
    
    # Install patched version
    shutil.copy2(patched_output, USBMUXD)
    os.chmod(USBMUXD, 0o755)
    print(f"Installed patched usbmuxd")
    
    # Verify
    verify = subprocess.check_output(['lipo', '-thin', 'x86_64', '-output', '/dev/stdout', USBMUXD],
                                     stderr=subprocess.DEVNULL)
    if verify[func_start:func_start+6] == b'\xb8\x01\x00\x00\x00\xc3':
        print("Verification: PASS")
    else:
        print("Verification: FAIL!")
else:
    print("\nRun with --patch to apply the binary patch")
