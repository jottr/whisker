// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 jottr

import CoreGraphics
import Foundation
import IOKit.hid

// MARK: - tables

let featureNames: [UInt16: String] = [
    0x0000: "ROOT", 0x0001: "FEATURE_SET", 0x0003: "DEVICE_FW_VERSION", 0x0005: "DEVICE_NAME",
    0x0020: "CONFIG_CHANGE", 0x0021: "UNIQUE_IDENTIFIER", 0x00d0: "DFU_CONTROL",
    0x1000: "BATTERY_STATUS", 0x1001: "BATTERY_VOLTAGE", 0x1004: "UNIFIED_BATTERY",
    0x1802: "DEVICE_RESET", 0x1b04: "REPROG_CONTROLS_V4",
    0x2100: "VERTICAL_SCROLLING", 0x2110: "SMART_SHIFT", 0x2111: "SMART_SHIFT_ENHANCED",
    0x2121: "HI_RES_WHEEL", 0x2201: "ADJUSTABLE_DPI", 0x2205: "POINTER_MOTION_SCALING",
    0x8060: "REPORT_RATE", 0x8100: "ONBOARD_PROFILES", 0x8110: "MOUSE_BUTTON_SPY",
]

let controlNames: [UInt16: String] = [
    0x50: "left", 0x51: "right", 0x52: "middle", 0x53: "back", 0x56: "forward",
    // The button under the wheel is not called "smartshift": that name is the
    // wheel setting, and one profile table cannot hold both.
    0xc3: "gesture", 0xc4: "smartshift-button",
]

/// Features whisker needs; the probe exists to confirm they are there.
let wanted: [UInt16] = [0x2201, 0x2110, 0x1b04, 0x8100]

/// Buttons whisker will never take over, whatever the device says about them:
/// a mouse whose primary clicks stop working is a mouse you cannot use to fix
/// the config. Everything else is decided by the device's own divertable flag,
/// so a mouse whisker has never seen still offers all of its buttons.
let divertDenylist: Set<UInt16> = [0x50, 0x51]

/// Order --divert-test borrows a button in: the least disruptive first.
let divertTestPreference: [UInt16] = [0x53, 0x56, 0xc3, 0x52]

/// A control whisker is allowed to divert: the device says it can be, and it
/// is not one of the two that must keep working.
func divertable(_ control: Control) -> Bool {
    control.divertable && !divertDenylist.contains(control.cid)
}

/// The name a config uses for a control. Known ones read as words; anything
/// else is addressable by id, so an unfamiliar mouse is still fully bindable
/// without whisker shipping a table for it.
func configName(for cid: UInt16) -> String {
    controlNames[cid] ?? "cid-\(hex(cid))"
}

struct Control {
    let cid: UInt16
    let taskID: UInt16
    let flags: UInt8

    var reprogrammable: Bool { flags & 0x10 != 0 }
    var divertable: Bool { flags & 0x20 != 0 }
    var persistable: Bool { flags & 0x40 != 0 }
    var name: String { controlNames[cid] ?? "?" }
}

struct ProbedDevice {
    let iface: HIDPPInterface
    let index: UInt8
    var reprogIndex: UInt8?
    var controls: [Control] = []
}

// MARK: - probe

func probe(divertTest: Bool) {
    let found = vendorInterfaces()
    guard !found.isEmpty else {
        print("no Logitech vendor (0xff00) interfaces found — is a receiver plugged in?")
        exit(1)
    }
    var probed: [ProbedDevice] = []
    for device in found {
        let pid = UInt16(truncatingIfNeeded: IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int ?? 0)
        print("receiver 046d:\(hex(pid))")
        guard let iface = HIDPPInterface(device) else {
            // Vendor-page I/O needs no TCC grant, so this is almost always
            // another client holding the interface.
            print("  open failed — G Hub / Options+ or another tool probably has it")
            continue
        }
        var answered = false
        var asleep: [UInt8] = []
        for index: UInt8 in 1...6 {
            switch ping(iface, index) {
            case .device(let version):
                answered = true
                probed.append(probeDevice(iface, index: index, version: version))
            case .asleep: asleep.append(index)
            case .empty: break
            case .failed(let reason): print("  device \(index): \(reason)")
            }
        }
        if !asleep.isEmpty {
            print("  unreachable at index \(asleep.map(String.init).joined(separator: ",")) — "
                  + "paired but asleep or switched off; click a button and re-run")
        }
        if !answered && asleep.isEmpty { print("  nothing paired on indices 1-6") }
        if let included = iface.reportIDInBuffer {
            print("  input reports \(included ? "include" : "omit") the report ID")
        }
    }
    if divertTest { divertTestRun(probed) }
}

