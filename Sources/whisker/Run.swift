import AppKit
import Foundation

final class Mouse {
    let iface: HIDPPInterface
    let index: UInt8
    let alias: String
    let name: String
    /// 0x1b04 feature index — also how notifications from this mouse are recognised.
    let feature: UInt8
    var pressed: Set<UInt16> = []
    var latched: [UInt16: () -> Void] = [:]

    init(iface: HIDPPInterface, index: UInt8, alias: String, name: String, feature: UInt8) {
        self.iface = iface
        self.index = index
        self.alias = alias
        self.name = name
        self.feature = feature
    }
}

/// Diverted buttons in, synthetic events out. No event tap: a diverted button
/// never becomes a CGEvent in the first place, and the notification carries the
/// device index, so per-mouse identity is free.
final class Runner {
    private let path: String
    private let interfaces: [HIDPPInterface]
    private var config: Config
    private var mice: [Mouse] = []
    private var configStamp: Date?
    private var nextScan = Date.distantPast
    /// Devices no alias matches. Without this, every scan re-reads the name of
    /// every mouse whisker does not manage.
    private var ignored: Set<String> = []

    init(path: String, config: Config, interfaces: [HIDPPInterface]) {
        self.path = path
        self.config = config
        self.interfaces = interfaces
        self.configStamp = modified(path)
    }

    func loop() -> Never {
        while true {
            if Date() >= nextScan {
                nextScan = Date().addingTimeInterval(3)
                reloadIfChanged()
                attach()
            }
            for iface in interfaces {
                iface.drain { handle($0, from: iface) }
            }
            CFRunLoopRunInMode(.defaultMode, 0.02, true)
        }
    }

    // MARK: attaching

    private func attach() {
        for iface in interfaces {
            for index in UInt8(1)...6 {
                let slot = "\(ObjectIdentifier(iface))-\(index)"
                if ignored.contains(slot) { continue }
                if mice.contains(where: { $0.iface === iface && $0.index == index }) { continue }
                guard case .device = ping(iface, index), let name = deviceName(iface, index) else { continue }
                guard let alias = config.mice.first(where: { name.localizedCaseInsensitiveContains($0.value) })?.key
                else {
                    ignored.insert(slot)
                    continue
                }
                guard let feature = try? iface.featureIndex(0x1b04, index: index) else {
                    print("\(name): no 0x1b04, cannot divert — it needs the event tap (phase 4)")
                    ignored.insert(slot)
                    continue
                }
                let mouse = Mouse(iface: iface, index: index, alias: alias, name: name, feature: feature)
                divertConfigured(mouse)
                mice.append(mouse)
            }
        }
    }

    private func divertConfigured(_ mouse: Mouse) {
        let available = controls(mouse.iface, index: mouse.index, feature: mouse.feature)
        var done: [String] = []
        for button in config.buttons(alias: mouse.alias).sorted() {
            guard let cid = cidsByName[button] else { continue }
            guard let control = available.first(where: { $0.cid == cid }), control.divertable else {
                print("\(mouse.name): \(button) cannot be diverted on this mouse")
                continue
            }
            guard divertAllowlist.contains(cid) else {
                print("\(mouse.name): \(button) is not on the divert allowlist")
                continue
            }
            do {
                try divert(DivertTarget(iface: mouse.iface, index: mouse.index,
                                        feature: mouse.feature, cid: cid))
                done.append(button)
            } catch {
                print("\(mouse.name): diverting \(button) failed: \(error)")
            }
        }
        print("\(mouse.name) → \(mouse.alias) (device \(mouse.index)): "
              + (done.isEmpty ? "nothing diverted" : done.joined(separator: ", ")))
    }

    private func detach(iface: HIDPPInterface, index: UInt8) {
        for mouse in mice where mouse.iface === iface && mouse.index == index {
            for release in mouse.latched.values { release() }
        }
        // The device is gone, so its divert state went with it; drop the
        // bookkeeping rather than trying to restore what cannot be reached.
        diverted.removeAll { $0.iface === iface && $0.index == index }
        mice.removeAll { $0.iface === iface && $0.index == index }
    }

    // MARK: reports

    private func handle(_ report: [UInt8], from iface: HIDPPInterface) {
        guard report.count >= 7 else { return }
        // HID++ 1.0 device-connection notification: re-attach and re-divert,
        // since a mouse that slept or reconnected has lost its divert state.
        if report[0] == HIDPP.short, report[2] == 0x41 {
            detach(iface: iface, index: report[1])
            nextScan = .distantPast
            return
        }
        guard report[3] == 0x00,
              let mouse = mice.first(where: {
                  $0.iface === iface && $0.index == report[1] && $0.feature == report[2]
              })
        else { return }

        let now = Set(stride(from: 4, to: report.count - 1, by: 2)
            .map { UInt16(report[$0]) << 8 | UInt16(report[$0 + 1]) }
            .filter { $0 != 0 })
        for cid in now.subtracting(mouse.pressed) { press(mouse, cid) }
        for cid in mouse.pressed.subtracting(now) { release(mouse, cid) }
        mouse.pressed = now
    }

    private func press(_ mouse: Mouse, _ cid: UInt16) {
        guard let button = controlNames[cid] else { return }
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let bound = config.action(bundleID: bundleID, alias: mouse.alias, button: button)
        let action = bound ?? nativeFallback(cid)
        if debugReports {
            print("\(mouse.alias) \(button) → \(bound == nil ? "native" : "bound") in \(bundleID ?? "?")")
        }
        mouse.latched[cid] = action?.press()
    }

    private func release(_ mouse: Mouse, _ cid: UInt16) {
        mouse.latched.removeValue(forKey: cid)?()
    }

    // MARK: config

    private func reloadIfChanged() {
        guard let stamp = modified(path), stamp != configStamp else { return }
        configStamp = stamp
        do {
            config = try loadConfig(path)
            report(config.problems)
            // Re-divert from scratch: the set of configured buttons may have changed.
            restoreDiverts()
            mice.removeAll()
            ignored.removeAll()
            print("config reloaded")
        } catch {
            print("config unchanged — reload failed: \(error.localizedDescription)")
        }
    }
}

/// A button diverted for one app is dead in every other app unless something
/// is put back; the equivalent physical button is the closest thing.
func nativeFallback(_ cid: UInt16) -> Action? {
    switch cid {
    case 0x52: return .button(.center, [])
    case 0x53: return CGMouseButton(rawValue: 3).map { .button($0, []) }
    case 0x56: return CGMouseButton(rawValue: 4).map { .button($0, []) }
    default: return nil
    }
}

func modified(_ path: String) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
}

func report(_ problems: [String]) {
    for problem in problems { print("config: \(problem)") }
}

func run(configPath: String) -> Never {
    let config: Config
    do {
        config = try loadConfig(configPath)
    } catch {
        print("config: \(configPath): \(error.localizedDescription)")
        exit(1)
    }
    report(config.problems)

    let interfaces = vendorInterfaces().compactMap(HIDPPInterface.init)
    guard !interfaces.isEmpty else {
        print("no Logitech receiver found")
        exit(1)
    }
    if !AXIsProcessTrusted() {
        print("warning: no Accessibility grant, so synthetic events will be dropped —")
        print("         add the app running whisker under Privacy & Security > Accessibility")
    }

    let sources = restoreOnSignal()
    defer { sources.forEach { $0.cancel() } }
    print("whisker: \(configPath)")
    Runner(path: configPath, config: config, interfaces: interfaces).loop()
}
