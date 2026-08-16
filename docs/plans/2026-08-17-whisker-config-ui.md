# Whisker — config UI: the terminal, and four print statements

Follow-up to `docs/plans/2026-08-14-whisker-design.md`, open question 3
("Config GUI — deferred; the TOML file is the interface for now").

## Context

The tool works. Five phases are done and both mice behave. What is left
is the part a design doc never covers: finding out *why nothing
happened*.

Three things a user with `~/.config/whisker/whisker.toml` cannot do
today:

1. **Find a bundle identifier.** `whisker.example.toml:27` documents it
   as `osascript -e 'id of app "Safari"'`. This is the one value nobody
   can type from memory.
2. **See a validation error at the moment of editing.** Every problem
   `parseConfig` finds goes into `Config.problems`, is printed by
   `report()` (Run.swift:377), and lands in `~/Library/Logs/whisker.log`
   1.5–3 s later, where nobody looks. Worse, `reloadIfChanged` keeps the
   *old* config when a reload throws (Run.swift:356-358): after a syntax
   error the daemon keeps working with stale bindings and the only
   evidence is one line in that log. That is the strongest argument for
   a subcommand.
3. **Know which buttons this mouse actually has and whether they took.**
   `divertConfigured` (Run.swift:200-229) already prints "`<button>`
   cannot be diverted on this mouse" and "is not on the divert
   allowlist" — same log, same silence.

Two of those three are *already implemented and printing to the wrong
place*. That is the whole finding.

### The objection, confronted

Four proposals were written for a GUI (a menu bar item, a transient
SwiftUI window, a two-press binder, and no GUI at all). Both reviews
picked "no GUI", and the strongest argument came from the three GUI
proposals themselves — each nominated a non-GUI subset as its own
highest-value part:

- the menu bar proposal: "the single highest-value thing in this entire
  design is turning the frontmost app into a bundle identifier, which is
  five lines… ship that and live with it for a month before writing the
  other 400 lines."
- the window proposal: its read-only pane "is worth building even if the
  editor is later deleted" — that pane is `probe` output in a window.
- the two-press binder: its learn mode "is useful with no GUI at all" at
  ~45 lines.

Three separate advocates for a window each identified the print
statement inside it as the valuable part. (The frontmost-app line was
five lines *because an NSStatusItem is never frontmost*. Dropping the
window drops that property; see `whisker apps` below, where the feature
is rebuilt without it.)

The measured facts that close it:

- **A saving GUI destroys the file.** TOMLKit (toml++, already a
  dependency) was tested against this repo's own config: parse
  `# comment` + `match = "MX Master 2S"`, change one value, serialise,
  and you get `[mouse.mx2s]\nmatch = 'MX Master 3'` — every comment
  gone, quoting rewritten. `whisker.example.toml` is 46 lines of which
  roughly half are comments. It *is* the manual. The alternative,
  line-preserving text surgery over TOML, is more work than the UI it
  serves.
- **Scale.** 1,644 lines of Swift across 6 files, one user, two mice, a
  46-line config. The GUI proposals cost 4–8 days and 400–500 lines, a
  20–27% codebase increase.
- **The transport is provisional.** Every "show live device state"
  design leans on `HIDPPInterface.request`, whose own comment at
  HIDPP.swift:113 reads "synchronous request/response — one in flight,
  runloop-pumped. Phase 2+ needs a real queue so the notification stream
  isn't dropped", with `inbox.removeAll()` at line 119 confirming a
  press landing mid-request is dropped today. Do not build a UI that
  issues reads the CLI never did on top of that.
- **Signing is broken first.** `justfile:8` defaults
  `WHISKER_SIGN_IDENTITY` to `-`, and this machine has zero codesigning
  identities, so the designated requirement is a bare cdhash. TCC keys
  on that cdhash, which is stable across rebuilds of unchanged sources —
  so it is every `just install` *whose binary changed* that revokes the
  Accessibility grant, which during development is most of them. Still a
  worse bug than anything a window would fix, and a window would fire it
  more often.

So the objection is accepted, and the work is scoped down accordingly:
**no window is built.** What follows is the same problem solved with
subcommands and two signals, inside the binary that already exists.

## Decision

The config UI is `whisker check`, `whisker apps`, paste-ready `probe`
output, and two signal handlers in the running daemon. No new file, no
new target, no new dependency, no `.app` bundle, no second process, no
TCC grant, no writer of `whisker.toml` other than the user's editor.

Rejected, one line each:

- **`whisker run --menu` (NSStatusItem in the daemon)** — puts a SwiftUI
  view hierarchy inside the process whose job is keeping physical
  buttons alive; a force-unwrap in a popover becomes a hardware outage,
  and it gates on an unverified spike (does an NSStatusItem appear for
  an unbundled binary launched by launchd?).
- **`whisker config` (transient SwiftUI window, splice writes)** — two
  of three panes are existing CLI output with a window around them, and
  the write path is a hand-rolled line scanner over a format whose real
  parser is in the same binary.
- **`whisker gui` (two-press binder)** — the learn-mode kernel is
  correct and is kept; the window around it greps prose out of a log
  file for IPC.
- **`whisker edit`** — needs `whisker.example.toml` at a path an
  installed binary does not have, and `$EDITOR "$config" && whisker
  check` is a justfile recipe.
- **A live hardware cross-check inside `check`** — opening a second
  HID++ client races the daemon's synchronous `request()`, made worse by
  `HIDPP.softwareID` being a static `0x0f` used for both encode and
  match (HIDPP.swift:13, :47, :58), so a second whisker-derived client's
  replies get consumed by the daemon's in-flight request. The daemon
  knows the answer already; ask it (phase 4).

## What it looks like

### `whisker check [--config <path>]`

```
$ whisker check
config: [app."com.apple.Safari".mx2s].back: no key "«" on the current
        keyboard layout (named keys: delete, down, end, enter, esc,
        escape, f1…f12, forward-delete, home, left, pagedown, pageup,
        return, right, space, tab, up — or any single character this
        layout types)
config: [defaults.mx2x] has no matching [mouse.mx2x] section
config: unknown top-level table [apps]; whisker reads mouse, defaults, app
config: [mouse.mx2s] and [mouse.master] can both match one device
config: left is not divertable on any mouse; whisker only diverts
        back, forward, gesture, middle
config: gesture is bound under [app."com.apple.Safari"] and nowhere in
        [defaults.mx2s], so it is diverted everywhere and does nothing
        in every other app
$ echo $?
1
```

Clean config prints nothing and exits 0. The dispatch entry at
main.swift:483-494 is the same shape as `run`'s, including its
do/catch — a `try!` here would trap on exactly the input the subcommand
exists to diagnose:

```swift
case "check":
    let flag = args.firstIndex(of: "--config").map { $0 + 1 } ?? args.count
    let path = flag < args.count ? args[flag] : defaultConfigPath()
    do {
        let config = try loadConfig(path)
        report(config.problems)
        exit(config.problems.isEmpty ? 0 : 1)
    } catch {
        print("config: \(path): \(describe(error))")
        exit(1)
    }
```

**`describe` is the single largest win in phase 2 and it is three
lines.** Both existing error sites use `error.localizedDescription`,
which on a `TOMLParseError` yields `The operation couldn't be completed.
(TOMLKit.TOMLParseError error 1.)` — no line, no column, no message.
TOMLKit carries all of it and throws it away (`TOMLParseError.swift:50-65`:
`description`, plus `source: TOMLSourceRegion` with line/column, both
surfaced by `debugDescription`):

```swift
// Config.swift, beside loadConfig. Used by check, run() (Run.swift:386)
// and reloadIfChanged (Run.swift:357) — all three print the same nothing today.
func describe(_ error: Error) -> String {
    error is TOMLParseError ? String(reflecting: error) : error.localizedDescription
}
```

Everything else is new entries in `Config.problems`, added at the end of
`parseConfig` (Config.swift:218) — which means **the daemon reports them
too**, on the same channel, with no extra code. The new cross-checks,
all pure functions of the parsed config:

| Check | Today |
|---|---|
| top-level table is one of `mouse`, `defaults`, `app` | silent; `[apps.…]` or `[default.…]` does nothing at all |
| every `defaults.<alias>` / `app."…".<alias>` has a `[mouse.<alias>]` | silent; parsed, stored, never consulted |
| no two `match` strings where one contains the other (case-insensitive) | silent; longest wins after phase 1, but the intent is still ambiguous |
| every named button is in `divertAllowlist` (`cidsByName`, Config.swift:143 ∩ main.swift:27) | runtime-only, needs hardware present |
| a button bound in some `[app.…]`, with no `nativeFallback`, **and not bound in `[defaults.<alias>]`** | silent, and actively hidden by per-app config |