enum Ping {
    case device(String)   // HID++ version
    case asleep           // paired, not reachable right now
    case empty            // nothing paired at this index
    case failed(String)
}

func ping(_ iface: HIDPPInterface, _ index: UInt8) -> Ping {
    do {
        let payload = try iface.request(index: index, feature: HIDPP.root, function: 1,
                                        params: [0, 0, 0xaa], timeout: 0.3)
        guard payload.count >= 3, payload[2] == 0xaa else { return .failed("bad ping reply") }
        return .device("\(payload[0]).\(payload[1])")
    } catch let error as HIDPP.DeviceError where error.marker == 0x8f {
        switch error.code {
        case 0x08: return .empty   // unknown device
        case 0x09: return .asleep  // resource error: the receiver can't reach it
        default: return .failed("\(error)")
        }
    } catch is HIDPP.Timeout {
        return .empty
    } catch {
        return .failed("\(error)")
    }
}

func probeDevice(_ iface: HIDPPInterface, index: UInt8, version: String) -> ProbedDevice {
    print("  device \(index) — HID++ \(version) — \(deviceName(iface, index) ?? "?")")
    var probed = ProbedDevice(iface: iface, index: index)

    // The enumeration index IS the feature index, so listing the table also
    // resolves every feature we need later — no extra round trips.
    var table: [UInt16: (index: UInt8, type: UInt8, version: UInt8)] = [:]
    do {
        guard let setIndex = try iface.featureIndex(0x0001, index: index) else {
            print("    no FEATURE_SET; cannot list features")
            return probed
        }
        guard let count = try iface.request(index: index, feature: setIndex, function: 0).first, count > 0 else {
            print("    empty feature table")
            return probed
        }
        print("    features (\(count); ROOT is excluded from getCount by design):")
        for i in 1...count {
            let payload = try iface.request(index: index, feature: setIndex, function: 1, params: [i])
            guard payload.count >= 4 else { continue }
            let id = UInt16(payload[0]) << 8 | UInt16(payload[1])
            table[id] = (i, payload[2], payload[3])
            print("      idx \(hex(i))  0x\(hex(id)) v\(payload[3]) \(typeNote(payload[2]))\(featureNames[id] ?? "")")
        }
    } catch {
        print("    feature table failed: \(error)")
        return probed
    }

    for id in wanted {
        let name = featureNames[id] ?? ""
        if let feature = table[id] {
            print("    needs 0x\(hex(id)) \(name): yes (idx \(hex(feature.index)) v\(feature.version))")
        } else {
            print("    needs 0x\(hex(id)) \(name): NO")
        }
    }

    if let onboard = table[0x8100] { printOnboardMode(iface, index: index, feature: onboard.index) }
    if let dpi = table[0x2201] { printDPI(iface, index: index, feature: dpi.index) }
    if let smart = table[0x2110] { printSmartShift(iface, index: index, feature: smart.index) }
    if let reprog = table[0x1b04] {
        probed.reprogIndex = reprog.index
        probed.controls = printControls(iface, index: index, feature: reprog.index, version: reprog.version)
    }
    return probed
}

/// Feature-type bits that mean "listed but not usable".
func typeNote(_ type: UInt8) -> String {
    var notes: [String] = []
    if type & 0x20 != 0 { notes.append("hidden") }
    if type & 0x40 != 0 { notes.append("obsolete") }
    if type & 0x80 != 0 { notes.append("engineering") }
    return notes.isEmpty ? "" : "[\(notes.joined(separator: " "))] "
}

func deviceName(_ iface: HIDPPInterface, _ index: UInt8) -> String? {
    guard let nameIndex = try? iface.featureIndex(0x0005, index: index),
          let count = (try? iface.request(index: index, feature: nameIndex, function: 0))?.first
    else { return nil }
    var bytes: [UInt8] = []
    while bytes.count < Int(count) {
        // Long report: 16 chars per round trip instead of 3.
        guard let chunk = try? iface.request(index: index, feature: nameIndex, function: 1,
                                             params: [UInt8(bytes.count)], forceLong: true),
              !chunk.isEmpty
        else { break }
        bytes += chunk
    }
    let name = String(decoding: bytes.prefix(Int(count)), as: UTF8.self)
    // Control characters mean the chunks did not all come from this request —
    // and this name is about to be written into someone's config as a `match`.
    guard !name.unicodeScalars.contains(where: { $0.value < 0x20 }) else { return nil }
    return name
}

