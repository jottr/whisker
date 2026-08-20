// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 jottr

import Foundation

/// Daemon logging. Command output — a probe report, generated TOML, a prompt —
/// is not logging and still goes to stdout with print; everything the daemon
/// says about what it is doing goes here, on stderr, so redirecting one never
/// swallows the other.
enum Log {
    enum Level: Int, Comparable, CaseIterable {
        case error, warn, info, debug, trace

        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }

        var name: String { "\(self)" }

        init?(_ text: String) {
            guard let match = Level.allCases.first(where: { $0.name == text.lowercased() }) else { return nil }
            self = match
        }
    }

    /// info by default: attaching, reloading, and anything that went wrong.
    /// debug adds every button press and state change, trace adds raw HID++
    /// reports.
    nonisolated(unsafe) static var level: Level = .info

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    static func error(_ message: @autoclosure () -> String) { emit(.error, message) }
    static func warn(_ message: @autoclosure () -> String) { emit(.warn, message) }
    static func info(_ message: @autoclosure () -> String) { emit(.info, message) }
    static func debug(_ message: @autoclosure () -> String) { emit(.debug, message) }
    static func trace(_ message: @autoclosure () -> String) { emit(.trace, message) }

    /// The message is only built when it would be printed, so a trace-level
    /// hex dump costs nothing while tracing is off.
    private static func emit(_ level: Level, _ message: () -> String) {
        guard level <= self.level else { return }
        let line = "\(clock.string(from: Date())) \(level.name.padding(toLength: 5, withPad: " ", startingAt: 0)) \(message())\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    /// `--log <level>`, `-v` (debug) and `-vv` (trace) on the command line,
    /// else WHISKER_LOG, which is how the LaunchAgent sets it.
    static func configure(_ options: Options) {
        if let named = options.value("--log") {
            guard let level = Level(named) else {
                print("unknown log level \"\(named)\" — one of: "
                      + Level.allCases.map(\.name).joined(separator: ", "))
                exit(2)
            }
            self.level = level
        } else if options.flags.contains("-vv") {
            level = .trace
        } else if options.flags.contains("-v") || options.flags.contains("--verbose") {
            level = .debug
        } else if let named = ProcessInfo.processInfo.environment["WHISKER_LOG"],
                  let level = Level(named) {
            self.level = level
        }
    }
}