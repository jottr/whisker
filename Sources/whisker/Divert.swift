import Foundation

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
    _ = try target.iface.request(index: target.index, feature: target.feature, function: 3,
                                 params: divertParams(cid: target.cid, on: on))
}

func divert(_ target: DivertTarget) throws {
    try setDivert(target, on: true)
    diverted.append(target)
}

func restoreDiverts() {
    for target in diverted { try? setDivert(target, on: false) }
    diverted.removeAll()
}

/// Restore from a dispatch source: a POSIX signal handler may not do
/// runloop-pumped HID I/O, and atexit never runs on SIGKILL.
func restoreOnSignal() -> [DispatchSourceSignal] {
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    return [SIGINT, SIGTERM].map { sig in
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler {
            restoreDiverts()
            print("\nrestored")
            exit(0)
        }
        source.resume()
        return source
    }
}