/// 0x8100 getOnboardMode. A G305 in onboard mode typically ignores 0x1b04 divert.
func printOnboardMode(_ iface: HIDPPInterface, index: UInt8, feature: UInt8) {
    guard let mode = (try? iface.request(index: index, feature: feature, function: 2))?.first else {
        print("    onboard mode: unreadable")
        return
    }
    let label = mode == 0x01 ? "onboard (device profiles)" : mode == 0x02 ? "host" : "unknown"
    print("    onboard mode: 0x\(hex(mode)) \(label)")
}

/// 0x2201 getSensorDpi + getSensorDpiList for sensor 0. Read-only.
func printDPI(_ iface: HIDPPInterface, index: UInt8, feature: UInt8) {
    guard let current = try? iface.request(index: index, feature: feature, function: 2, params: [0]),
          current.count >= 5
    else {
        print("    dpi: unreadable")
        return
    }
    let value = UInt16(current[1]) << 8 | UInt16(current[2])
    let fallback = UInt16(current[3]) << 8 | UInt16(current[4])
    var line = "    dpi: \(value) (default \(fallback))"
    if let steps = readDPISteps(iface, index: index, feature: feature) {
        line += " — accepts \(steps.summary)"
    }
    print(line)
}

/// 0x2110 getRatchetControlMode. Read-only.
func printSmartShift(_ iface: HIDPPInterface, index: UInt8, feature: UInt8) {
    guard let state = try? iface.request(index: index, feature: feature, function: 0), state.count >= 3 else {
        print("    smartshift: unreadable")
        return
    }
    let mode = state[0] == 1 ? "freewheel" : state[0] == 2 ? "ratchet" : "unknown"
    print("    smartshift: mode 0x\(hex(state[0])) \(mode), threshold \(state[1]) (default \(state[2]))")
}

/// 0x1b04 getCount + getCidInfo for every control. Read-only.
func controls(_ iface: HIDPPInterface, index: UInt8, feature: UInt8) -> [Control] {
    guard let count = (try? iface.request(index: index, feature: feature, function: 0))?.first, count > 0 else {
        return []
    }
    return (0..<count).compactMap { i in
        guard let payload = try? iface.request(index: index, feature: feature, function: 1, params: [i]),
              payload.count >= 5
        else { return nil }
        return Control(cid: UInt16(payload[0]) << 8 | UInt16(payload[1]),
                       taskID: UInt16(payload[2]) << 8 | UInt16(payload[3]),
                       flags: payload[4])
    }
}

func printControls(_ iface: HIDPPInterface, index: UInt8, feature: UInt8, version: UInt8) -> [Control] {
    let found = controls(iface, index: index, feature: feature)
    guard !found.isEmpty else {
        print("    controls: none reported")
        return []
    }
    print("    controls (0x1b04 v\(version), \(found.count)):")
    for control in found {
        var traits: [String] = []
        if control.reprogrammable { traits.append("reprog") }
        if control.divertable { traits.append("divertable") }
        if control.persistable { traits.append("persist") }
        if divertable(control) { traits.append("bindable as \(configName(for: control.cid))") }
        print("      cid 0x\(hex(control.cid)) \(control.name.padding(toLength: 10, withPad: " ", startingAt: 0))"
              + "task 0x\(hex(control.taskID)) flags 0x\(hex(control.flags)) \(traits.joined(separator: " "))")
    }
    return found
}

// MARK: - divert test (the only thing here that writes to a device)

