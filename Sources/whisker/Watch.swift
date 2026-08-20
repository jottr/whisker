// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 jottr

import Foundation

/// Watches the config for changes instead of asking the filesystem every few
/// seconds whether anything happened. macOS delivers the event through kqueue;
/// the daemon reloads within milliseconds of a save rather than up to 3s later.
final class ConfigWatcher {
    private let path: String
    private let onChange: () -> Void
    private var source: DispatchSourceFileSystemObject?

    init(path: String, onChange: @escaping () -> Void) {
        self.path = path
        self.onChange = onChange
        arm()
    }

    deinit { source?.cancel() }

    private func arm() {
        // open() follows symlinks, so a config symlinked into a dotfiles repo
        // is watched where the edits actually land — which stat'ing the link
        // itself never sees.
        let descriptor = open(path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .extend, .delete, .rename, .attrib],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let events = source.data
            onChange()
            // Editors save atomically: they write a new file and rename it
            // over the old one. The vnode being watched is then the *old*
            // file, so the watch has to move to the replacement.
            if events.contains(.delete) || events.contains(.rename) { rearm() }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        self.source = source
    }

    private func rearm() {
        source?.cancel()
        source = nil
        // The replacement can be missing for an instant during the rename.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            self?.arm()
            self?.onChange()
        }
    }
}

/// Where the running daemon leaves its process id, so `whisker reload` can
/// find it whether it was started by launchd or by hand.
func pidFilePath() -> String {
    let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.path
        ?? NSTemporaryDirectory()
    return caches + "/whisker.pid"
}

func writePidFile() {
    try? String(getpid()).write(toFile: pidFilePath(), atomically: true, encoding: .utf8)
}

func removePidFile() {
    try? FileManager.default.removeItem(atPath: pidFilePath())
}

/// `whisker reload` — tell the running daemon to re-read the config now.
func reloadCommand() {
    guard let text = try? String(contentsOfFile: pidFilePath(), encoding: .utf8),
          let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
    else {
        print("no running whisker found — start one with `whisker run`")
        exit(1)
    }
    guard kill(pid, SIGHUP) == 0 else {
        // The file outlived the process it named: whisker was killed outright.
        print("whisker is not running (stale pid \(pid))")
        exit(1)
    }
    print("told whisker (pid \(pid)) to reload")
}