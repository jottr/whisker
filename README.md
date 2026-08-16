# Whisker

Per-application control of Logitech mice on macOS — without G Hub or
Options+.

Whisker is a single Swift binary and a single TOML config file. It remaps
extra mouse buttons per application and sets on-device features (DPI,
SmartShift scroll ratchet) over the Logitech HID++ 2.0 protocol.

## Why

Logitech splits its configuration software into two resident apps (G Hub
for gaming mice, Options+ for office mice). Both want broad permissions
and neither is pleasant to run. If you own one mouse from each line, you
need both. Whisker replaces the subset that matters:

- Different button behavior per frontmost app (CAD orbit on a thumb
  button in Fusion 360, tab switching in your terminal).
- Per-mouse mappings — the same button on two mice can do different
  things.
- Per-app DPI (G305) and scroll ratchet threshold or freewheel
  (MX Master 2S).

## Status

Phase 1: `whisker probe` reports what your hardware supports.

```sh
just check          # build + selftest
just probe          # read-only: devices, feature tables, buttons, onboard mode
just probe --divert-test   # volatile: divert one button per mouse, then restore
```

Both mice must be awake — a sleeping mouse answers "unreachable", so click a
button first. If `--divert-test` is killed before it restores, power the mouse
off and on; divert is volatile device state and a power cycle clears it.

See
[docs/plans/2026-08-14-whisker-design.md](docs/plans/2026-08-14-whisker-design.md)
for the architecture, safety rules, and the phased implementation plan.

Currently targeted hardware:

- Logitech G305 (Lightspeed receiver)
- Logitech MX Master 2S (Unifying receiver)

Other HID++ 2.0 mice will likely work for the generic parts; feature
support is discovered at runtime (`whisker probe`).

## Design principles

- No kernel or system extensions. Userland only: IOHIDManager for HID++
  report I/O, one CGEventTap for button remapping.
- No persistent writes to the mouse. Only volatile settings are touched;
  a power cycle restores stock behavior.
- Whisker dies safe: on exit it restores default button routing and
  ratchet state. Only a SIGKILL can skip that — and then powering the mouse
  off and on restores it, because everything whisker sets is volatile.
- The config file is the interface. Any future GUI just edits the TOML.