The last one is the footgun a GUI would have made worse, and all three
clauses are load-bearing. `Config.buttons(alias:)` (Config.swift:176)
unions button names across *every* app section, and `divertConfigured`
diverts that union globally; `nativeFallback` (Run.swift:364-371)
returns nil for `0xc3`. So `gesture` bound under one app is dead in every
other app — *unless* `[defaults.<alias>]` also binds it, which is
precisely the correct configuration and is exactly what
`whisker.example.toml:22` does. Drop the third clause and the example
config fails its own regression test.

Two more parser-local fixes, both one line, both in `parseAction`
(Config.swift:259-289):

- When a `key` is not found, append the legal vocabulary to the error
  (Config.swift:272). It lives in the parser, so it cannot go stale, and
  it is the entire reason a shortcut recorder was proposed.
- When `keyCodesByCharacter` is **empty** — `TISCopyCurrentASCIIC…`
  (Config.swift:88) returns nil outside a GUI session, and the map is
  then `[:]` — report that *once*, as a `Config.layoutUnavailable` flag
  rather than as a per-binding problem. Otherwise `check` over SSH or in
  CI reports "no key" for all four character bindings in the example
  config and `just check` fails on a machine with no window server.
  `run()` prints the flag as a warning (there it means every character
  binding will silently die); `check` prints it and still exits 0,
  because it is a fact about the session, not about the file.

### `whisker apps [<substring>]`

**It does not use `frontmostApplication`.** A CLI process is not the
frontmost app — the terminal you typed into is, when there is a GUI
session at all. Measured off-session it returns
`com.apple.loginwindow`. `whisker apps` in Ghostty would print
`[app."com.mitchellh.ghostty".mx2s]`, which is already in
`whisker.example.toml:33`. The five-line version only worked inside a
menu bar item.

What is left when the timing trick is removed is a name → bundle-id
lookup, which needs no timing at all:

```
$ whisker apps
com.apple.Safari  # Safari
com.apple.finder  # Finder
com.mitchellh.ghostty  # Ghostty
…

$ whisker apps safari
[app."com.apple.Safari".g305]  # Safari
[app."com.apple.Safari".mx2s]  # Safari
```

Bare: every running app with `activationPolicy == .regular`, sorted by
name, one line each — no mice multiplier, so thirty apps is thirty
lines. With a substring (matched against both name and identifier): the
paste-ready section headers, one per configured mouse alias. Aliases
come from `loadConfig` (`config.mice.keys.sorted()`); if the config is
missing or throws, print `.<alias>` as a placeholder and carry on —
`apps` must work before there is a config.

`NSWorkspace.shared.runningApplications` measures at 3 ms. It lives in
Config.swift, which already imports AppKit; main.swift does not (its
imports are CoreGraphics, Foundation, IOKit.hid) and does not need to.
~16 lines.

This is strictly better than `osascript -e 'id of app "Safari"'` on the
two counts that matter: it finds apps whose exact name you do not know,
and it emits the header rather than the identifier.

### `whisker probe` — prose to stderr, TOML to stdout

`probe >> whisker.toml` cannot work today and the draft was wrong to
claim it: probe's output is overwhelmingly non-TOML with no `#`
(main.swift:58, :116, :137 and ~27 others), so appending it is an
immediate parse failure. Prefixing thirty prints with `# ` makes the
output a comment block nobody reads; a `--toml` flag needs the same
thirty sites wrapped in a conditional.

One mechanical change instead — probe's prose goes to stderr, and
stdout carries only TOML:

```swift
/// Probe's prose is for a human at a terminal; stdout is for the config file.
/// Both land on a tty, so `whisker probe` looks unchanged, and
/// `whisker probe >> ~/.config/whisker/whisker.toml` appends only stanzas.
func note(_ line: String) { FileHandle.standardError.write(Data((line + "\n").utf8)) }
```

`s/print(/note(/` across `probe`, `probeDevice`, `printControls`,
`printDPI`, `printSmartShift`, `printOnboardMode` and `divertTestRun`.
Then the two new blocks are the only `print` calls left in probe:

```
MX Master 2S  (device 1, HID++ 4.5)          ← stderr
  …existing feature and control output…      ← stderr

[mouse.mxmaster2s]                            ← stdout
match = "MX Master 2S"
```

The alias is the device name lowercased with non-alphanumerics
stripped; it is a suggestion, not a decision. Two identical mice would
produce two `[mouse.mxmaster2s]` tables, which is a hard TOML error, so
probe keeps a `Set` of aliases emitted this run and appends the device
index to a repeat (`mxmaster2s2`).

`probe --divert-test` prints a **commented** binding skeleton for each
cid it sees pressed, once per cid:

```
# back = { key = "x" }
```

