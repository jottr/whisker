// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 jottr

import AppKit
import Carbon.HIToolbox
import Foundation
import TOMLKit

/// What a diverted button does. `press()` performs the press and hands back
/// the matching release, which the dispatcher latches until the button is let
/// go — so the action resolved at button-down is the one that gets released,
/// even if the frontmost app changed meanwhile.
enum Action {
    case key(CGKeyCode, CGEventFlags)
    case button(CGMouseButton, CGEventFlags)
    case run(String)

    func press() -> (() -> Void)? {
        switch self {
        case .key(let code, let flags):
            post(key: code, flags: flags, down: true)
            return { post(key: code, flags: flags, down: false) }
        case .button(let button, let flags):
            post(button: button, flags: flags, down: true)
            return { post(button: button, flags: flags, down: false) }
        case .run(let command):
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            // A command that fails is the whole action failing, and silence
            // here reads as whisker never seeing the button at all.
            process.terminationHandler = { done in
                guard done.terminationStatus != 0 else { return }
                Log.error("run \"\(command)\" exited \(done.terminationStatus)")
            }
            do {
                try process.run()
            } catch {
                Log.error("run \"\(command)\" could not start: \(error.localizedDescription)")
            }
            return nil
        }
    }
}

/// Stamped so phase 4's event tap can recognise our own events and pass them
/// through instead of remapping them again.
let whiskerStamp: Int64 = 0x7768_6b72  // "whkr"

let eventSource: CGEventSource? = {
    let source = CGEventSource(stateID: .hidSystemState)
    source?.userData = whiskerStamp
    return source
}()

/// Synthetic input whisker is currently holding down. The tap needs the
/// buttons to retype movement into drags, and every exit path needs both so a
/// mouse that dies mid-press does not leave a key or button stuck.
var heldButtons: [Int64] = []
var heldKeys: [CGKeyCode] = []

func releaseSynthetic() {
    for key in heldKeys { post(key: key, flags: [], down: false) }
    for raw in heldButtons {
        if let button = CGMouseButton(rawValue: UInt32(raw)) { post(button: button, flags: [], down: false) }
    }
}

func post(key code: CGKeyCode, flags: CGEventFlags, down: Bool) {
    guard let event = CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: down) else { return }
    event.flags = flags
    event.post(tap: .cghidEventTap)
    if down { heldKeys.append(code) } else { heldKeys.removeAll { $0 == code } }
}

func post(button: CGMouseButton, flags: CGEventFlags, down: Bool) {
    let type: CGEventType
    switch button {
    case .left: type = down ? .leftMouseDown : .leftMouseUp
    case .right: type = down ? .rightMouseDown : .rightMouseUp
    default: type = down ? .otherMouseDown : .otherMouseUp
    }
    let location = CGEvent(source: nil)?.location ?? .zero
    guard let event = CGEvent(mouseEventSource: eventSource, mouseType: type,
                              mouseCursorPosition: location, mouseButton: button)
    else { return }
    event.flags = flags
    event.setIntegerValueField(.mouseEventClickState, value: 1)
    event.post(tap: .cghidEventTap)
    let raw = Int64(button.rawValue)
    if down { heldButtons.append(raw) } else { heldButtons.removeAll { $0 == raw } }
}

// MARK: - key names

/// Character -> the keystroke that types it on the *current* layout, so
/// `key = "["` means whatever key actually produces "[" here. On layouts where
/// a character needs a modifier (on German, "[" is option-5) the modifier comes
/// back with the keycode and gets merged into the binding's own mods.
let keyCodesByCharacter: [String: (code: CGKeyCode, flags: CGEventFlags)] = {
    guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
          let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
    else { return [:] }
    let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue()
    guard let bytes = CFDataGetBytePtr(data) else { return [:] }
    let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)

    // UCKeyTranslate wants the Carbon modifier word shifted down a byte.
    let states: [(UInt32, CGEventFlags)] = [
        (0, []),
        (UInt32(shiftKey >> 8), .maskShift),
        (UInt32(optionKey >> 8), .maskAlternate),
        (UInt32((shiftKey | optionKey) >> 8), [.maskShift, .maskAlternate]),
    ]
    var map: [String: (code: CGKeyCode, flags: CGEventFlags)] = [:]
    for (state, flags) in states {
        for code in UInt16(0)..<128 {
            var deadKeys: UInt32 = 0
            var characters = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), state,
                                        UInt32(LMGetKbdType()), UInt32(kUCKeyTranslateNoDeadKeysBit),
                                        &deadKeys, characters.count, &length, &characters)
            guard status == noErr, length > 0 else { continue }
            let character = String(utf16CodeUnits: characters, count: length)
            // Unmodified wins, since the states are tried in that order.
            if map[character] == nil { map[character] = (CGKeyCode(code), flags) }
        }
    }
    return map
}()

