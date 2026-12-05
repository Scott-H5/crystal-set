// DiagnosticLog.swift
//
// An optional log of playback events, for finding stream problems such as a
// stream that jumps back and replays sound. It is off by default. Turn it on
// in the iPhone's More (…) menu, listen to a station until the problem shows
// up, then use Share Diagnostic Log in the same menu to send the file to
// yourself. Nothing is sent anywhere by the app.
//   - note(_:): adds one timestamped line, only while the log is on.
//   - fileURL: where the log is kept, inside the app's own storage.

import Foundation

enum DiagnosticLog {
    // The UserDefaults key for the on/off setting. The iPhone menu's toggle
    // (an @AppStorage with this key) and isOn read the same value.
    static let defaultsKey = "diagnosticLogOn"

    // The log is trimmed to about its newest 200 KB, so it can't grow forever.
    private static let maxBytes = 200_000

    private static let stamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static var isOn: Bool {
        UserDefaults.standard.bool(forKey: defaultsKey)
    }

    // Application Support/Crystal Set/diagnostic-log.txt. The folder is
    // created on the first write.
    static var fileURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support
            .appendingPathComponent("Crystal Set", isDirectory: true)
            .appendingPathComponent("diagnostic-log.txt")
    }

    // Adds one line. `text` is only evaluated when the log is on, so the
    // work of describing the playback state costs nothing otherwise.
    static func note(_ text: @autoclosure () -> String) {
        guard isOn else { return }
        let line = "\(stamp.string(from: Date())) \(text())\n"
        let url = fileURL
        var data = (try? Data(contentsOf: url)) ?? Data()
        data.append(Data(line.utf8))
        if data.count > maxBytes {
            // Keep the newest part, then drop the partial line at its start.
            data = Data(data.suffix(maxBytes))
            if let firstBreak = data.firstIndex(of: UInt8(ascii: "\n")) {
                data = Data(data[(firstBreak + 1)...])
            }
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            // The log is only a debugging aid, so a failed write is ignored.
        }
    }

    // Empties the log by removing its file.
    static func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