Commented and with a real key, because `back = { key = "" }` does not
parse — `namedKeys[""]` is nil and `keyCodesByCharacter` can never
contain `""` (Config.swift:111 guards `length > 0`) — and because a
skeleton pasted unedited should do nothing, not something.

`--divert-test` is also the only part of probe that **writes**: it calls
`divert()` (main.swift:279) and `restoreDiverts()` (main.swift:319),
which turns off `setCidReporting` for cids the running daemon is relying
on, killing those buttons until the next reload. That is a second writer
of device state and it is far likelier than the `just run`-alongside-
launchd case. Phase 1's lock makes `--divert-test` refuse to run while
the daemon holds it. Read-only probe stays unguarded: it is the
pre-existing situation, its worst case is one dropped reply printed as
"unreadable", and it is the tool for a mouse the daemon does not manage.

Six print statements plus a `sed`. This is the discovery surface Solaar
(`solaar show`) and Karabiner (EventViewer) both settled on: read-only,
speaking the config's vocabulary.

### `just status` / `just learn`

Two signal handlers in the running daemon (phases 4 and 5) and two
justfile recipes. See "Device data" and "Learn mode".

## Config round trip

There is none, by construction. **Nothing in this plan opens
`whisker.toml` for writing.**

- `check` reads it through `loadConfig` and prints.
- `apps` reads it for the alias list and prints.
- `probe` never touches it.
- The user's editor writes it, which bumps mtime, which the daemon's
  3-second poll picks up (Run.swift:344-359) exactly as it does today.

Comments, key order, quoting, and unknown keys are preserved perfectly
because no program rewrites the file. `whisker.example.toml` keeps
working as the manual. Atomic writes, debouncing, symlink-preserving
in-place saves, and mtime thrash are all non-problems.

The generated fragments (`probe`'s `[mouse.…]` block, `apps`' headers)
go to stdout for the user to paste — Rectangle's import/export
discipline at zero implementation cost.

Cooperating with the daemon's reload needs one fix, unrelated to any of
this and true today:

```swift
// Run.swift:373
func modified(_ path: String) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
}
```

`attributesOfItem` does not traverse a symlink in the **final** path
component, though it does resolve intermediate ones. Measured:

```
                        before touch   after touch on the target
file-symlink raw:         23:34:26       23:34:26   ← stale: the bug
file-symlink resolved:    23:34:26       23:34:28
dir-symlink raw:          23:34:26       23:34:28   ← already correct
dir-symlink resolved:     23:34:26       23:34:28
```

So a dotfiles-symlinked `~/.config/whisker/whisker.toml` **never
reloads** — edits are silently ignored until the daemon restarts (this
is Karabiner #597, already present in whisker) — while a symlinked
*parent directory* works today. Fix: stat
`URL(fileURLWithPath: path).resolvingSymlinksInPath().path`, resolved
per poll so a re-pointed link is picked up. Correct for both layouts,
one line, one extra syscall every 3 s.

## Device data

The UI learns what mice and buttons exist from the process that already
knows: the daemon. It never opens a second HID++ client.

- **Before the daemon runs, or for a mouse whisker does not manage:**
  `whisker probe`. Read-only, no TCC grant, prints the device name (the
  string `match` tests against), the feature table, and every 0x1b04
  control with its divertable/persistable flags. Already exists.
- **While the daemon runs:** `SIGUSR1`. The handler prints what
  `Runner` is holding in memory — no device I/O at all:

```
$ just status
--- whisker status 2026-08-16 21:04:11
whisker: /Users/jottr/.config/whisker/whisker.toml
frontmost: com.apple.Safari
MX Master 2S → mx2s (device 1): diverted back, forward, gesture
              dpi 1000, smartshift off  (baseline: dpi 1000, ratchet 16)
G305 → g305 (device 1): no 0x1b04, buttons via the event tap
              dpi 800  (baseline: dpi 1600)
accessibility: granted   tap: running
```

With no mice attached, the two mouse blocks are replaced by
`no mice attached`. The block is variable-length, which is why it opens
with a sentinel line rather than being read with `tail -n`:

```make
status:
    #!/usr/bin/env bash
    set -euo pipefail
    launchctl kill USR1 "gui/$(id -u)/{{label}}" || { echo "whisker is not running"; exit 1; }
    sleep 0.3   # the signal is async and stdout is line-buffered into the log
    awk '/^--- whisker status/{buf=""} {buf = buf $0 ORS} END{printf "%s", buf}' "{{log}}"
```

`awk` prints from the *last* sentinel to EOF, so the block length does
not matter; the `launchctl kill` exit status stops the recipe from
showing a dead process's stale block (`run()` exits 1 when no receiver
is found, Run.swift:392-395, so "installed" and "running" are different
things). The label is already in `justfile:1`, so there is no pid to
track.

