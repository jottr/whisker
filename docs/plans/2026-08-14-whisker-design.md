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
- **Button source** — the two mice need two different mechanisms, which the
  probe settled:

  *MX Master 2S*: 0x1b04 divert, verified working. A diverted button never
  becomes a CGEvent; it arrives as an HID++ notification tagged with its
  device index, so identity is free and no event tap is involved at all.

  *G305*: **does not implement 0x1b04** — nothing to divert. Its buttons
  arrive as ordinary CGEvents, so a CGEventTap suppresses them and posts
  the bound action instead. Attribution comes from the event itself:
  `CGEventField(87)` carries the IOKit registry ID of the service that
  produced it. That ID is not the HID interface but a service below it, so
  whisker maps the whole registry subtree under each receiver's mouse
  interface and looks the sender up there. Verified: the G305 resolves to
  046d:c53f and the MX2S to 046d:c52b, and an MX2S press cannot fire a G305
  binding.

  This is identity, not inference. The discarded alternative assumed a
  `CGEvent` could be attributed by what it is *not* ("whatever is left at
  the tap must be the G305"), which breaks with a trackpad present, at
  startup, and during reconnect windows. Field 87 needs no permission
  beyond the Accessibility grant the tap already requires, which is why
  neither the Input Monitoring fallback nor 0x8110 button spy was built.

  Granularity is the receiver, not the paired device: a Unifying receiver
  hosting two configured mice cannot tell them apart this way, so whisker
  refuses to attribute events from it rather than guessing.
- **Dispatcher** — frontmost-app watcher (NSWorkspace) selects the active
  profile from the config; button events (from tap or HID++ stream) map to
  actions: synthetic key strokes, synthetic mouse buttons (with drag
  retyping so CAD orbit works), or shell commands.
- **Config** — `whisker.toml` (TOMLKit). File-watched; edits apply
  without restart. The future GUI is only an editor for this file.
- **LaunchAgent** — starts `whisker run` at login.

### Config

See `whisker.example.toml`. Button names are the ones `whisker probe`
prints (`back`, `forward`, `middle`, `gesture`), so there is one vocabulary
across the tool. An alias is bound to a device by name substring:

```toml
[mouse.mx2s]
match = "MX Master 2S"

[app."com.autodesk.fusion360".mx2s]
back = { button = "middle", mods = ["shift"] }  # orbit
forward = { button = "middle" }                 # pan
```

Device state (`dpi`, `smartshift`) joins the same sections in phase 3.

`key = "["` resolves against the *current* keyboard layout, including the
modifier a layout needs to produce the character — on German, "[" is
option-5, and the option comes along automatically.

## Permissions (TCC)

- HID++ report I/O on the vendor usage page needs **no** TCC grant —
  confirmed by `whisker probe`, which runs without a prompt. The IOHIDLib
  gate covers protected usages (GenericDesktop pointer/mouse/keyboard,
  Keyboard, Consumer, Digitizer); vendor page 0xff00 is not one. An open
  that fails is another client (G Hub / Options+) holding the interface,
  not a permission problem.
- The event tap and synthetic events need Accessibility (and possibly
  Input Monitoring).
- TCC grants bind to the code signature. Development builds are signed
  with a stable self-signed certificate so rebuilds keep their grants.
  Released builds carry a stable Developer ID signature; users grant once.

## Safety rules (from design review)

- **No persistent writes**: the allowlist is **(feature, function)** pairs
  enforced inside the request path, not a set of features. A whole feature
  is not a safe unit: 0x8100 exposes profile-flash writes
  (`writeSector`/`endWrite`) next to the volatile `setOnboardMode`.
  Allowed: 0x2201 set, 0x2110 set, 0x1b04 setCidReporting, 0x8100
  setOnboardMode. DFU (0x00d0) and every flash write are forbidden in code.
  A power cycle of the mouse recovers any allowed state.
- **Divert denylist**: the device decides what may be diverted — whisker
  takes any control whose 0x1b04 flags say `divertable` — except left
  (0x50) and right (0x51), which it refuses whatever the device claims. A
  mouse whose primary clicks stop working is one you cannot use to fix the
  config. The original rule was an allowlist of four known CIDs, which
  meant a mouse whisker had no table for offered four buttons at most;
  controls with no friendly name are addressable as `cid-00d7`, so a name
  table is cosmetic rather than load-bearing.
- **Un-divert on exit**: SIGTERM/SIGINT restore default divert, SmartShift
  and onboard mode, from a `DispatchSourceSignal` — a POSIX signal handler
  may not do runloop-pumped HID I/O, and `atexit` never runs on SIGKILL.
  Restoring onboard mode matters because host mode changes DPI ownership.
- **Non-seizing open** (`kIOHIDOptionsTypeNone`): whisker never takes
  exclusive control, so it cannot swallow HID traffic. It can still leave
  buttons dead: divert is device state that outlives the process, so a
  SIGKILL (or a panic) leaves diverted buttons emitting nothing until the
  mouse is powered off and on. That power cycle is the recovery, and it
  belongs in the README.
- **Loop guard**: synthetic events are stamped via `eventSourceUserData`;
  the tap passes stamped events through untouched.
- **Latch at button-down**: the action resolved at press is the one
  released, even if the frontmost app changes mid-drag.
- **Tap resilience**: `tapDisabledByTimeout/ByUserInput` restarts the tap;
  no blocking I/O inside the tap callback.
- **Request matching**: HID++ responses matched by device index + feature
  index + function|software ID, with per-request timeout. The software ID
  is deliberately unusual (0x0f): opens are non-seizing, so a running G Hub
  or Options+ talks to the same interface and we see its replies too.

## Phases

Each phase is independently useful; stopping after any of them leaves
nothing broken.

1. **Probe** — `whisker probe`: enumerate 0xff00 HID devices, resolve
   device indices, dump each mouse's feature table (id, type, version),
   verify 0x2201/0x2110/0x1b04/0x8100 support, list every 0x1b04 control
   with its divertable/persist flags, read 0x8100 onboard mode, record
   whether open+read worked without a TCC grant. Read-only.
   `whisker probe --divert-test` additionally diverts one allowlisted
   button per mouse, prints the notifications, and restores. **Done.**
2. **Divert + dispatch (MX2S)** — 0x1b04 divert, HID++ notification stream,
   TOML config, synthetic event posting. Per-app remapping with **no event
   tap**: the probe moved this ahead of the tap because it needs no
   identity mechanism and no Input Monitoring. **Done**, except drag
   retyping, which cannot be done without a tap and moves to phase 4.
   The frontmost app is read at button-down (`NSWorkspace`), which is both
   the latch rule and the reason no watcher is needed yet.
3. **Device state** — DPI and SmartShift per app, applied when the
   frontmost app changes, deferred while a diverted button is held, and
   restored on exit. `smartshift = "off"` is freewheel, `smartshift = <n>`
   is ratchet at threshold n (0x2110 setRatchetControlMode, mode 1 / 2).
   Writes are confined to a **(feature, function) allowlist** enforced at a
   single choke point; a call for anything else traps. **Done.**
4. **Tap + G305** — CGEventTap for buttons that cannot be diverted,
   attributed by the event's sender field, plus drag retyping, which only a
   tap can do. **Done.**
5. **Hardening** — LaunchAgent generated from `launchagent.plist.in` by
   `just install`, with launchd's own KeepAlive + ThrottleInterval as the
   restart backoff rather than anything in whisker. `just check` covers the
   selftest and lints the plist template; recovery notes and the
   stable-signature recipe are in the README. **Done.**

## Probe findings

What `whisker probe` established, so later phases stop guessing.

Hardware, both mice awake:

| | MX Master 2S (c52b, index 1) | G305 (c53f, index 1) |
|---|---|---|
| HID++ | 4.5 | 4.2 |
| 0x1b04 divert | v3, works | **absent** |
| 0x2110 SmartShift | v0: ratchet, threshold 16 | absent |
| 0x2201 DPI | v1: 1000, 200-4000 step 50 | v1: 1600, 200-12000 step 50 |
| 0x8100 onboard | absent | v0, mode 0x01 (onboard) |

- MX2S divertable controls: middle (0x52), back (0x53), forward (0x56),
  gesture (0xc3), smartshift (0xc4), plus an unnamed 0xd7. Left and right
  are not divertable, as expected.
- `--divert-test` on cid 0x53: set, read back set, 24 press/release
  notifications, restored. Divert is real and reversible.
- The G305 ignores 0x2201 writes in onboard mode, as expected: setting
  0x8100 host mode first makes them stick (verified 1600 -> 800 -> restored
  to onboard/1600). whisker only switches modes when it actually has a DPI
  to write.
- SmartShift's threshold survives a mode change, so restoring the mode
  alone is not a restore: whisker captures both bytes at attach and writes
  both back (verified freewheel/12 -> ratchet/20 -> freewheel/12).
- `CGEventField(87)` on a mouse-button event carries the registry ID of a
  service *beneath* the HID interface (4295193104 against the c53f
  interface's 4295193091), so matching it means walking each receiver's
  service subtree, not comparing device IDs.
- Suppressing a button-down at the CGEvent layer does not clear the
  physical button: macOS keeps emitting `otherMouseDragged` for it. Drag
  retyping therefore has to rewrite `otherMouseDragged` as well as
  `mouseMoved` — the first version only handled the latter and silently did
  nothing, which is exactly the CAD-orbit case the tool exists for.
- Opening the 0xff00 interface and doing SetReport / input reports raises no
  permission prompt. TCC question closed.
- macOS delivers input reports with the report ID as byte 0. The insert-if-
  missing heuristic in the callback can go once phase 2 starts.
- The Lightspeed receiver (c53f) has its G305 at device index 1 and answers
  HID++ 1.0 error 0x08 (unknown device) for indices 2-6. The Unifying
  receiver (c52b) answers 0x09 for every index it cannot reach.
- A paired but sleeping mouse answers 0x09 (resource error), not a timeout —
  cheap and reliable liveness signal, and the reason a probe run can look
  empty. Feature tables, control lists, onboard mode and the divert test all
  need the mice awake.

## Open questions

1. Two configured mice on one Unifying receiver cannot be told apart for
   undivertable buttons (see "Button source"). Only matters for a mouse
   without 0x1b04 sharing a receiver, which is not the current hardware.
2. Bluetooth path for the MX2S (0xff43) — support later, or require a
   Unifying receiver permanently?
3. Config GUI — answered, and the answer is no: see
   `docs/plans/2026-08-17-whisker-config-ui.md`. A GUI that saves the
   file destroys the comments that document it (TOMLKit round trips
   through toml++, which does not retain them), and the pains a GUI
   would solve — bundle IDs, validation errors, which buttons exist —
   are subcommands and two signals instead. The TOML file stays the
   interface, and nothing but the user's editor writes it.
