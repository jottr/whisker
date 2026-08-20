// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 jottr

import Foundation

// MARK: - what whisker is allowed to write

/// The only writes whisker may ever perform, as (feature, function) pairs.
/// A whole feature is not a safe unit: 0x8100 exposes profile-flash writes
/// (writeSector/endWrite) right next to the volatile mode set, and 0x00d0 is
/// firmware update. Everything here lives in volatile RAM, so powering the
/// mouse off and on undoes all of it.
let writeAllowlist: [UInt16: Set<UInt8>] = [
    0x1b04: [3],  // setCidReporting
    0x2201: [3],  // setSensorDpi
    0x2110: [1],  // setRatchetControlMode
    0x8100: [1],  // setOnboardMode — *not* the memory functions
]

/// Every device write goes through here. A call for something outside the
/// allowlist is a bug in whisker, not a runtime condition, so it traps rather
/// than returning an error someone could ignore.
@discardableResult
func write(_ iface: HIDPPInterface, index: UInt8, featureID: UInt16, featureIndex: UInt8,
           function: UInt8, params: [UInt8]) throws -> [UInt8] {
    precondition(writeAllowlist[featureID]?.contains(function) == true,
                 "0x\(hex(featureID)) function \(function) is not on the write allowlist")
    return try iface.request(index: index, feature: featureIndex, function: function, params: params)
}

// MARK: - divert

/// 0x1b04 setCidReporting params. Each capability bit is paired with a
/// "change" bit one to its left: divert = 0x01, change-divert = 0x02.
func divertParams(cid: UInt16, on: Bool) -> [UInt8] {
    [UInt8(cid >> 8), UInt8(cid & 0xff), on ? 0x03 : 0x02, 0, 0, 0]
}

struct DivertTarget {
    let iface: HIDPPInterface
    let index: UInt8
    let feature: UInt8
    let cid: UInt16
}

/// Everything currently diverted, so exit paths can put it all back. Divert is
/// device state that outlives the process: whatever is left here when whisker
/// is SIGKILLed stays dead until the mouse is power-cycled.
var diverted: [DivertTarget] = []

func setDivert(_ target: DivertTarget, on: Bool) throws {
    try write(target.iface, index: target.index, featureID: 0x1b04, featureIndex: target.feature,
              function: 3, params: divertParams(cid: target.cid, on: on))
}

func divert(_ target: DivertTarget) throws {
    try setDivert(target, on: true)
    diverted.append(target)
}

func restoreDiverts() {
    for target in diverted { try? setDivert(target, on: false) }
    diverted.removeAll()
}

// MARK: - device state

enum SmartShift: Equatable {
    case freewheel
    case ratchet(UInt8)  // threshold
}

struct DeviceState: Equatable {
    var dpi: UInt16?
    var smartshift: SmartShift?

    /// Self where set, `base` elsewhere — how an app profile layers over the
    /// defaults, and how both layer over what the mouse had at startup.
    func over(_ base: DeviceState) -> DeviceState {
        DeviceState(dpi: dpi ?? base.dpi, smartshift: smartshift ?? base.smartshift)
    }
}

/// 0x2201 getSensorDpi for sensor 0.
func readDPI(_ iface: HIDPPInterface, index: UInt8, feature: UInt8) -> UInt16? {
    guard let payload = try? iface.request(index: index, feature: feature, function: 2, params: [0]),
          payload.count >= 3
    else { return nil }
    return UInt16(payload[1]) << 8 | UInt16(payload[2])
}

func writeDPI(_ iface: HIDPPInterface, index: UInt8, feature: UInt8, dpi: UInt16) throws {
    try write(iface, index: index, featureID: 0x2201, featureIndex: feature,
              function: 3, params: [0, UInt8(dpi >> 8), UInt8(dpi & 0xff)])
}

/// 0x2110 getRatchetControlMode: mode 1 = freewheel, 2 = ratchet. The threshold
/// comes back even while freewheeling, and it has to be captured then too —
/// otherwise restoring the mode alone leaves whisker's threshold behind for the
/// next time the user flicks the wheel back into ratchet.
func readSmartShift(_ iface: HIDPPInterface, index: UInt8, feature: UInt8) -> (mode: UInt8, threshold: UInt8)? {
    guard let payload = try? iface.request(index: index, feature: feature, function: 0),
          payload.count >= 2
    else { return nil }
    return (payload[0], payload[1])
}

func writeSmartShift(_ iface: HIDPPInterface, index: UInt8, feature: UInt8,
                     mode: UInt8, threshold: UInt8) throws {
    // A zero byte means "leave this one alone".
    try write(iface, index: index, featureID: 0x2110, featureIndex: feature,
              function: 1, params: [mode, threshold, 0])
}