**On the symmetry with the rejected proposal:** the two-press binder was
rejected for greping prose out of a log as *IPC* — a program parsing
another program's English as a control channel, on a schedule, and
acting on it. Here the log is an output channel, the trigger is a human
typing `just status`, and the parser is that human; `awk` only finds
where to start reading. The rule this preserves is that no whisker
process ever reads whisker's own prose to decide anything.

This is the answer to "did my save take effect", which `check` cannot
give — `check` proves the config is valid, `SIGUSR1` proves the daemon
applied it. It also removes the only reason anyone wanted a second HID++
reader.

Implementation: a third `DispatchSourceSignal`, created inside
`Runner.loop()` where `mice` is in scope, and preceded by
**`signal(SIGUSR1, SIG_IGN)`**. `DispatchSourceSignal` does not change a
signal's disposition, which is why `restoreOnSignal()` already ignores
SIGINT and SIGTERM first (Device.swift:147-148). `SIGUSR1`'s default
action is *terminate*: without that one line the first `just status`
kills the daemon, `KeepAlive` + `ThrottleInterval 10` leave the mouse
dead for ten seconds, and every divert stays set on the device because
the exit skips `restoreAll()`. Asking what the daemon is doing must not
make your mouse buttons stop working, and the line that enforces that is
`SIG_IGN`. ~12 lines, all `print`.

## Learn mode

Kept from the two-press-binder proposal, without the window, because it
is the one capability that genuinely cannot live outside the daemon.

An undiverted `gesture` (cid 0xc3) emits **nothing** over standard HID.
No NSEvent monitor, no CGEventTap, and no second HID++ reader can ever
observe it. Only the process already holding the 0x1b04 divert can. So
the sensor goes in the daemon.

`SIGUSR2` arms it (`signal(SIGUSR2, SIG_IGN)` first, same as above).

```
$ just learn
learn armed (10s) — press a button
learn mx2s gesture
learn off
```

Behaviour:

1. On arm, for every attached mouse with 0x1b04: divert each cid in
   `divertAllowlist` ∩ divertable that is not already diverted,
   recording exactly those targets in `learnAdded`. Set
   `learnUntil = Date() + 10`.
   **Arming issues no reads.** `controls()` (main.swift:231-243) is
   `1 + N` synchronous round trips of up to 0.4 s each, every one of
   which starts with `inbox.removeAll()` (HIDPP.swift:119) — arming that
   way would discard presses *and releases* while the user's hand is on
   the mouse, and a discarded release leaves an entry in `mouse.latched`
   that never fires: a stuck synthetic key. That is the same hazard the
   live cross-check in `check` was rejected for. `divertConfigured`
   already calls `controls()` at attach (Run.swift:208) and throws the
   result away; store it on `Mouse` (`var controls: [Control] = []`) and
   arming is `setCidReporting` writes only.
2. `press()` (Run.swift:327) short-circuits while armed: print
   `learn <alias> <button>` and post nothing.
3. **One-shot.** First press or 10 seconds, whichever comes first. The
   expiry is a check in the existing tick loop, owned by the daemon —
   never by whatever sent the signal. A mode that deliberately kills
   your mouse buttons must not be able to outlive its caller.
4. On end: `setDivert(target, on: false)` for exactly the entries in
   `learnAdded`, remove them from the global `diverted` array
   (Device.swift:46) leaving config-driven diverts alone, print
   `learn off`.
5. A config reload disarms it. `reloadIfChanged` calls `restoreAll()`,
   which un-diverts everything and empties `diverted`; `learnAdded` and
   `learnUntil` would survive that and then un-divert against a rebuilt
   `mice` array while `press()` kept swallowing. `learnUntil = nil;
   learnAdded.removeAll()` in the reload path. An editor autosave inside
   a ten-second window is not hypothetical.

The bookkeeping in steps 1 and 4 needs a comparison `DivertTarget` does
not have (Device.swift:36-41 holds a class reference, so it is not
`Equatable` for free). Put it in the type, not in the caller, and make
`divert()` idempotent while there — that is one predicate serving both
"already diverted?" and "remove exactly this":