func divertTestRun(_ devices: [ProbedDevice]) {
    print("\ndivert test — volatile only; powering the mouse off and on also clears it")
    for device in devices {
        guard let feature = device.reprogIndex else { continue }
        let preferred = divertTestPreference.lazy
            .compactMap { cid in device.controls.first { $0.cid == cid && divertable($0) } }
            .first
        guard let control = preferred ?? device.controls.first(where: divertable) else {
            print("  device \(device.index): nothing divertable")
            continue
        }
        let target = DivertTarget(iface: device.iface, index: device.index, feature: feature, cid: control.cid)
        do {
            try divert(target)
            // Read it back: a device may accept setCidReporting and ignore it.
            let readback = try target.iface.request(index: target.index, feature: target.feature, function: 2,
                                                    params: [UInt8(target.cid >> 8), UInt8(target.cid & 0xff)])
            let stuck = readback.count >= 3 && readback[2] & 0x01 != 0
            print("  device \(device.index): diverted cid 0x\(hex(control.cid)) (\(control.name)) — "
                  + "read back flags 0x\(hex(readback.count >= 3 ? readback[2] : 0)) \(stuck ? "divert set" : "DIVERT NOT SET")")
        } catch {
            print("  device \(device.index): divert failed: \(error)")
        }
    }
    guard !diverted.isEmpty else {
        print("  nothing diverted")
        return
    }

    let sources = restoreOnSignal()
    defer { sources.forEach { $0.cancel() } }

    print("  press the diverted buttons now (20s)…")
    let deadline = Date().addingTimeInterval(20)
    var seen = 0
    repeat {
        for target in uniqueInterfaces(diverted) {
            target.drain { report in
                Log.trace("rx \(report.map(hex).joined(separator: " "))")
                guard report.count >= 7, let match = diverted.first(where: {
                    $0.index == report[1] && $0.feature == report[2]
                }) else { return }
                let cids = stride(from: 4, to: report.count - 1, by: 2)
                    .map { UInt16(report[$0]) << 8 | UInt16(report[$0 + 1]) }
                    .filter { $0 != 0 }
                seen += 1
                print("    device \(match.index): "
                      + (cids.isEmpty ? "release" : cids.map { "0x\(hex($0)) \(controlNames[$0] ?? "?")" }.joined(separator: " ")))
            }
        }
        CFRunLoopRunInMode(.defaultMode, 0.05, true)
    } while Date() < deadline

    restoreDiverts()
    print("  restored. notifications seen: \(seen)")
    print(seen > 0
          ? "  divert works — per-mouse identity can come from HID++, no tap needed for these buttons"
          : "  no notifications — divert did not hold (check onboard mode above)")
}

func uniqueInterfaces(_ targets: [DivertTarget]) -> [HIDPPInterface] {
    var seen: Set<ObjectIdentifier> = []
    return targets.compactMap { seen.insert(ObjectIdentifier($0.iface)).inserted ? $0.iface : nil }
}

// MARK: - tap probe

/// Boxes the sender map so the C tap callback can reach it through userInfo.
final class Resolver {
    let senders: [UInt16: Set<Int64>]

    init(senders: [UInt16: Set<Int64>]) { self.senders = senders }

    func owner(_ sender: Int64) -> String {
        senders.first { $0.value.contains(sender) }.map { "046d:\(hex($0.key))" } ?? "unknown"
    }
}

/// Does a mouse-button CGEvent say which device produced it? Field 87 is
/// documented only by folklore: it should carry the IOKit registry ID of the
/// originating HID service. If it does, phase 4 gets per-mouse identity from
/// the tap itself — no second permission grant, no timing correlation.
func tapProbe() {
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    IOHIDManagerSetDeviceMatching(manager, [kIOHIDVendorIDKey: 0x046d] as CFDictionary)
    IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    _ = manager
    let resolver = Resolver(senders: senderIDs())
    print("sender IDs by receiver (the whole service subtree under each mouse interface):")
    for (product, ids) in resolver.senders.sorted(by: { $0.key < $1.key }) {
        print("  046d:\(hex(product)): \(ids.sorted().map(String.init).joined(separator: " "))")
    }

    let mask = (1 << CGEventType.otherMouseDown.rawValue)
        | (1 << CGEventType.otherMouseUp.rawValue)
        | (1 << CGEventType.otherMouseDragged.rawValue)
    // Tail placement: this has to see what a running whisker already rewrote,
    // which is how drag retyping gets observed rather than assumed.
    guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap,
                                      options: .listenOnly, eventsOfInterest: CGEventMask(mask),
                                      callback: { _, type, event, refcon in
                                          guard type != .otherMouseUp, let refcon else {
                                              return Unmanaged.passUnretained(event)
                                          }
                                          let resolve = Unmanaged<Resolver>.fromOpaque(refcon).takeUnretainedValue()
                                          let button = event.getIntegerValueField(.mouseEventButtonNumber)
                                          let sender = event.getIntegerValueField(senderField)
                                          let kind = type == .otherMouseDragged ? "drag" : "down"
                                          print("  \(kind) button \(button) sender \(sender) → \(resolve.owner(sender))")
                                          return Unmanaged.passUnretained(event)
                                      }, userInfo: Unmanaged.passUnretained(resolver).toOpaque())
    else {
        print("tap creation failed — is Accessibility granted to whatever runs whisker?")
        return
    }
    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
    CGEvent.tapEnable(tap: tap, enable: true)
    print("press the extra buttons on both mice (30s)…")
    CFRunLoopRunInMode(.defaultMode, 30, false)
}