let namedKeys: [String: CGKeyCode] = [
    "tab": 0x30, "space": 0x31, "return": 0x24, "enter": 0x24, "escape": 0x35, "esc": 0x35,
    "delete": 0x33, "backspace": 0x33, "forward-delete": 0x75,
    "left": 0x7b, "right": 0x7c, "down": 0x7d, "up": 0x7e,
    "home": 0x73, "end": 0x77, "pageup": 0x74, "pagedown": 0x79,
    "f1": 0x7a, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61,
    "f7": 0x62, "f8": 0x64, "f9": 0x65, "f10": 0x6d, "f11": 0x67, "f12": 0x6f,
]

let modifierFlags: [String: CGEventFlags] = [
    "cmd": .maskCommand, "command": .maskCommand,
    "shift": .maskShift,
    "alt": .maskAlternate, "option": .maskAlternate, "opt": .maskAlternate,
    "ctrl": .maskControl, "control": .maskControl,
    "fn": .maskSecondaryFn,
]

let mouseButtons: [String: CGMouseButton] = [
    "left": .left, "right": .right, "middle": .center,
]

/// Button name -> control ID, inverted from the probe's table so there is one
/// vocabulary for both commands.
let cidsByName: [String: UInt16] = Dictionary(uniqueKeysWithValues: controlNames.map { ($1, $0) })

/// A config name for a HID++ control: a known word, or `cid-00d7` for one
/// whisker has no name for. Naming is the only thing a table would add, so an
/// unfamiliar mouse is bindable today and a friendly name is a one-line
/// addition to `controlNames` later.
func cidForName(_ name: String) -> UInt16? {
    if let cid = cidsByName[name] { return cid }
    guard name.hasPrefix("cid-") else { return nil }
    return UInt16(name.dropFirst(4), radix: 16)
}

/// The same for a mouse with no HID++ diversion, where macOS only offers
/// button numbers: `middle`, `back`, `forward`, or `button7` for the rest.
func tapButtonForName(_ name: String) -> Int64? {
    if let number = tapButtonNames.first(where: { $0.value == name })?.key { return number }
    guard name.hasPrefix("button"), let number = Int64(name.dropFirst(6)), number >= 2 else { return nil }
    return number
}

/// Every way a config may name a button, for validation and error messages.
func knownButtonName(_ name: String) -> Bool {
    cidForName(name) != nil || tapButtonForName(name) != nil
}

// MARK: - config

/// What one section says about one mouse: its buttons and its device state.
struct Profile {
    var bindings: [String: Action] = [:]
    var state = DeviceState()
}

struct Config {
    /// alias -> substring matched against the device's HID++ name.
    var mice: [String: String] = [:]
    /// alias -> profile.
    var defaults: [String: Profile] = [:]
    /// bundle id -> alias -> profile.
    var apps: [String: [String: Profile]] = [:]
    var problems: [String] = []

    func action(bundleID: String?, alias: String, button: String) -> Action? {
        if let bundleID, let action = apps[bundleID]?[alias]?.bindings[button] { return action }
        return defaults[alias]?.bindings[button]
    }

    /// App state over defaults, per field — an app that only sets `dpi` keeps
    /// the default `smartshift`.
    func state(bundleID: String?, alias: String) -> DeviceState {
        let base = defaults[alias]?.state ?? DeviceState()
        guard let bundleID, let app = apps[bundleID]?[alias]?.state else { return base }
        return app.over(base)
    }

    /// Every button named anywhere for this mouse — exactly what to divert.
    func buttons(alias: String) -> Set<String> {
        var names = Set(defaults[alias]?.bindings.keys ?? [:].keys)
        for (_, aliases) in apps { names.formUnion(aliases[alias]?.bindings.keys ?? [:].keys) }
        return names
    }
}

/// Command line: flags that take a value (`--config <path>`, `--log <level>`),
/// bare flags, and positional arguments (mouse model names).
struct Options {
    static let valueFlags: Set<String> = ["--config", "--log"]

    var positional: [String] = []
    var flags: Set<String> = []
    var values: [String: String] = [:]

    var config: String? { values["--config"] }

    func value(_ flag: String) -> String? { values[flag] }

    init(_ args: [String]) {
        var index = 0
        while index < args.count {
            let arg = args[index]
            if Self.valueFlags.contains(arg), index + 1 < args.count {
                values[arg] = args[index + 1]
                index += 2
                continue
            }
            // A mouse model never starts with a dash, so anything that does is
            // a flag — including the short ones.
            if arg.hasPrefix("-") { flags.insert(arg) } else { positional.append(arg) }
            index += 1
        }
    }
}

func defaultConfigPath() -> String {
    let base = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]
        ?? NSHomeDirectory() + "/.config"
    return base + "/whisker/whisker.toml"
}

/// Foundation and TOMLKit both hide what is actually wrong: a missing file
/// becomes a sentence about opening it, and a syntax error becomes "The
/// operation couldn't be completed. (TOMLKit.TOMLParseError error 1.)".
func describe(_ error: Error) -> String {
    if let error = error as? TOMLParseError {
        return "\(error.description) at line \(error.source.begin.line), "
            + "column \(error.source.begin.column)"
    }
    if let error = error as? CocoaError, error.code == .fileReadNoSuchFile { return "no such file" }
    return error.localizedDescription
}