```swift
extension DivertTarget: Equatable {
    static func == (a: DivertTarget, b: DivertTarget) -> Bool {
        a.iface === b.iface && a.index == b.index && a.feature == b.feature && a.cid == b.cid
    }
}
// Device.swift:53 — divert() appends unconditionally today.
func divert(_ target: DivertTarget) throws {
    guard !diverted.contains(target) else { return }
    try setDivert(target, on: true)
    diverted.append(target)
}
```

The tap path (G305) needs `case swallow` in `Action` (Config.swift:10)
whose `press()` returns a non-nil no-op closure — non-nil is precisely
what makes `EventTap` suppress (Tap.swift:69-76). While armed, the
`decide` closure in Run.swift:77-89 prints and returns `.swallow`.
`gesture` is unreachable on a tap-only mouse no matter what, and
`tapButtonNames` (Tap.swift:5) knows only middle/back/forward — the
handler says so rather than pretending.

Adding `.swallow` also fixes a live bug found while pricing this.
Tap.swift:70 does `latched[button] = action.press()`, and
`Action.run.press()` returns nil (Config.swift:28). Assigning nil to a
Swift dictionary subscript *removes* the key, so the button-down is
swallowed at line 71 and the matching button-up passes through at line
74 — a `run` binding on the G305 leaks a release event. Make `.run`
return `{}` instead of nil, same as `.swallow`. Harmless on the HID++
path (Run.swift:335, :339). This ships in phase 1, not phase 5.

Together with `probe --divert-test`'s skeleton line, that is binding
discovery end to end: `just learn`, press the button, read the name,
paste the skeleton, fill in the key, save. `learn` strictly beats
`--divert-test` because it works on buttons the config has never
mentioned, it does not write device state behind the daemon's back, and
it is the only thing that works at all on a mouse with no 0x1b04.

~45 lines. It ships last, after the cheap things have been lived with.

## Permissions and packaging

Nothing changes. That is the point.

- No `.app` bundle, so no second TCC subject. The identical binary
  reports `AXIsProcessTrusted() == true` from the granted path and
  `false` when launched from a bundle — a bundle is a second entry the
  user has to find in System Settings, bought for nothing here.
- `check`, `apps` and `probe` need no grant: TOML parsing, NSWorkspace,
  and HID++ on vendor page 0xff00 are all ungated (design doc,
  "Permissions (TCC)").
- `SIGUSR1`/`SIGUSR2` are same-uid `launchctl kill`. No permission.
- The event tap and synthetic event posting stay exactly where they are,
  in the daemon that already holds Accessibility. **The rule to enforce
  in review: if any of this work wants a permission, it is in the wrong
  process.**
- Install is unchanged — one binary at `~/.local/bin/whisker`, one
  LaunchAgent, `just install`.

### One writer, enforced

Open question 4 in the draft is promoted to phase 1, because
`probe --divert-test` turned it from hypothetical into routine. Two
processes writing device state corrupt the baseline captured at
Run.swift:174-198, so exit restores the wrong DPI and SmartShift:

```swift
/// Held for the process's lifetime; the fd is deliberately never closed.
/// Path is derived from defaultConfigPath()'s directory even when --config
/// points elsewhere — the thing being guarded is the device, not the file.
func claimDeviceLock() -> Bool {
    let fd = open(lockPath, O_CREAT | O_RDWR, 0o644)
    return fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0
}
```

`run` and `probe --divert-test` both claim it and exit 1 with
`another whisker is writing device state (launchctl bootout
gui/$UID/io.github.jottr.whisker to stop it)` when they cannot. Read-only
`probe` does not claim it. Five lines, stdlib only, and it closes both
the `just run`-alongside-launchd case and the `--divert-test` case.

### Signing (phase 0, documentation)

`justfile:8` defaults `WHISKER_SIGN_IDENTITY` to `-` and this machine has
zero codesigning identities (`security find-identity -v -p codesigning` →
"0 valid identities found"), so the designated requirement is a bare
`cdhash` and the Accessibility grant is revoked on every install whose
binary changed. The README already gestures at a stable signature; make
it a concrete recipe for a free self-signed Keychain code-signing
certificate and set `WHISKER_SIGN_IDENTITY` to it.

This is documentation plus a manual user action, so it is **not** part of
phase 1's diff — it is the one piece here that cannot be shipped by
merging code. And the claim that matters is still unverified: that a
self-signed Keychain cert produces a designated requirement of the form
`identifier "whisker" and certificate leaf = H"…"` that TCC accepts
across rebuilds. Verify that before writing the recipe, not after (open
question 4).

## Phases

Numbered fresh; the design doc's phases 1-5 are done. Each is
independently useful and leaves nothing broken.

