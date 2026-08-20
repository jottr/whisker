// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 jottr

import Foundation
import IOKit.hid

/// HID++ 2.0 transport over a Logitech receiver's vendor interface
/// (usage page 0xff00, usage 1). Report 0x10 is 7 bytes, report 0x11 is
/// 20 bytes, both counting the report ID.
enum HIDPP {
    static let short: UInt8 = 0x10
    static let long: UInt8 = 0x11
    /// Tags our requests. Opens are non-seizing, so a running G Hub / Options+
    /// — or a second whisker, which `whisker setup` next to the daemon is —
    /// talks to the same interface and we see its replies too; a distinct
    /// software ID keeps them out of our matching. Two whiskers sharing one
    /// constant is how a device name came back with its chunks interleaved.
    // ponytail: pid-derived, so two processes still collide 1 time in 15;
    // a claimed-id handshake between whiskers if that ever shows up.
    static let softwareID: UInt8 = UInt8(getpid() % 15) + 1
    static let root: UInt8 = 0x00

    struct DeviceError: Error, CustomStringConvertible {
        /// 2.0 (reply marker 0xff) and 1.0 (0x8f) errors are different namespaces.
        static let v2: [UInt8: String] = [
            0x01: "unknown", 0x02: "invalid argument", 0x03: "out of range",
            0x04: "hardware error", 0x05: "logitech internal", 0x06: "invalid feature index",
            0x07: "invalid function id", 0x08: "busy", 0x09: "unsupported",
        ]
        static let v1: [UInt8: String] = [
            0x01: "invalid subid", 0x02: "invalid address", 0x03: "invalid value",
            0x04: "connection failed", 0x05: "too many devices", 0x06: "already exists",
            0x07: "busy", 0x08: "unknown device", 0x09: "resource error",
            0x0a: "request unavailable", 0x0b: "invalid parameter value", 0x0c: "wrong pin code",
        ]
        let code: UInt8
        let marker: UInt8

        var description: String {
            let isV1 = marker == 0x8f
            let name = (isV1 ? Self.v1 : Self.v2)[code] ?? "?"
            return "HID++ \(isV1 ? "1.0" : "2.0") error 0x\(hex(code)) (\(name))"
        }
    }

    struct Timeout: Error, CustomStringConvertible {
        var description: String { "no response" }
    }

    static func encode(index: UInt8, feature: UInt8, function: UInt8,
                       params: [UInt8], forceLong: Bool = false) -> [UInt8] {
        precondition(params.count <= 16, "HID++ payload is at most 16 bytes")
        let useLong = forceLong || params.count > 3
        var report: [UInt8] = [useLong ? long : short, index, feature, function << 4 | softwareID]
        report += params
        report += [UInt8](repeating: 0, count: (useLong ? 20 : 7) - report.count)
        return report
    }

    /// Payload of a reply to (index, feature, function); nil if unrelated,
    /// throws if the device answered with an error. HID++ 1.0 (0x8f) and 2.0
    /// (0xff) errors share the same layout in bytes 3..5.
    static func match(_ report: [UInt8], index: UInt8, feature: UInt8, function: UInt8) throws -> [UInt8]? {
        guard report.count >= 7, report[1] == index else { return nil }
        let fn = function << 4 | softwareID
        if report[2] == 0xff || report[2] == 0x8f {
            guard report[3] == feature, report[4] == fn else { return nil }
            throw DeviceError(code: report[5], marker: report[2])
        }
        guard report[2] == feature, report[3] == fn else { return nil }
        return Array(report[4...])
    }
}

func hex(_ v: UInt8) -> String { String(format: "%02x", v) }
func hex(_ v: UInt16) -> String { String(format: "%04x", v) }

