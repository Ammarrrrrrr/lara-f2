# M1 iPad (iPad13,4 / iPadOS 27.0.1 24A446) support

This branch (`m1-ipad-24A446`) is based on lara `v1.0.31`
(`235cc705d8e086f9c60e7cddf2c7d49f36d50d6c`) and adds the local M1 iPad
PTOV/RemoteCall fixes used to get a working data-only kernel R/W on an
`iPad13,4` running `24A446`.

## Changes

- **`lara/kexploit/libkrw.m`** — port the local `.25` PTOV
  aperture/canonicalization method:
  - recognize physical-aperture VAs (`0xfffffdf...`) that are valid on
    wide-VA kernels but are not 42-bit logical pointers;
  - translate them through the live PTOV table before reads/writes;
  - select and validate the steady-state socket carrier page through PTOV.
- **`lara/kexploit/offsets.m`** — widen the 42-bit `ARM_LARGE_MEMORY`
  kernel VA range to the architectural end (`VM_MAX_KERNEL_ADDRESS =
  0xfffffecfffffffff`) and optionally deploy a bundled
  `kernelcache.release.ipad13` from the app bundle.
- **`lara/kexploit/offsets_profile.m`** — accept the full 42-bit kernel
  VA range when a signed v4 profile lists only the low 512 GiB, so kernel
  stacks above `0xfffffe8000000000` (observed around `0xfffffea7...`) are
  not rejected; optionally deploy a bundled signed profile named
  `iPad13_4-24A446.signed.v4.json` from the app bundle.
- **`lara/kexploit/TaskRop/RemoteCall.m`** — give the helper thread more
  time to settle on the exception path before reading its kernel stack
  (150 ms first attempt, 200 ms retries).
- **`lara/assets/iPad13_4-24A446.signed.v4.json`** — signed profile for
  this device/build, used by the bundled-profile deployment path. The
  optional 22 MB `kernelcache.release.ipad13` is not committed.

The Xcode project's synchronized folder group picks up
`lara/assets/iPad13_4-24A446.signed.v4.json` automatically.

## Build

Use Xcode 26.3 with the iOS 26.2 SDK:

```bash
xcodebuild -project lara.xcodeproj -scheme lara \
  -configuration Release \
  -derivedDataPath build/DerivedData \
  -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" CODE_SIGN_ENTITLEMENTS="" \
  build
```

The output is unsigned at
`build/DerivedData/Build/Products/Release-iphoneos/lara.app`; sign/sideload
it with your on-device installer (for example SideInstaller).

## Device verification

Verified on `iPad13,4` / iPadOS `27.0.1` (`24A446`) with an unsigned
`arm64e` build launched via `devicectl` in autorun test mode:

- `PTOV table ready count=16`
- socket carrier active and `libkrw` selftest PASS (64/32/16/8-bit R/W)
- `RemoteCall` initializes on SpringBoard (`remote getpid` returns 36,
  remote mmap and remote write/read match)
- no panic, target process remains alive after session teardown

## Scope

This remains a **data-only** kernel R/W and sandbox-escape stack: no
`kcall`, PAC signing, RO/SPTM writes, launchd persistence, or
trustcache/AMFI/csflags bypass. Keep the test device on iPadOS 27.0.1
(`24A446`); do not update it.