0. **Signing recipe** — README, not code. Verify the DR is stable across
   two rebuilds before documenting it. Prerequisite for anything that
   ever wants a grant, independent of everything below.

1. **Fixes** — no new surface, six things that are wrong today, one
   diff. Symlink-blind `modified()` (Run.swift:373). Nondeterministic
   alias resolution: `config.mice.first(where:)` over a Dictionary
   (Run.swift:148) picks arbitrarily when two `match` strings hit one
   device — pick the **longest** `match`, alias name as tiebreak
   (`sorted { $0.value.count == $1.value.count ? $0.key < $1.key :
   $0.value.count > $1.value.count }`), which is both deterministic and
   the specific one, so phase 2's ambiguity report becomes advice rather
   than the only defence. The tap's dropped release for `.run`
   (Tap.swift:70). `DivertTarget: Equatable` and an idempotent
   `divert()`. `describe(_:)` at Run.swift:357 and :386. The `flock`
   guard. Half a day.

2. **`whisker check`** — the cross-checks land in `parseConfig`, so the
   daemon logs them too; the subcommand is a dispatch case with a
   do/catch and an exit code. Plus the key vocabulary and the
   layout-unavailable flag in `parseAction`. Purely offline: no device
   is opened. Half a day.

3. **`whisker apps` and paste-ready `probe`** — the one fact a human
   cannot type, and discovery that speaks TOML. `note()` and the
   `print` → `note` sweep. Half a day.

4. **`SIGUSR1` status** — `SIG_IGN`, then the daemon prints what it is
   holding. `just status`. Closes the "is it actually applied" gap
   without a second HID++ client. Half a day.

5. **`SIGUSR2` learn** — arm from cached controls, one-shot, 10-second
   expiry, disarm on reload, un-divert exactly what was added.
   `Action.swallow` for the tap path. `just learn`. One day.

**Then stop and use it.** Phases 1-4 are two days and cover the three
named pains. Phase 5 is worth building only if binding new buttons is
still annoying after living with phases 1-4.

The trigger to reopen the window question, stated so it can be
falsified: a third mouse arrives, *or* the schema grows past what
`check` can explain in one screen of text, *or* tailing the log becomes
the routine way you find out something failed. Not "a GUI would be nice
to have built". Everything here is reusable as a GUI's backend — a GUI
would have needed `check` regardless. The reverse is not true, which is
the whole argument for this order.

## Verification

Phase 1, on hardware:

- Symlink: `ln -s ~/dotfiles/whisker.toml ~/.config/whisker/whisker.toml`,
  edit the target, confirm `config reloaded` appears within 3 s. The
  parent-directory case already works (measured above); keep it as a
  regression, not as the risk.
- Alias order: two `[mouse.*]` sections, `match = "MX Master"` and
  `match = "MX Master 2S"`; the longer one must win, ten restarts
  running.
- Tap release: bind `middle = { run = "true" }` for the G305 under one
  app, click it, confirm no stray middle-click reaches the app.
- Lock: with the LaunchAgent running, `whisker probe --divert-test` must
  refuse and exit 1, and every diverted button must still work
  afterwards. Plain `whisker probe` must still print.

Phase 2, no hardware needed:

- Add to `selftest()` (main.swift:390) one assert per new cross-check,
  feeding literal config strings through `parseConfig` and asserting the
  problem count and text. The existing selftest already uses
  `precondition` on hardcoded configs; same pattern. Include the
  three-clause footgun check both ways: `gesture` in an app section with
  a matching `[defaults]` binding must produce **no** problem.
- `whisker check` on `whisker.example.toml` must print nothing and exit
  0 — over SSH as well as in a GUI session, which is what the
  layout-unavailable flag buys. Wire it into `just check` next to the
  plist lint; it makes the example file a regression test for the parser.
- `whisker check` on a file with a TOML syntax error must exit 1 and
  print a line and column, not crash and not
  `The operation couldn't be completed.`
- `whisker check --config /nonexistent` exits 1 with the file error.

Phase 3:

- `selftest` asserts that a generated `[mouse.<alias>]` block and a
  generated `[app."…".<alias>]` header both survive `parseConfig` with
  no new problems, and that the `--divert-test` skeleton line parses
  (as a comment). The paste path is the only place these strings are
  consumed, so they have to parse by construction.
- On hardware: `whisker probe > /tmp/w.toml` must produce a file
  containing *only* TOML; `cat /tmp/w.toml >> /tmp/full.toml` plus a
  `[defaults]` stanza must pass `whisker check --config /tmp/full.toml`.
  With both mice awake, the two `[mouse.…]` aliases must differ.
