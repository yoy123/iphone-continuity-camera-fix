# -*- mode: python ; coding: utf-8 -*-


a = Analysis(
    ['/Users/danielambiase/Desktop/iPhone_enumerate/iphone-usb-fix.py'],
    pathex=['/Users/danielambiase/Desktop/iPhone_enumerate/vendor'],
    binaries=[('/Users/danielambiase/Desktop/iPhone_enumerate/vendor/usb1/libusb-1.0.dylib', 'usb1')],
    datas=[],
    hiddenimports=['usb1.libusb1', 'usb1._libusb1', 'libusb1'],
    hookspath=[],
    hooksconfig={},
    runtime_hooks=[],
    excludes=[],
    noarchive=False,
    optimize=0,
)
pyz = PYZ(a.pure)

exe = EXE(
    pyz,
    a.scripts,
    a.binaries,
    a.datas,
    [],
    name='iphone-usb-fix-runner',
    debug=False,
    bootloader_ignore_signals=False,
    strip=False,
    upx=True,
    upx_exclude=[],
    runtime_tmpdir=None,
    console=True,
    disable_windowed_traceback=False,
    argv_emulation=False,
    target_arch=None,
    codesign_identity=None,
    entitlements_file=None,
)