func writeSmartShift(_ iface: HIDPPInterface, index: UInt8, feature: UInt8, _ value: SmartShift) throws {
    switch value {
    case .freewheel: try writeSmartShift(iface, index: index, feature: feature, mode: 1, threshold: 0)
    case .ratchet(let threshold): try writeSmartShift(iface, index: index, feature: feature,
                                                      mode: 2, threshold: threshold)
    }
}

/// 0x8100 onboard mode: 1 = onboard profiles drive the mouse, 2 = host.
func readOnboardMode(_ iface: HIDPPInterface, index: UInt8, feature: UInt8) -> UInt8? {
    (try? iface.request(index: index, feature: feature, function: 2))?.first
}

func writeOnboardMode(_ iface: HIDPPInterface, index: UInt8, feature: UInt8, mode: UInt8) throws {
    try write(iface, index: index, featureID: 0x8100, featureIndex: feature, function: 1, params: [mode])
}

// MARK: - putting it all back

/// Restores for volatile state whisker changed, keyed by device slot so a
/// device that goes away can drop its own.
var restorers: [String: () -> Void] = [:]

func restoreAll() {
    // Synthetic input first: a key or button whisker is holding must not
    // outlive it, or the desktop is left with a stuck modifier.
    releaseSynthetic()
    for restore in restorers.values { restore() }
    restorers.removeAll()
    restoreDiverts()
}

/// Signals are handled from a dispatch source: a POSIX handler may not do
/// runloop-pumped HID I/O, and its restrictions make anything useful illegal.
func signalSource(_ sig: Int32, handler: @escaping () -> Void) -> DispatchSourceSignal {
    signal(sig, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    source.setEventHandler(handler: handler)
    source.resume()
    return source
}

/// atexit never runs on SIGKILL, which is why divert state can outlive
/// whisker and why a power cycle is the documented recovery.
func restoreOnSignal() -> [DispatchSourceSignal] {
    [SIGINT, SIGTERM].map { sig in
        signalSource(sig) {
            restoreAll()
            Log.info("restored")
            exit(0)
        }
    }
}

// MARK: - dpi steps

/// What 0x2201 getSensorDpiList says a sensor accepts: single values, ranges,
/// or both. A word with 0xe000 set is not a DPI — it is the step of the range
/// between its neighbours, so [200, 0xe032, 4000] means 200 to 4000 by 50.
struct DPISteps: Equatable {
    var values: [UInt16] = []
    var ranges: [Range] = []

    struct Range: Equatable {
        let min: UInt16
        let step: UInt16
        let max: UInt16
    }

    var isEmpty: Bool { values.isEmpty && ranges.isEmpty }

    func contains(_ dpi: UInt16) -> Bool {
        if values.contains(dpi) { return true }
        return ranges.contains { range in
            range.step > 0 && dpi >= range.min && dpi <= range.max
                && (dpi - range.min) % range.step == 0
        }
    }

    /// Short enough to sit in a config comment.
    var summary: String {
        (ranges.map { "\($0.min)-\($0.max) by \($0.step)" } + values.map(String.init))
            .joined(separator: ", ")
    }
}

/// The payload of getSensorDpiList: sensor index, then 16-bit words until a
/// zero. A step marker applies to the value before and after it.
func parseDPIList(_ payload: [UInt8]) -> DPISteps {
    let words = stride(from: 1, to: payload.count - 1, by: 2)
        .map { UInt16(payload[$0]) << 8 | UInt16(payload[$0 + 1]) }
        .prefix { $0 != 0 }
    var steps = DPISteps()
    var index = words.startIndex
    while index < words.endIndex {
        let word = words[index]
        // A marker needs a value on each side; a truncated list drops it.
        if word & 0xe000 == 0xe000 {
            if let start = steps.values.popLast(), index + 1 < words.endIndex {
                steps.ranges.append(.init(min: start, step: word & 0x1fff, max: words[index + 1]))
                index += 2
                continue
            }
            index += 1
            continue
        }
        steps.values.append(word)
        index += 1
    }
    return steps
}

/// 0x2201 getSensorDpiList for sensor 0. Read-only.
// ponytail: sensor 0 only, like every other 0x2201 call here; mice with more
// than one sensor need a sensor index in the config first.
func readDPISteps(_ iface: HIDPPInterface, index: UInt8, feature: UInt8) -> DPISteps? {
    guard let payload = try? iface.request(index: index, feature: feature, function: 1, params: [0])
    else { return nil }
    let steps = parseDPIList(payload)
    return steps.isEmpty ? nil : steps
}