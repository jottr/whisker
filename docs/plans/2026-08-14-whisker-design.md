# Whisker — design and implementation plan

Per-application control of Logitech mice on macOS, without Logitech's
G Hub / Options+ software. One Swift binary, one TOML config file.

## Problem

Logitech ships two heavyweight configuration apps (G Hub for gaming mice,
Options+ for office mice). Both demand broad permissions, run resident
agents, and cannot coexist cleanly. A user with a G305 and an MX Master 2S
needs both. Whisker replaces the useful subset: per-app button remapping
and on-device feature control (DPI, scroll ratchet), driven from a text
file.

## Target hardware

| Mouse | Connection | On-device features |
|---|---|---|
| Logitech G305 | Lightspeed USB receiver (046d:c53f) | DPI (HID++ 0x2201, onboard profiles 0x8100) |
| Logitech MX Master 2S | Unifying receiver (046d:c52b) | SmartShift ratchet (0x2110), button divert (0x1b04), DPI (0x2201) |

Precondition: the MX Master 2S is paired to a Unifying receiver. The
Bluetooth HID++ path (0xff43 reports) is unverified and out of scope for
now.

## Requirements

1. **Per-app remap** — extra mouse buttons (middle, thumb back/forward)
   perform different actions depending on the frontmost application.
2. **Per-mouse identity** — the same physical button on different mice can
   do different things.
3. **On-device feature control** — set DPI (G305) and SmartShift ratchet
   threshold / freewheel (MX2S) per application.
4. **Minimal footprint** — one binary, one config file, one LaunchAgent.
   No kernel/system extensions, no resident third-party suites.
5. **Shareable** — no dependency on the author's personal stack
   (Hammerspoon, dotfiles). Standalone repo, standalone tool.

## Architecture

One Swift binary (`whisker`), built with SwiftPM. Components:

- **HID++ engine** — opens the receivers' vendor HID interface
  (usage page 0xff00) via IOHIDManager. Speaks HID++ 2.0: feature
  discovery (0x0000/0x0001), device enumeration (0x0003/0x0005), DPI
  (0x2201), SmartShift (0x2110), button divert (0x1b04), onboard-profile
  host mode (0x8100). Handles 0x41 reconnect notifications by re-applying
  state.
- **Event tap** — one CGEventTap on `otherMouse*` events for buttons the
  HID++ layer cannot divert (the G305's). Diverted MX2S buttons arrive as
  HID++ notifications instead — they never become CGEvents, so every
  remaining tap event is attributable to the G305 by elimination. This is
  how per-mouse identity works without driver-level hooks.
- **Dispatcher** — frontmost-app watcher (NSWorkspace) selects the active
  profile from the config; button events (from tap or HID++ stream) map to
  actions: synthetic key strokes, synthetic mouse buttons (with drag
  retyping so CAD orbit works), or shell commands.
- **Config** — `whisker.toml` (TOMLKit). File-watched; edits apply
  without restart. The future GUI is only an editor for this file.
- **LaunchAgent** — starts `whisker run` at login.

### Config sketch

```toml
[defaults.mx2s]
smartshift = 12          # ratchet threshold; "off" = freewheel

[defaults.g305]
dpi = 1600

[app."com.autodesk.fusion360".mx2s]
thumb-back = { button = "middle", mods = ["shift"] }  # orbit
thumb-forward = { button = "middle" }                  # pan

[app."com.mitchellh.ghostty".mx2s]
thumb-back = { key = "[", mods = ["cmd", "shift"] }
thumb-forward = { key = "]", mods = ["cmd", "shift"] }

[app."com.autodesk.fusion360".g305]
dpi = 800
```

## Permissions (TCC)

- HID++ report I/O on the vendor usage page may need no TCC grant at all;
  the `--probe` milestone records the answer.
- The event tap and synthetic events need Accessibility (and possibly
  Input Monitoring).
- TCC grants bind to the code signature. Development builds are signed
  with a stable self-signed certificate so rebuilds keep their grants.
  Released builds carry a stable Developer ID signature; users grant once.

## Safety rules (from design review)

- **No persistent writes**: only volatile-RAM HID++ features are
  allowlisted (0x2201, 0x2110, 0x1b04, 0x8100 mode set). DFU (0x00d0) and
  profile-flash writes are forbidden in code. A power cycle of the mouse
  recovers any state; bricking is not possible.
- **Divert allowlist**: only known button CIDs (0x52, 0x53, 0x56, 0xc3)
  may be diverted.
- **Un-divert on exit**: SIGTERM/SIGINT/atexit restores default divert and
  SmartShift state. A dead whisker leaves stock mouse behavior.
- **Non-seizing open** (`kIOHIDOptionsTypeNone`): whisker can never take
  exclusive control of the mouse; a crash cannot eat clicks.
- **Loop guard**: synthetic events are stamped via `eventSourceUserData`;
  the tap passes stamped events through untouched.
- **Latch at button-down**: the action resolved at press is the one
  released, even if the frontmost app changes mid-drag.
- **Tap resilience**: `tapDisabledByTimeout/ByUserInput` restarts the tap;
  no blocking I/O inside the tap callback.
- **Request matching**: HID++ responses matched by device index + feature
  index + software ID, with per-request timeout.

## Phases

Each phase is independently useful; stopping after any of them leaves
nothing broken.

1. **Probe** — `whisker probe`: enumerate 0xff00 HID devices, resolve
   device indices, dump each mouse's feature table, verify
   0x2201/0x2110/0x1b04 support, record whether open+read worked without
   a TCC grant. Read-only; no writes to any device.
2. **Tap + dispatch** — CGEventTap, app watcher, TOML config, synthetic
   event posting with drag retyping. Per-app remapping of G305 buttons
   works end to end.
3. **Device state** — DPI and SmartShift commands; per-app application via
   the watcher; write queue (flush only while no button is held);
   reconnect re-apply.
4. **MX2S divert** — 0x1b04 diversion, HID++ event stream into the
   dispatcher. Completes per-mouse identity.
5. **Hardening** — LaunchAgent, backoff restart, probe assertions as a
   `just check`, README recovery notes, signing recipe.

## Open questions

1. Bluetooth path for the MX2S (0xff43) — support later, or require a
   Unifying receiver permanently?
2. Config GUI — deferred; the TOML file is the interface for now.