// MARK: - selftest

func selftest() {
    // The low nibble is this process's software ID, so it differs per run.
    let fn1 = 1 << 4 | HIDPP.softwareID
    let shortReq = HIDPP.encode(index: 1, feature: 0x00, function: 1, params: [0, 0, 0xaa])
    precondition(shortReq == [0x10, 0x01, 0x00, fn1, 0x00, 0x00, 0xaa], "short request layout")
    precondition((1...15).contains(HIDPP.softwareID), "software ID is a nonzero nibble")

    let longReq = HIDPP.encode(index: 2, feature: 0x07, function: 3, params: [1, 2, 3, 4])
    precondition(longReq.count == 20 && longReq[0] == 0x11 && longReq[3] == 3 << 4 | HIDPP.softwareID,
                 "long request layout")

    let forced = HIDPP.encode(index: 1, feature: 0x05, function: 1, params: [0], forceLong: true)
    precondition(forced.count == 20 && forced[0] == 0x11 && forced[4] == 0, "forceLong")

    let reply: [UInt8] = [0x10, 0x01, 0x00, fn1, 0x04, 0x02, 0xaa]
    precondition(try! HIDPP.match(reply, index: 1, feature: 0x00, function: 1) == [0x04, 0x02, 0xaa], "payload")
    precondition(try! HIDPP.match(reply, index: 2, feature: 0x00, function: 1) == nil, "other device index")
    precondition(try! HIDPP.match(reply, index: 1, feature: 0x05, function: 1) == nil, "other feature")

    // Same framing, different code namespaces: 0x08 is "busy" in 2.0 and
    // "unknown device" in 1.0 — the answer an unpaired index gives.
    for (marker, expected) in [(UInt8(0xff), "2.0"), (UInt8(0x8f), "1.0")] {
        let err: [UInt8] = [0x10, 0x01, marker, 0x00, fn1, 0x08, 0x00]
        do {
            _ = try HIDPP.match(err, index: 1, feature: 0x00, function: 1)
            fatalError("error report 0x\(hex(marker)) should throw")
        } catch let error as HIDPP.DeviceError {
            precondition(error.code == 0x08 && error.description.contains(expected), "error \(expected)")
        } catch {
            fatalError("wrong error type")
        }
    }

    precondition(divertParams(cid: 0x0053, on: true) == [0x00, 0x53, 0x03, 0, 0, 0], "divert on")
    precondition(divertParams(cid: 0x0053, on: false) == [0x00, 0x53, 0x02, 0, 0, 0], "divert off")

    // [200, step 50, 4000] then two single values, zero-terminated.
    let list: [UInt8] = [0x00, 0x00, 0xc8, 0xe0, 0x32, 0x0f, 0xa0, 0x1f, 0x40, 0x32, 0x00, 0x00, 0x00]
    let steps = parseDPIList(list)
    precondition(steps.ranges == [.init(min: 200, step: 50, max: 4000)], "dpi range")
    precondition(steps.values == [8000, 12800], "dpi single values")
    precondition(steps.contains(200) && steps.contains(1000) && steps.contains(4000), "dpi in range")
    precondition(!steps.contains(1010) && !steps.contains(4050), "dpi off-step and past the end")
    precondition(steps.contains(12800) && !steps.contains(12801), "dpi single value")
    precondition(steps.summary == "200-4000 by 50, 8000, 12800", "dpi summary")
    precondition(parseDPIList([0x00, 0x00, 0x00]).isEmpty, "empty dpi list")

    let control = Control(cid: 0x53, taskID: 0x34, flags: 0x33)
    precondition(control.reprogrammable && control.divertable && !control.persistable, "control flags")

    let config = try! parseConfig("""
    [mouse.mx2s]
    match = "MX Master 2S"

    [defaults.mx2s]
    back = { button = "middle" }

    [app."com.apple.Safari".mx2s]
    back = { key = "a", mods = ["cmd"] }
    nosuchbutton = { key = "a" }
    """)
    precondition(config.mice["mx2s"] == "MX Master 2S", "mouse alias")
    precondition(config.buttons(alias: "mx2s") == ["back"], "buttons to divert")
    precondition(config.problems.count == 1, "one problem: the unknown button name")

    // A mouse whisker ships no names for is still fully bindable: by control
    // id over HID++, by button number through the tap.
    precondition(cidForName("gesture") == 0xc3 && cidForName("cid-00d7") == 0xd7, "cid by name or id")
    precondition(cidForName("cid-zz") == nil && cidForName("nonsense") == nil, "rejects nonsense")
    precondition(tapButtonForName("back") == 3 && tapButtonForName("button7") == 7, "tap button by name or number")
    precondition(tapButtonForName("button1") == nil, "the tap never binds the primary click")
    precondition(configName(for: 0xc3) == "gesture" && configName(for: 0xd7) == "cid-00d7", "naming")

    // The device says what may be diverted; whisker only refuses the two that
    // must keep working.
    precondition(divertable(Control(cid: 0x53, taskID: 0, flags: 0x31)), "back is divertable")
    precondition(!divertable(Control(cid: 0x50, taskID: 0, flags: 0x31)), "left is never diverted")
    precondition(!divertable(Control(cid: 0x53, taskID: 0, flags: 0x01)), "not divertable per the device")

    // The app binding wins where it applies; the default covers everywhere else.
    guard case .key(_, let flags)? = config.action(bundleID: "com.apple.Safari", alias: "mx2s", button: "back"),
          flags.contains(.maskCommand),
          case .button? = config.action(bundleID: "com.other.app", alias: "mx2s", button: "back"),
          config.action(bundleID: nil, alias: "mx2s", button: "forward") == nil
    else { fatalError("action resolution") }

    let stateful = try! parseConfig("""
    [mouse.mx2s]
    match = "MX Master 2S"

    [defaults.mx2s]
    dpi = 1000
    smartshift = 16

    [app."com.apple.Safari".mx2s]
    smartshift = "off"

    [app."com.apple.Finder".mx2s]
    smartshift = "on"
    """)
    precondition(stateful.problems.isEmpty, "state keys are not button names")
    precondition(stateful.state(bundleID: nil, alias: "mx2s") == DeviceState(dpi: 1000, smartshift: .ratchet(16)),
                 "defaults")
    // An app that sets only smartshift keeps the default dpi.
    precondition(stateful.state(bundleID: "com.apple.Safari", alias: "mx2s")
                 == DeviceState(dpi: 1000, smartshift: .freewheel), "app layers per field")
    // And an unset field falls through to what the mouse had at startup.
    precondition(DeviceState(dpi: nil, smartshift: .freewheel).over(DeviceState(dpi: 800, smartshift: .ratchet(9)))
                 == DeviceState(dpi: 800, smartshift: .freewheel), "baseline floor")
    // "on" is the toggle without a threshold: ratchet, keeping whatever the
    // mouse already had (0 means "leave that byte alone" on the wire).
    precondition(stateful.state(bundleID: "com.apple.Finder", alias: "mx2s").smartshift == .ratchet(0),
                 "smartshift on")
    precondition(writeAllowlist[0x2110] == [1], "smartshift writes only the mode set")

    // The flash-writing functions of 0x8100 must never be reachable.
    precondition(writeAllowlist[0x8100] == [1], "onboard profiles: only setOnboardMode")
    precondition(writeAllowlist[0x00d0] == nil, "DFU is not writable")

    precondition(matchString(for: "Wireless Mouse MX Master 2S") == "MX Master 2S", "match strips noise")
    precondition(aliasString(for: "Wireless Mouse MX Master 2S") == "mxmaster", "alias without a model number")
    precondition(aliasString(for: "G305 Lightspeed Wireless Gaming Mouse") == "g305", "a model number is enough")
    precondition(matchString(for: "G305 Lightspeed Wireless Gaming Mouse") == "G305 Lightspeed", "match keeps it specific")

    // Two of the same model must not collide into one alias.
    let twins = uniqued([
        MouseTemplate(name: "MX Master 2S", alias: "mxmaster", match: "MX Master 2S"),
        MouseTemplate(name: "MX Master 2S", alias: "mxmaster", match: "MX Master 2S"),
    ])
    precondition(twins.map(\.alias) == ["mxmaster", "mxmaster2"], "alias collision")
    // Adopting must not reuse an alias the existing config already spends.
    precondition(uniqued([MouseTemplate(name: "MX Master 2S", alias: "mxmaster", match: "MX Master 2S")],
                         taken: ["mxmaster"]).map(\.alias) == ["mxmaster2"], "alias taken by the config")

    let existing = try! parseConfig("[mouse.mx2s]\nmatch = \"MX Master 2S\"\n")
    precondition(alreadyAdopted("Wireless Mouse MX Master 2S", in: existing), "matched by substring")
    precondition(!alreadyAdopted("G305 Lightspeed Wireless Gaming Mouse", in: existing), "a new mouse is new")

    // A symlinked config is the normal case for anyone keeping dotfiles in a
    // repo, and stat'ing the link instead of its target fails silently: the
    // daemon simply never notices an edit.
    let scratch = NSTemporaryDirectory() + "whisker-selftest-\(getpid())"
    try! FileManager.default.createDirectory(atPath: scratch, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: scratch) }
    let target = scratch + "/real.toml"
    let link = scratch + "/link.toml"
    try! "# whisker".write(toFile: target, atomically: true, encoding: .utf8)
    try! FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
    precondition(modified(link) == modified(target), "mtime follows the symlink")

    let parsed = Options(["--config", "/tmp/x.toml", "G305", "--yes"])
    precondition(parsed.config == "/tmp/x.toml" && parsed.positional == ["G305"]
                 && parsed.flags == ["--yes"], "option parsing")

    // Whatever setup prints has to be a config whisker can read back, with the
    // bindings commented out so a fresh file changes nothing.
    var sample = MouseTemplate(name: "Wireless Mouse MX Master 2S", alias: "mxmaster",
                               match: "MX Master 2S", version: "4.5")
    sample.buttons = ["back", "forward"]
    sample.dpi = 1000
    sample.smartshift = (mode: 2, threshold: 16)
    let generated = try! parseConfig(renderConfig([sample]))
    precondition(generated.problems.isEmpty, "generated config parses clean")
    precondition(generated.mice["mxmaster"] == "MX Master 2S", "generated mouse section")
    precondition(generated.buttons(alias: "mxmaster").isEmpty, "generated bindings stay commented out")
    precondition(try! parseConfig(renderConfig([])).mice.isEmpty, "empty template is still valid TOML")

    print("selftest ok")
}

