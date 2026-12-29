# Wide-VA pointer canonicalization — must strip top-byte bits (bits 59:56)

**Scope:** iOS 27.0.1 (`24A446`) on `iPad13,4` (M1, 42-bit wide-VA kernel)
**Status:** fixed in `lara/kexploit/offsets_profile.m`
**Validated on-device:** 2026-12-29

## Symptom

Kernel data abort the moment a carrier dereferences a pointer read from kernel
memory:

```
panic(cpu 5 caller 0x…): Kernel data abort. at pc 0x…
  x1: 0xf4fffe1010225690      <- faulting pointer
  x2: 0x0000000000000008      <- 8-byte access
  esr: 0x0000000000960004     (translation fault, level 0)
  far: 0xf4fffe1010225690
```

A second capture faulted on `0xfdfffe10182944b0`. Both are valid kernel VAs
(`0xfffffe10…`) whose **top byte was corrupted to `0xf4`/`0xfd`**.

## Root cause

The wide-VA (42-bit) kernel on this device does **not** carry top-byte MTE tags.
A raw pointer read from kernel memory can still hold a PAC/signature nibble in
bits 59:56 — e.g. `0xf4fffe1010225690` is `0xfffffe1010225690` with nibble
`0x4` in bits 59:56. Preserving that nibble rebuilds a **non-canonical**
address (the canonical form always has top byte `0xff`, i.e. bits 59:56 =
`0xf`), and the CPU raises a translation fault.

lara's canonicalization kept the nibble whenever it had not yet concluded the
kernel was untagged:

- `lara_profile_wide_logical()` preserved `(raw >> 56) & 0xf` in bits 59:56,
- and `lara_profile_note_raw_ptr()` flipped `gWidePtrTagMode` to **"tags
  active"** on the **first** non-`0xf` nibble.

The second point is the trap: a **PAC-signed** field has a signature nibble in
exactly those bits, so a single signed pointer was enough to permanently
enable tag preservation, after which every access pointer was corrupted.

## Fix

`lara/kexploit/offsets_profile.m`:

1. `lara_profile_wide_logical()` now returns the **canonical address** for
   wide-VA kernels unless tag preservation is explicitly requested:
   mode 2 (no tags) → strip; mode 0 (unknown) → strip.
2. `lara_profile_note_raw_ptr()` no longer treats a non-`0xf` nibble as proof
   of an MTE tag, so a PAC-signed pointer can no longer flip the mode.
3. Escape hatch preserved for testing/other kernels:
   `LARA_WIDE_PRESERVE_TAG=1` restores the previous behaviour.

The signed profile's `va_layout/preserve_tag = true` is overridden in code
because the profile is signed and cannot be edited on-device; the runtime
observation is authoritative.

## Evidence (same build, before/after)

| | with tag preservation | canonical stripping |
|---|---|---|
| carrier | kernel data abort (`0xf4fffe…` / `0xfdfffe…`) | `KRW carrier selected: socket` |
| `kreadbuf` at kernel base | fails / faults | `0x100000cfeedfacf` (MH_MAGIC_64) |
| layout resolution | fails | `target: duo, va 42, tro=0x408 ast=0x424 ctid=0x4e0 guard=0x5f4` |
| self-test | fails | `KRW SELFTEST PASS … carrier=socket` |

The self-test, layout resolution and RemoteCall (`RC DUO PASS
function=remote-call pid=36`) all completed only after stripping.

## How to verify

- Set `LARA_WIDE_PRESERVE_TAG=1` and re-run: reads fail again with a
  non-canonical `far`. Unset it: reads succeed.
- A correct access pointer never has a top byte other than `0xff` on this
  kernel.

## Files changed

- `lara/kexploit/offsets_profile.m` — `lara_profile_wide_logical`,
  `lara_profile_note_raw_ptr`, new `lara_wide_preserve_tag_requested()`.

## Note on other targets

The override is scoped to wide-VA kernels (`lara_profile_is_wide_va()`), so
39-bit devices are unaffected. If a future wide-VA kernel genuinely tags
kernel pointers, run with `LARA_WIDE_PRESERVE_TAG=1` (or re-derive the
detection from positive tag evidence) rather than reverting this.