/// One opened vendor interface. Non-seizing: whisker never takes exclusive
/// control of the mouse.
final class HIDPPInterface {
    let device: IOHIDDevice
    let productID: UInt16
    /// Whether macOS handed us the report ID inside the buffer. Recorded so
    /// phase 2 can drop the heuristic in the input callback.
    private(set) var reportIDInBuffer: Bool?
    private var inbox: [[UInt8]] = []
    /// Reports that arrived while a request was waiting for its own answer:
    /// button events and 0x41 connection notices, which used to be thrown away
    /// — a press during a scan vanished, and a mouse that woke mid-scan kept
    /// its buttons undiverted until the next reconnect.
    private var deferred: [[UInt8]] = []
    private let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)

    init?(_ device: IOHIDDevice) {
        self.device = device
        self.productID = UInt16(truncatingIfNeeded: IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int ?? 0)
        guard IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else { return nil }
        IOHIDDeviceRegisterInputReportCallback(device, buffer, 64, { context, _, _, _, reportID, report, length in
            guard let context, length > 0 else { return }
            let iface = Unmanaged<HIDPPInterface>.fromOpaque(context).takeUnretainedValue()
            var bytes = Array(UnsafeBufferPointer(start: report, count: Int(length)))
            let id = UInt8(truncatingIfNeeded: reportID)
            // Device indices are 0x01-0x06 and 0xff, so they never collide with
            // a report ID; if byte 0 isn't the ID, macOS stripped it.
            let included = bytes[0] == id
            if !included { bytes.insert(id, at: 0) }
            iface.reportIDInBuffer = included
            iface.inbox.append(bytes)
        }, Unmanaged.passUnretained(self).toOpaque())
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
    }

    deinit {
        // Assumes deinit on the thread that scheduled the device — true while
        // whisker is single-threaded.
        IOHIDDeviceRegisterInputReportCallback(device, buffer, 64, nil, nil)
        IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        buffer.deallocate()
    }

    // ponytail: synchronous request/response — one in flight, runloop-pumped.
    // Notifications that land meanwhile are parked rather than dropped; a real
    // queue only matters if two requests ever need to overlap.
    func request(index: UInt8, feature: UInt8, function: UInt8, params: [UInt8] = [],
                 forceLong: Bool = false, timeout: TimeInterval = 0.4) throws -> [UInt8] {
        let out = HIDPP.encode(index: index, feature: feature, function: function,
                               params: params, forceLong: forceLong)
        // Anything already queued belongs to the dispatcher, not to this reply.
        park(inbox)
        inbox.removeAll()
        let rc = out.withUnsafeBufferPointer {
            IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(out[0]), $0.baseAddress!, $0.count)
        }
        guard rc == kIOReturnSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(rc),
                          userInfo: [NSLocalizedDescriptionKey: "SetReport failed (0x\(String(rc, radix: 16)))"])
        }
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            while !inbox.isEmpty {
                let report = inbox.removeFirst()
                Log.trace("rx \(report.map(hex).joined(separator: " "))")
                if let payload = try HIDPP.match(report, index: index, feature: feature, function: function) {
                    return payload
                }
                park([report])
            }
            CFRunLoopRunInMode(.defaultMode, 0.02, true)
        } while Date() < deadline
        throw HIDPP.Timeout()
    }

    /// Hand every buffered report to `sink`, oldest first. Pump the runloop
    /// separately — one runloop feeds every open interface.
    func drain(_ sink: ([UInt8]) -> Void) {
        while !deferred.isEmpty { sink(deferred.removeFirst()) }
        while !inbox.isEmpty { sink(inbox.removeFirst()) }
    }

    /// Keep a report for the dispatcher. Commands that never drain (probe,
    /// setup) would otherwise grow this for as long as they run.
    private func park(_ reports: [[UInt8]]) {
        deferred += reports
        if deferred.count > 64 { deferred.removeFirst(deferred.count - 64) }
    }

    /// Feature index for a feature ID, or nil if the device does not have it.
    func featureIndex(_ id: UInt16, index: UInt8) throws -> UInt8? {
        let payload = try request(index: index, feature: HIDPP.root, function: 0,
                                  params: [UInt8(id >> 8), UInt8(id & 0xff)])
        guard let first = payload.first, first != 0 else { return nil }
        return first
    }
}

/// Kept alive for the process: it owns the matching and the device refs.
private let hidManager: IOHIDManager = {
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    IOHIDManagerSetDeviceMatching(manager, [
        kIOHIDVendorIDKey: 0x046d,
        kIOHIDPrimaryUsagePageKey: 0xff00,
        kIOHIDPrimaryUsageKey: 0x0001,
    ] as CFDictionary)
    IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    return manager
}()

/// Every Logitech vendor interface currently attached, ordered by product ID.
func vendorInterfaces() -> [IOHIDDevice] {
    let devices = (IOHIDManagerCopyDevices(hidManager) as NSSet?)?.allObjects as? [IOHIDDevice] ?? []
    return devices.sorted {
        (IOHIDDeviceGetProperty($0, kIOHIDProductIDKey as CFString) as? Int ?? 0)
            < (IOHIDDeviceGetProperty($1, kIOHIDProductIDKey as CFString) as? Int ?? 0)
    }
}