/// Say what is wrong with the config without starting a daemon or touching a
/// mouse — the running whisker only complains to its log, where an edit that
/// broke the file is easy to miss.
func checkConfig(path: String) -> Never {
    let text: String
    let config: Config
    do {
        text = try String(contentsOfFile: path, encoding: .utf8)
    } catch {
        print("\(path): \(describe(error))")
        exit(1)
    }
    do {
        config = try parseConfig(text)
    } catch {
        print("\(path): \(describe(error))")
        if let excerpt = excerpt(error, in: text) { print(excerpt) }
        exit(1)
    }
    let problems = config.problems + dpiProblems(config)
    for problem in problems { print("\(path): \(problem)") }
    guard problems.isEmpty else { exit(1) }
    print("\(path): ok — mice: \(config.mice.keys.sorted().joined(separator: ", ")), "
          + "app overrides: \(config.apps.count)")
    exit(0)
}

/// Which dpi values the sensor accepts is the device's answer, not something
/// the file can be read for — so ask whatever is attached, and say nothing
/// about mice that are not.
func dpiProblems(_ config: Config) -> [String] {
    var wanted: [(alias: String, dpi: UInt16, path: String)] = []
    for (alias, profile) in config.defaults {
        if let dpi = profile.state.dpi { wanted.append((alias, dpi, "defaults.\(alias)")) }
    }
    for (bundleID, aliases) in config.apps {
        for (alias, profile) in aliases {
            if let dpi = profile.state.dpi { wanted.append((alias, dpi, "app.\"\(bundleID)\".\(alias)")) }
        }
    }
    guard !wanted.isEmpty else { return [] }

    let attached = detectMice()
    var problems: [String] = []
    for entry in wanted.sorted(by: { $0.path < $1.path }) {
        guard let match = config.mice[entry.alias] else { continue }
        guard let mouse = attached.first(where: { $0.name.contains(match) }) else {
            warn("\(entry.path).dpi: \(entry.dpi) not verified — no attached mouse matches \"\(match)\"")
            continue
        }
        guard let steps = mouse.dpiSteps else { continue }
        if !steps.contains(entry.dpi) {
            problems.append("\(entry.path).dpi: \(mouse.name) does not accept \(entry.dpi) — "
                            + "it accepts \(steps.summary)")
        }
    }
    return problems
}

