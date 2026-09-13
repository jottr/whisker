// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 jottr

import CoreGraphics
import Foundation

/// macOS button numbers for the extra mouse buttons, in whisker's vocabulary.
/// Anything beyond these is bindable as `button<n>`, so a mouse with more of
/// them needs no table entry.
let tapButtonNames: [Int64: String] = [2: "middle", 3: "back", 4: "forward"]

func tapName(for button: Int64) -> String { tapButtonNames[button] ?? "button\(button)" }

/// A CGEventTap for buttons that cannot be diverted over HID++ (the G305's).
/// It suppresses the physical button and posts the bound action instead, and
/// retypes movement into drags while a synthetic button is held — the one job
/// that genuinely needs a tap, since an app doing CAD orbit follows drag events
/// rather than button state.
final class EventTap {
    /// Physical (sender, button) -> what to do, or nil to leave it alone.
    private let decide: (_ sender: Int64, _ button: Int64) -> Action?
    /// Which mouse a sender is, for logging only.
    private let describe: (_ sender: Int64) -> String
    private var port: CFMachPort?
    private var latched: [Int64: () -> Void] = [:]

    init?(decide: @escaping (_ sender: Int64, _ button: Int64) -> Action?,
          describe: @escaping (_ sender: Int64) -> String) {
        self.decide = decide
        self.describe = describe
        let mask = (1 << CGEventType.otherMouseDown.rawValue)
            | (1 << CGEventType.otherMouseUp.rawValue)
            | (1 << CGEventType.mouseMoved.rawValue)
            | (1 << CGEventType.otherMouseDragged.rawValue)
            // Watched so they can be seen, never bound: whisker remapping the
            // left button is how a machine becomes unusable.
            | (1 << CGEventType.leftMouseDown.rawValue)
            | (1 << CGEventType.leftMouseUp.rawValue)
            | (1 << CGEventType.rightMouseDown.rawValue)
            | (1 << CGEventType.rightMouseUp.rawValue)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                return Unmanaged<EventTap>.fromOpaque(refcon).takeUnretainedValue().handle(type, event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return nil }
        self.port = port
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    /// Runs on the tap's callback: no blocking work here, so no HID++ I/O.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // macOS kills a tap whose callback is too slow, and everything it
            // would have handled is simply gone until it is re-enabled. Worth
            // saying out loud: silently dropped presses look like a mouse that
            // is not being seen at all.
            Log.warn("event tap disabled by \(type == .tapDisabledByTimeout ? "timeout" : "user input")"
                     + " — re-enabling; presses in the meantime were passed through untouched")
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return pass

        case .mouseMoved, .otherMouseDragged:
            // Retype movement into a drag of the button whisker is holding, so
            // an app that follows drags (CAD orbit) sees one. Both types have
            // to be handled: suppressing a button-down at the CGEvent layer
            // does not clear the *physical* button, so macOS keeps emitting
            // drags for it — while a button diverted over HID++ was never
            // physically pressed as far as macOS knows, and its movement
            // arrives as plain mouseMoved.
            guard let button = heldButtons.last,
                  event.getIntegerValueField(.eventSourceUserData) != whiskerStamp
            else { return pass }
            event.type = .otherMouseDragged
            event.setIntegerValueField(.mouseEventButtonNumber, value: button)
            return pass

        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp:
            // Observed only, and only at trace: these are the events a person
            // generates hundreds of times an hour.
            if Log.level >= .trace {
                let side = type == .leftMouseDown || type == .leftMouseUp ? "left" : "right"
                let updown = type == .leftMouseDown || type == .rightMouseDown ? "down" : "up"
                Log.trace("tap: \(side) \(updown) from \(describe(event.getIntegerValueField(senderField)))")
            }
            return pass

        case .otherMouseDown, .otherMouseUp:
            let button = event.getIntegerValueField(.mouseEventButtonNumber)
            // Our own synthetic events go straight through, or we would remap
            // the thing we just posted.
            guard event.getIntegerValueField(.eventSourceUserData) != whiskerStamp else {
                Log.trace("tap: our own button \(button) \(type == .otherMouseDown ? "down" : "up")")
                return pass
            }
            if type == .otherMouseDown {
                let sender = event.getIntegerValueField(senderField)
                guard let action = decide(sender, button) else { return pass }
                latched[button] = action.press()
                return nil
            }
            // Only swallow the release of a press we swallowed.
            guard let release = latched.removeValue(forKey: button) else {
                Log.trace("tap: button \(button) up, not ours")
                return pass
            }
            Log.debug("tap: button \(button) released")
            release()
            return nil

        default:
            return pass
        }
    }
}

/// The HID sender field: it carries the IOKit registry ID of the service the
/// event came from, which is how a physical button is attributed to one mouse.
/// It has no public constant.
let senderField = CGEventField(rawValue: 87)!

/// Sender IDs each receiver can produce, keyed by product ID. The sender is
/// not the HID interface itself but a service beneath it (the event driver
/// macOS attaches), so the whole subtree counts as "this receiver".
func senderIDs() -> [UInt16: Set<Int64>] {
    let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    IOHIDManagerSetDeviceMatching(manager, [
        kIOHIDVendorIDKey: 0x046d,
        kIOHIDPrimaryUsagePageKey: kHIDPage_GenericDesktop,
        kIOHIDPrimaryUsageKey: kHIDUsage_GD_Mouse,
    ] as CFDictionary)
    // Never opened: matching alone populates the device set, and the registry
    // ID is a property of the service, not of an open handle. Opening a mouse
    // is what makes macOS demand Input Monitoring — and since this runs on
    // every attach and detach, it re-asked every time a device appeared.
    var ids: [UInt16: Set<Int64>] = [:]
    for device in (IOHIDManagerCopyDevices(manager) as NSSet?)?.allObjects as? [IOHIDDevice] ?? [] {
        let product = UInt16(truncatingIfNeeded: IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? Int ?? 0)
        ids[product, default: []].formUnion(registrySubtree(IOHIDDeviceGetService(device)))
    }
    return ids
}

private func registrySubtree(_ service: io_service_t) -> [Int64] {
    var registryID: UInt64 = 0
    var ids: [Int64] = []
    if IORegistryEntryGetRegistryEntryID(service, &registryID) == KERN_SUCCESS {
        ids.append(Int64(bitPattern: registryID))
    }
    var iterator: io_iterator_t = 0
    guard IORegistryEntryGetChildIterator(service, kIOServicePlane, &iterator) == KERN_SUCCESS else { return ids }
    defer { IOObjectRelease(iterator) }
    while case let child = IOIteratorNext(iterator), child != 0 {
        ids += registrySubtree(child)
        IOObjectRelease(child)
    }
    return ids
}