- `whisker apps` with the config deleted must still print, with
  placeholder aliases; `whisker apps zzz` must print nothing and exit 0.

Phase 4, on hardware, both mice awake:

- `just status` while the daemon is managing both mice; compare the
  printed diverted-button list against `probe`'s control flags and
  against what actually works when pressed.
- `just status` **fifty times in a row**: the daemon must still be
  running. This is the `SIG_IGN` test and it fails loudly on the first
  iteration if the line is missing.
- `just status` with the agent booted out: it must say "whisker is not
  running" and print no block. (Relies on `launchctl kill` exiting
  nonzero for an unloaded label — confirm it does.)
- Kill the mouse (power switch), wait for the 0x41 detach, `just
  status` again: the mouse must be gone from the list, not stale, and
  the no-mice case must print `no mice attached`.
- Send `SIGUSR1` 50 times in a loop while holding a diverted button;
  no dropped press/release, no divert left behind.

Phase 5, on hardware:

- `just learn`, press each of back/forward/gesture/middle on the MX2S in
  four separate arms; each prints one line and disarms.
- Arm and press nothing: `learn off` at 10 s, and every button that was
  not in the config works normally again.
- Arm while a config-driven divert is active on `back`: after `learn
  off`, `back` must still be diverted and its binding must still fire.
- Arm, then save the config from an editor within the 10 s window: no
  stuck buttons, no swallowed presses after the reload.
- Arm while holding a button down, then release: no stuck synthetic key
  (this is the test that the cached `controls` bought).
- Arm, then `kill -9` the daemon: buttons stay dead until the mouse is
  power-cycled. Expected (divert is device state that outlives the
  process — design doc, "Non-seizing open"), and it belongs in the
  README next to the existing recovery note.
- G305: `just learn`, press middle/back/forward — each reports through
  the tap and is swallowed, not passed through to the app.

## Open questions

1. The mtime poll catches rename-in-place. Does it catch an editor or a
   `git checkout` that recreates the file with an *older* mtime? The
   comparison is `stamp != configStamp` (Run.swift:346), not `>`, so a
   different-older stamp does trigger — but a restore that reproduces
   the byte-identical mtime does not. Comparing `(mtime, size)` is a
   one-line hardening if dotfiles restores turn out to be a real
   workflow.
2. Should `check` reject a `dpi` outside the device's supported list?
   Decoding the 0xe000 step markers from 0x2201 `getSensorDpiList` is
   real work, needs hardware, and the failure mode is the mouse silently
   rounding. Deferred until someone is bitten.
3. `HIDPP.softwareID` is a static `0x0f` used for both encode and match
   (HIDPP.swift:13, :47, :58). The `flock` guard stops a second *writer*
   but read-only `probe` alongside the daemon is still two clients on
   one interface, as it is today. Worth one deliberate test — run
   `whisker probe` in a loop while pressing diverted buttons, and see
   whether either side drops anything — rather than continued
   assumption. Nothing in this plan depends on it working.
4. Does a self-signed Keychain code-signing certificate produce a
   designated requirement TCC accepts across rebuilds? Phase 0 does not
   ship until this is measured, because the recipe is worthless if the
   answer is no.

*(The draft's question about `resolvingSymlinksInPath()` and
parent-directory symlinks is answered by measurement in "Config round
trip" and removed. The draft's question about a `flock` guard is
answered yes and moved into phase 1.)*

## What this deliberately does not do

No `.app` bundle. No `MenuBarExtra`, `NSStatusItem`, `NSWindow`, or
SwiftUI of any kind. No preferences pane. No shortcut recorder — the
legal key vocabulary is one line appended to an error message the parser
already emits. No press-to-bind UI. No live DPI or SmartShift display.
No use of `frontmostApplication` from a CLI, which reports the terminal.
No second long-running process. No second HID++ client, and after phase
1 no second HID++ *writer* at all. No library target split. No JSON or
machine-readable output from `probe`. No `whisker edit`. No `whisker
status` subcommand — `SIGUSR1` to the process that already knows. No
whisker process that reads whisker's own prose. No IPC beyond the config
file's mtime, a lock file, and two signals.

And above all: **nothing writes `whisker.toml`.** Not now, and not as a
follow-up. The moment a program serialises that file, the comments that
serve as its documentation are gone, and the argument for hand-editing —
which is the argument for not building a GUI — quietly disappears with
them.