let help = """
whisker — per-application control of Logitech mice, without G Hub or Options+

usage: whisker <command> [options]

  run              apply the config: remap buttons, set dpi and wheel mode.
                   This is what the LaunchAgent runs; it reloads the config
                   a few seconds after you save it.
  setup [model…]   write a starting config for the mice attached right now,
                   or for models you name. If a config exists, appends the
                   mice missing from it instead, asking about each one —
                   it never rewrites what you wrote.
  reload           tell a running whisker to re-read the config now. It
                   already reloads on save; this is for when you want to be
                   sure, or after replacing the file wholesale.
  check            parse the config and report what is wrong with it, and
                   ask any attached mouse whether the dpi it is given is one
                   the sensor accepts. Exits non-zero if anything is wrong.
  probe            report what each mouse supports: features, buttons, dpi,
                   wheel mode. Read-only.
  selftest         check whisker's own wire formats and config parsing.

Run it in the foreground to watch what it does: `whisker run -v` logs every
button press, profile switch and device write; `-vv` adds raw HID++ reports.

options:
  --config <path>  config file (default \(defaultConfigPath()))
  --log <level>    error, warn, info (default), debug, trace
  -v, -vv          shorthand for --log debug and --log trace
  --stdout         setup: print a fresh config instead of writing it
  --force          setup: replace an existing config
  --yes            setup: add every missing mouse without asking
  --divert-test    probe: borrow one button per mouse for 20s, then restore
  --tap            probe: report which mouse each button event comes from

examples:
  whisker setup
  whisker setup "MX Master 3S"
  whisker probe

A mouse must be awake to answer — click a button first. Buttons whisker took
over are released when it exits; if it is killed outright, power the mouse off
and on. Editing the config is the whole interface: see the README.
"""

