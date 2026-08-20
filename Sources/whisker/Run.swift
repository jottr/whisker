// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 jottr

import AppKit
import Foundation

/// Features whisker knows how to use. Everything else on the device is
/// ignored, including everything that can write flash.
let usedFeatures: [UInt16] = [0x1b04, 0x2201, 0x2110, 0x8100]

final class Mouse {
    let iface: HIDPPInterface
    let index: UInt8
    let alias: String
    let name: String
    let slot: String
    /// feature id -> feature index.
    let features: [UInt16: UInt8]

    var pressed: Set<UInt16> = []
    var latched: [UInt16: () -> Void] = [:]
    /// What the mouse had when whisker attached: the floor every profile
    /// layers over, and what exit puts back.
    var baseline = DeviceState()
    var applied = DeviceState()
    /// A profile that arrived while a button was held, applied on release.
    var pending: DeviceState?
    /// Raw SmartShift bytes at attach: the mode alone is not enough to put
    /// back, since the threshold survives a mode change.
    var baselineSmartShift: (mode: UInt8, threshold: UInt8)?
    /// Onboard mode before whisker forced host mode, if it did.
    var onboardRestore: UInt8?

    init(iface: HIDPPInterface, index: UInt8, alias: String, name: String,
         slot: String, features: [UInt16: UInt8]) {
        self.iface = iface
        self.index = index
        self.alias = alias
        self.name = name
        self.slot = slot
        self.features = features
    }
}

/// Diverted buttons in, synthetic events out, device state following the
/// frontmost app. No event tap: a diverted button never becomes a CGEvent in
/// the first place, and the notification carries the device index, so
/// per-mouse identity is free.
final class Runner {
    private let path: String
    private let interfaces: [HIDPPInterface]
    private var config: Config
    private var mice: [Mouse] = []
    private var configStamp: Date?
    private var nextScan = Date.distantPast
    /// How long to wait before looking for mice again. Backs off while nothing
    /// changes, so an idle whisker is genuinely idle; a device announcing
    /// itself (0x41) resets it.
    private var scanInterval: TimeInterval = 3
    private var frontmost: String?
    private var tap: EventTap?
    /// CGEvent sender ID -> alias, for buttons that arrive as ordinary events
    /// because the mouse cannot divert them.
    private var senderAliases: [Int64: String] = [:]
    /// Devices no alias matches. Without this, every scan re-reads the name of
    /// every mouse whisker does not manage.
    private var ignored: Set<String> = []
    private var watcher: ConfigWatcher?
    private var hangup: DispatchSourceSignal?
    /// Every Logitech sender, mapped to the receiver it belongs to, so an
    /// event from a mouse no config section claims can say so instead of
    /// looking like a mystery.
    private var senderReceivers: [Int64: UInt16] = [:]
    /// Senders already reported as unresolvable, so a mouse nobody configured
    /// costs one registry walk rather than one per click.
    private var unresolved: Set<Int64> = []
    private var remapSenders = false

    init(path: String, config: Config, interfaces: [HIDPPInterface]) {
        self.path = path
        self.config = config
        self.interfaces = interfaces
        self.configStamp = modified(path)
    }