/// The offending line with a caret under it. A line and column number are only
/// useful with the line in front of you, and a config is usually one typo away
/// from correct.
func excerpt(_ error: Error, in text: String) -> String? {
    guard let error = error as? TOMLParseError else { return nil }
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    let number = Int(error.source.begin.line)
    guard number >= 1, number <= lines.count else { return nil }
    let gutter = "line \(number) | "
    let caret = String(repeating: " ", count: gutter.count + Int(error.source.begin.column) - 1)
    return gutter + lines[number - 1] + "\n" + caret + "^"
}

func loadConfig(_ path: String) throws -> Config {
    try parseConfig(String(contentsOfFile: path, encoding: .utf8))
}

func parseConfig(_ text: String) throws -> Config {
    let root = try TOMLTable(string: text)
    var config = Config()

    for (alias, value) in root["mouse"]?.table ?? TOMLTable() {
        guard let match = value.table?["match"]?.string else {
            config.problems.append("[mouse.\(alias)] needs a match = \"…\" line")
            continue
        }
        config.mice[alias] = match
    }
    if config.mice.isEmpty {
        config.problems.append("no [mouse.<alias>] section; nothing can be matched to a device")
    }

    for (alias, value) in root["defaults"]?.table ?? TOMLTable() {
        config.defaults[alias] = parseProfile(value.table, at: "defaults.\(alias)", into: &config)
    }
    for (bundleID, value) in root["app"]?.table ?? TOMLTable() {
        var aliases: [String: Profile] = [:]
        for (alias, profile) in value.table ?? TOMLTable() {
            aliases[alias] = parseProfile(profile.table, at: "app.\"\(bundleID)\".\(alias)", into: &config)
        }
        config.apps[bundleID] = aliases
    }
    return config
}

private func parseProfile(_ table: TOMLTable?, at path: String, into config: inout Config) -> Profile {
    var profile = Profile()
    for (key, value) in table ?? TOMLTable() {
        switch key {
        case "dpi":
            guard let dpi = value.int, (100...32000).contains(dpi) else {
                config.problems.append("\(path).dpi: expected a number of dots per inch")
                continue
            }
            profile.state.dpi = UInt16(dpi)
        case "smartshift":
            // It is a toggle: "off" frees the wheel, "on" makes it ratchet.
            // The number is the same toggle plus a tuning knob — the flick
            // strength that disengages the ratchet — and 0 means "ratchet, and
            // keep whatever threshold the mouse already has".
            switch value.string?.lowercased() {
            case "off", "freewheel", "free": profile.state.smartshift = .freewheel
            case "on", "ratchet", "click": profile.state.smartshift = .ratchet(0)
            case .some:
                config.problems.append("\(path).smartshift: expected \"on\", \"off\", or a "
                                       + "flick threshold of 1-255 — the button under the "
                                       + "wheel binds as smartshift-button")
            case nil:
                if let threshold = value.int, (1...255).contains(threshold) {
                    profile.state.smartshift = .ratchet(UInt8(threshold))
                } else {
                    config.problems.append("\(path).smartshift: expected \"on\", \"off\", or a "
                                           + "flick threshold of 1-255")
                }
            }
        default:
            guard knownButtonName(key) else {
                config.problems.append("\(path): unknown button \"\(key)\" — "
                                       + "\(cidsByName.keys.sorted().joined(separator: ", ")), "
                                       + "or cid-00d7 / button7 by id (whisker probe lists them)")
                continue
            }
            guard let binding = value.table else {
                config.problems.append("\(path).\(key): expected a table like { key = \"x\", mods = [\"cmd\"] }")
                continue
            }
            if let action = parseAction(binding, at: "\(path).\(key)", problems: &config.problems) {
                profile.bindings[key] = action
            }
        }
    }
    return profile
}

private func parseAction(_ binding: TOMLTable, at path: String, problems: inout [String]) -> Action? {
    var flags: CGEventFlags = []
    for modifier in binding["mods"]?.array?.compactMap({ $0.string }) ?? [] {
        guard let flag = modifierFlags[modifier.lowercased()] else {
            problems.append("\(path): unknown modifier \"\(modifier)\"")
            return nil
        }
        flags.insert(flag)
    }

    if let key = binding["key"]?.string {
        if let code = namedKeys[key.lowercased()] { return .key(code, flags) }
        guard let stroke = keyCodesByCharacter[key] else {
            problems.append("\(path): no key \"\(key)\" on the current keyboard layout")
            return nil
        }
        return .key(stroke.code, flags.union(stroke.flags))
    }
    if let name = binding["button"]?.string {
        guard let button = mouseButtons[name.lowercased()] else {
            problems.append("\(path): unknown button \"\(name)\" (left, right, middle)")
            return nil
        }
        return .button(button, flags)
    }
    if let command = binding["run"]?.string {
        return .run(command)
    }
    problems.append("\(path): needs one of key = …, button = …, run = …")
    return nil
}