// MARK: - entry point
// Last on purpose: globals in main.swift initialize in source order, so the
// dispatch has to run after them.

// Under launchd stdout is a file, which means fully buffered: without this the
// log stays empty until the process dies.
setvbuf(stdout, nil, _IOLBF, 0)

let args = Array(CommandLine.arguments.dropFirst())
let options = Options(Array(args.dropFirst()))
Log.configure(options)

/// Flags each command understands. Anything else is a typo worth stopping for,
/// rather than silently doing something the user did not ask for.
let logFlags: Set<String> = ["--log", "-v", "-vv", "--verbose"]
let knownFlags: [String: Set<String>] = [
    "run": Set(["--config"]).union(logFlags),
    "setup": ["--config", "--stdout", "--force", "--yes"],
    "probe": Set(["--divert-test", "--tap"]).union(logFlags),
    "check": ["--config"],
    "reload": [],
    "selftest": [],
]

if let command = args.first, let allowed = knownFlags[command] {
    if let unknown = options.flags.subtracting(allowed).sorted().first {
        print("\(command) does not take \(unknown)")
        print("run `whisker help` for what it does take")
        exit(2)
    }
    // `whisker run setup` meant `whisker setup`: taking arguments a command has
    // no use for and starting the daemon anyway is how that turns into a
    // process that looks hung.
    if ["run", "reload", "selftest", "check"].contains(command), let extra = options.positional.first {
        print("\(command) takes no arguments — did you mean `whisker \(extra)`?")
        exit(2)
    }
}

switch args.first {
case "setup":
    setupConfig(names: options.positional, path: options.config ?? defaultConfigPath(),
               toStdout: options.flags.contains("--stdout"), force: options.flags.contains("--force"),
               assumeYes: options.flags.contains("--yes"))
case "probe" where options.flags.contains("--tap"): tapProbe()
case "probe": probe(divertTest: options.flags.contains("--divert-test"))
case "run": run(configPath: options.config ?? defaultConfigPath())
case "check": checkConfig(path: options.config ?? defaultConfigPath())
case "reload": reloadCommand()
case "selftest": selftest()
default:
    print(help)
    // Asking for help succeeded; guessing a command that does not exist did not.
    exit(["help", "--help", "-h"].contains(args.first ?? "") ? 0 : 2)
}