    func loop() -> Never {
        // Attach before the tap exists, or the first press arrives with no
        // sender map to resolve it against and gets passed through.
        attach()
        watcher = ConfigWatcher(path: path) { [weak self] in self?.reload() }
        hangup = signalSource(SIGHUP) { [weak self] in
            Log.info("reload requested")
            self?.reload(force: true)
        }
        // The tap covers buttons no mouse can divert, and retypes movement
        // into drags while a synthetic button is held. Both need Accessibility.
        // Prompting also puts whisker in the Accessibility list (switched off),
        // which beats making the user drag a binary out of a hidden directory.
        let trusted = AXIsProcessTrustedWithOptions(
            [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
        if !trusted {
            // Without this there is no tap, so buttons that cannot be diverted
            // do nothing and never even appear in the log — which looks like
            // whisker not seeing the mouse at all.
            Log.error("NO ACCESSIBILITY GRANT — buttons that cannot be diverted will be ignored, "
                      + "and no synthetic keys or clicks can be posted")
            Log.error("grant it to \(CommandLine.arguments.first ?? "this binary") in System Settings "
                      + "> Privacy & Security > Accessibility")
            // The grant follows the code signature, and a rebuilt binary has a
            // new one unless it is signed with a stable identity.
            Log.error("a rebuild invalidates the grant unless WHISKER_SIGN_IDENTITY is set — see the README")
        }
        if trusted {
            tap = EventTap { [weak self] sender, button in
                guard let self else { return nil }
                let alias = senderAliases[sender]
                let name = tapName(for: button)
                let action = alias.flatMap {
                    self.config.action(bundleID: self.frontmost, alias: $0, button: name)
                }
                Log.debug("tap: button \(name) from \(deviceLabel(sender)) "
                          + "→ \(action == nil ? "passed through, whisker does not bind it" : "bound")")
                // Genuinely unknown senders — not one of the receivers we know
                // about — may mean the map went stale, so rebuild it once.
                if alias == nil, senderReceivers[sender] == nil, unresolved.insert(sender).inserted {
                    remapSenders = true
                }
                return action
            } describe: { [weak self] sender in
                self?.deviceLabel(sender) ?? "an unknown device"
            }
            if tap == nil { Log.error("event tap could not be created") }
        }
        observeFrontmostApp()
        // It is a daemon: it holds the diverted buttons and the device state
        // for as long as it runs, and puts them back when it stops. Saying so
        // is the difference between "running" and "hung".
        Log.info("running — reloads when you save the config, ctrl-c to stop")

        while true {
            if Date() >= nextScan {
                // The watcher does the real work; this is the backstop for an
                // edit it could miss, and costs one stat on a tick that is
                // already scanning for mice.
                reload()
                let before = mice.count
                attach()
                scanInterval = mice.count == before ? min(scanInterval * 2, 30) : 3
                nextScan = Date().addingTimeInterval(scanInterval)
                // A mouse can also wake without announcing itself, so the
                // frontmost app is re-read here as a cheap backstop.
                updateFrontmost(NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
            }
            if remapSenders {
                remapSenders = false
                mapSenders()
            }
            for iface in interfaces {
                iface.drain { handle($0, from: iface) }
            }
            // Blocks until something actually happens — a HID report, an app
            // switch, the config watcher, a signal — or until the next scan is
            // due. Nothing here wakes on a timer of its own.
            CFRunLoopRunInMode(.defaultMode, max(0.05, nextScan.timeIntervalSinceNow), true)
        }
    }

    // MARK: frontmost app

    /// macOS says when the frontmost app changes, so whisker does not have to
    /// keep asking. This is what selects the profile for device state; button
    /// bindings read the frontmost app at press time instead, so a stale value
    /// here can never mis-bind a click.
    private func observeFrontmostApp() {
        frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.updateFrontmost(app?.bundleIdentifier, source: "event")
        }
    }

    private func updateFrontmost(_ bundleID: String?, source: String = "poll") {
        guard bundleID != frontmost else { return }
        frontmost = bundleID
        Log.debug("frontmost (\(source)): \(bundleID ?? "?")")
        for mouse in mice { applyState(mouse) }
    }

    // MARK: attaching

    private func attach() {
        let before = mice.count
        dropUnreachable()
        attachNew()
        if mice.count != before { mapSenders() }
    }

    /// A mouse that slept wakes up with its buttons no longer diverted and its
    /// dpi and wheel back to their own defaults. The wake notice that would say
    /// so is not something to rely on — it is one report on a bus whisker does
    /// not own — so the mice already held get pinged, and one that does not
    /// answer is dropped for `attachNew` to set up again from scratch.
    private func dropUnreachable() {
        for mouse in mice where !reachable(mouse) {
            Log.info("\(mouse.name): stopped answering — re-diverting it when it is back")
            detach(iface: mouse.iface, index: mouse.index)
            // It is asleep, not gone for good: look again soon rather than at
            // the backed-off interval, so waking it does not mean waiting.
            scanInterval = 3
            nextScan = .distantPast
        }
    }

    /// Twice, because one lost round trip on a busy bus is not a sleeping mouse
    /// — and dropping a live one costs it its diversion until the next scan.
    private func reachable(_ mouse: Mouse) -> Bool {
        for _ in 1...2 {
            if case .device = ping(mouse.iface, mouse.index) { return true }
        }
        return false
    }

    /// Which mouse a tap event came from. The sender field identifies the
    /// receiver's service subtree, not the paired device, so this is only
    /// unambiguous while one configured mouse sits on a receiver — true for a
    /// Lightspeed dongle, and for a Unifying receiver with one configured mouse.
    /// What to call the mouse an event came from: its alias if the config
    /// claims it, otherwise the receiver, so "not configured" is legible.
    private func deviceLabel(_ sender: Int64) -> String {
        if let alias = senderAliases[sender] { return alias }
        if let product = senderReceivers[sender] {
            return "046d:\(hex(product)), which no [mouse.*] section matches"
        }
        return "an unknown device"
    }

    private func mapSenders() {
        let senders = senderIDs()
        senderReceivers = senders.reduce(into: [:]) { map, entry in
            for id in entry.value { map[id] = entry.key }
        }
        unresolved.removeAll()
        var aliasesByReceiver: [UInt16: Set<String>] = [:]
        for mouse in mice { aliasesByReceiver[mouse.iface.productID, default: []].insert(mouse.alias) }
        senderAliases = [:]
        for (product, aliases) in aliasesByReceiver {
            guard aliases.count == 1, let alias = aliases.first else {
                print("receiver 046d:\(hex(product)) has \(aliases.count) configured mice, so its "
                      + "undivertable buttons cannot be told apart; they are left alone")
                continue
            }
            for id in senders[product] ?? [] { senderAliases[id] = alias }
        }
        Log.debug("sender map: \(senderAliases.count) ids for \(aliasesByReceiver.count) receiver(s)")
    }

    private func attachNew() {
        for iface in interfaces {
            for index in UInt8(1)...6 {
                let slot = "\(ObjectIdentifier(iface))-\(index)"
                if ignored.contains(slot) { continue }
                if mice.contains(where: { $0.slot == slot }) { continue }
                guard case .device = ping(iface, index), let name = deviceName(iface, index) else { continue }
                guard let alias = config.mice.first(where: { name.localizedCaseInsensitiveContains($0.value) })?.key
                else {
                    ignored.insert(slot)
                    continue
                }
                var features: [UInt16: UInt8] = [:]
                for id in usedFeatures {
                    if let feature = try? iface.featureIndex(id, index: index) { features[id] = feature }
                }
                guard !features.isEmpty else {
                    Log.warn("\(name): none of the features whisker uses; ignoring")
                    ignored.insert(slot)
                    continue
                }
                let mouse = Mouse(iface: iface, index: index, alias: alias, name: name,
                                  slot: slot, features: features)
                capture(mouse)
                let diverted = divertConfigured(mouse)
                applyState(mouse)
                mice.append(mouse)
                // Every attached mouse says so, including one whose buttons
                // only exist to the tap — otherwise it looks unrecognised.
                let coverage: String
                if !diverted.isEmpty {
                    coverage = "diverted \(diverted.joined(separator: ", "))"
                } else if config.buttons(alias: alias).isEmpty {
                    // The commonest "why is nothing happening": a generated
                    // config has every binding commented out.
                    coverage = "no buttons bound in \(path)"
                } else {
                    coverage = mouse.features[0x1b04] == nil
                        ? "buttons handled by the event tap"
                        : "no buttons diverted"
                }
                Log.info("\(mouse.name) → \(mouse.alias) (device \(index)): \(coverage)")
            }
        }
    }

    /// Read what the mouse looks like before whisker touches it, and register
    /// the restore that puts it back.
    private func capture(_ mouse: Mouse) {
        if let feature = mouse.features[0x2201] {
            mouse.baseline.dpi = readDPI(mouse.iface, index: mouse.index, feature: feature)
        }
        if let feature = mouse.features[0x2110],
           let raw = readSmartShift(mouse.iface, index: mouse.index, feature: feature) {
            mouse.baselineSmartShift = raw
            mouse.baseline.smartshift = raw.mode == 1 ? .freewheel : .ratchet(raw.threshold)
        }
        mouse.applied = mouse.baseline
        restorers[mouse.slot] = {
            if let feature = mouse.features[0x2201], let dpi = mouse.baseline.dpi {
                try? writeDPI(mouse.iface, index: mouse.index, feature: feature, dpi: dpi)
            }
            if let feature = mouse.features[0x2110], let raw = mouse.baselineSmartShift {
                try? writeSmartShift(mouse.iface, index: mouse.index, feature: feature,
                                     mode: raw.mode, threshold: raw.threshold)
            }
            // Last: leaving onboard mode on changes who owns DPI, so put the
            // mode back only after the values are back.
            if let feature = mouse.features[0x8100], let mode = mouse.onboardRestore {
                try? writeOnboardMode(mouse.iface, index: mouse.index, feature: feature, mode: mode)
            }
        }
    }

    @discardableResult
    private func divertConfigured(_ mouse: Mouse) -> [String] {
        guard let feature = mouse.features[0x1b04] else { return [] }
        let available = controls(mouse.iface, index: mouse.index, feature: feature)
        var done: [String] = []
        for button in config.buttons(alias: mouse.alias).sorted() {
            guard let cid = cidForName(button) else { continue }
            guard let control = available.first(where: { $0.cid == cid }) else {
                // Says which names would have worked, since a typo and a
                // button this mouse lacks look identical from the config.
                Log.warn("\(mouse.name): no \(button) on this mouse — it has "
                         + available.filter(divertable).map { configName(for: $0.cid) }.sorted()
                            .joined(separator: ", "))
                continue
            }
            guard divertable(control) else {
                Log.warn("\(mouse.name): \(button) cannot be diverted"
                         + (divertDenylist.contains(cid) ? " — whisker never takes over left or right" : ""))
                continue
            }
            do {
                try divert(DivertTarget(iface: mouse.iface, index: mouse.index, feature: feature, cid: cid))
                done.append(button)
            } catch {
                Log.error("\(mouse.name): diverting \(button) failed: \(error)")
            }
        }
        return done
    }

    private func detach(iface: HIDPPInterface, index: UInt8) {
        for mouse in mice where mouse.iface === iface && mouse.index == index {
            for release in mouse.latched.values { release() }
            // The device is gone and took its volatile state with it, so drop
            // the restore rather than writing to something unreachable.
            restorers.removeValue(forKey: mouse.slot)
        }
        diverted.removeAll { $0.iface === iface && $0.index == index }
        mice.removeAll { $0.iface === iface && $0.index == index }
        mapSenders()
    }

    // MARK: device state

    private func applyState(_ mouse: Mouse) {
        let profile = config.state(bundleID: frontmost, alias: mouse.alias)
        let wanted = profile.over(mouse.baseline)
        guard wanted != mouse.applied else { return }
        // Never write mid-drag: a DPI change under a held button makes the
        // drag jump. The profile waits for the release.
        guard mouse.pressed.isEmpty else {
            mouse.pending = profile
            return
        }

        if wanted.dpi != mouse.applied.dpi, let dpi = wanted.dpi, let feature = mouse.features[0x2201] {
            hostMode(mouse)
            do {
                try writeDPI(mouse.iface, index: mouse.index, feature: feature, dpi: dpi)
            } catch {
                Log.error("\(mouse.name): dpi \(dpi): \(error)")
                return
            }
        }
        if wanted.smartshift != mouse.applied.smartshift, let smartshift = wanted.smartshift,
           let feature = mouse.features[0x2110] {
            do {
                try writeSmartShift(mouse.iface, index: mouse.index, feature: feature, smartshift)
            } catch {
                Log.error("\(mouse.name): smartshift: \(error)")
                return
            }
        }
        mouse.applied = wanted
        mouse.pending = nil
        Log.debug("\(mouse.name): applied \(wanted)")
    }

    /// A mouse running onboard profiles (the G305 does) overrides DPI written
    /// over HID++; host mode is what makes the write stick. Volatile, and the
    /// old mode is restored on exit.
    private func hostMode(_ mouse: Mouse) {
        guard mouse.onboardRestore == nil, let feature = mouse.features[0x8100] else { return }
        guard let mode = readOnboardMode(mouse.iface, index: mouse.index, feature: feature), mode != 2 else { return }
        do {
            try writeOnboardMode(mouse.iface, index: mouse.index, feature: feature, mode: 2)
            mouse.onboardRestore = mode
            Log.info("\(mouse.name): switched to host mode so DPI writes apply")
        } catch {
            Log.error("\(mouse.name): host mode: \(error)")
        }
    }

    // MARK: reports

    private func handle(_ report: [UInt8], from iface: HIDPPInterface) {
        guard report.count >= 7 else { return }
        // HID++ 1.0 device-connection notification: re-attach and re-apply,
        // since a mouse that slept or reconnected has lost everything.
        if report[0] == HIDPP.short, report[2] == 0x41 {
            detach(iface: iface, index: report[1])
            // A device just announced itself, so stop backing off and look now.
            scanInterval = 3
            nextScan = .distantPast
            return
        }
        guard report[3] == 0x00,
              let mouse = mice.first(where: {
                  $0.iface === iface && $0.index == report[1] && $0.features[0x1b04] == report[2]
              })
        else { return }

        let now = Set(stride(from: 4, to: report.count - 1, by: 2)
            .map { UInt16(report[$0]) << 8 | UInt16(report[$0 + 1]) }
            .filter { $0 != 0 })
        for cid in now.subtracting(mouse.pressed) { press(mouse, cid) }
        for cid in mouse.pressed.subtracting(now) { release(mouse, cid) }
        mouse.pressed = now
        if mouse.pressed.isEmpty, mouse.pending != nil { applyState(mouse) }
    }

    private func press(_ mouse: Mouse, _ cid: UInt16) {
        // configName, not controlNames: a control whisker has no word for is
        // bound as cid-00d7, and looking it up by word would drop the press.
        let button = configName(for: cid)
        let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let bound = config.action(bundleID: bundleID, alias: mouse.alias, button: button)
        let action = bound ?? nativeFallback(cid)
        Log.debug("\(mouse.alias) \(button) → \(bound == nil ? "native" : "bound") in \(bundleID ?? "?")")
        mouse.latched[cid] = action?.press()
    }

    private func release(_ mouse: Mouse, _ cid: UInt16) {
        guard let release = mouse.latched.removeValue(forKey: cid) else { return }
        Log.debug("\(mouse.alias) \(controlNames[cid] ?? "cid 0x\(hex(cid))") released")
        release()
    }

    // MARK: config

    /// `force` is the reload asked for by SIGHUP, which must happen even when
    /// the file looks untouched — the point of asking is to not care.
    func reload(force: Bool = false) {
        let stamp = modified(path)
        guard force || (stamp != nil && stamp != configStamp) else { return }
        configStamp = stamp
        do {
            config = try loadConfig(path)
            report(config.problems)
            // Start over: the set of configured buttons and the state a
            // profile asks for may both have changed.
            restoreAll()
            mice.removeAll()
            ignored.removeAll()
            Log.info("config reloaded")
        } catch {
            // Loud, because the daemon keeps running the previous config and
            // an edit that silently did nothing looks like whisker is broken.
            Log.error("config NOT reloaded, still using the previous one — \(describe(error))")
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

/// Resolved first: `attributesOfItem` reports on a symlink itself, so a config
/// symlinked into a dotfiles repo would never look modified.
func modified(_ path: String) -> Date? {
    let resolved = (path as NSString).resolvingSymlinksInPath
    return (try? FileManager.default.attributesOfItem(atPath: resolved))?[.modificationDate] as? Date
}

func report(_ problems: [String]) {
    for problem in problems { Log.warn("config: \(problem)") }
}

/// A first run with no config should not be a dead end. At a terminal, offer
/// to write one from the mice that are attached; under launchd, say what to
/// run and get out of the way.
func offerConfig(at path: String) {
    print("no config at \(path)")
    guard isatty(FileHandle.standardInput.fileDescriptor) == 1 else {
        print("create one with: whisker setup --config \(path)")
        exit(1)
    }
    let mice = detectMice()
    print(mice.isEmpty
        ? "no mouse answered either — wake one and it will be included"
        : "attached: \(mice.map(\.name).joined(separator: ", "))")
    guard ask("write a starting config there?") else {
        print("create one with: whisker setup --config \(path)")
        exit(1)
    }
    do {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try renderConfig(mice).write(toFile: path, atomically: true, encoding: .utf8)
    } catch {
        print("could not write it: \(describe(error))")
        exit(1)
    }
    // Everything in it is commented out, so this changes nothing until edited.
    print("wrote \(path) — bindings are commented out, so edit it and whisker will pick it up")
}

func run(configPath: String) -> Never {
    if !FileManager.default.fileExists(atPath: configPath) { offerConfig(at: configPath) }
    let config: Config
    do {
        config = try loadConfig(configPath)
    } catch {
        Log.error("config: \(configPath): \(describe(error))")
        exit(1)
    }
    report(config.problems)

    let interfaces = vendorInterfaces().compactMap(HIDPPInterface.init)
    guard !interfaces.isEmpty else {
        Log.error("no Logitech receiver found")
        exit(1)
    }

    let sources = restoreOnSignal()
    defer { sources.forEach { $0.cancel() } }
    // So `whisker reload` can find this process, however it was started.
    writePidFile()
    atexit { removePidFile() }
    Log.info("config \(configPath)")
    Runner(path: configPath, config: config, interfaces: interfaces).loop()
}