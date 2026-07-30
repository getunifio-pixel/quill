import Foundation

/// One meeting recording: a timestamped folder holding two independent tracks
/// (mic = you, system = them) plus a meta.json written on clean stop. Tracks
/// are separate on purpose — whisper does better on clean single-source audio,
/// and two tracks give free two-party diarization.
final class RecordingSession {
    let dir: URL
    let startedAt = Date()

    /// Resolved at construction, before anything has a chance to change focus —
    /// the meeting window is whatever was in front when you hit record.
    let title = MeetingTitle.resolve()

    private let mic = MicRecorder()
    private let system = SystemAudioRecorder()
    private let screen = ScreenRecorder()

    private static let folderFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy.MM.dd-HHmm"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Create the session folder under `root` (yyyy.MM.dd-HHmm, suffixed on
    /// collision) without starting capture yet.
    init(root: URL) throws {
        let base = Self.folderFormat.string(from: startedAt)
        var candidate = root.appendingPathComponent(base, isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = root.appendingPathComponent("\(base)-\(n)", isDirectory: true)
            n += 1
        }
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        dir = candidate
    }

    /// Start every track. If the mic fails after the system tap started, the
    /// tap is torn down so we never run half a session silently.
    ///
    /// Screen capture is deliberately not part of that contract: a meeting
    /// with no video is still a usable meeting, one with no audio isn't. A
    /// screen failure is logged and the session continues.
    func start() throws {
        try system.start(writingTo: dir.appendingPathComponent("system.caf"))
        do {
            try mic.start(writingTo: dir.appendingPathComponent("mic.caf"))
        } catch {
            system.stop()
            throw error
        }

        // Returns immediately; the screen track sets itself up in the
        // background and logs if it can't.
        if Config.screenEnabled() {
            screen.start(writingTo: dir.appendingPathComponent("screen.mp4"))
        }
    }

    /// Stop every track and write meta.json.
    func stop() {
        mic.stop()
        system.stop()
        screen.stop()

        let ended = Date()
        let iso = ISO8601DateFormatter()

        // The tracks don't start on the same buffer; record how far each
        // lags the earliest so transcript timestamps share one clock.
        let micStart = mic.firstBufferAt ?? startedAt
        let systemStart = system.firstBufferAt ?? startedAt
        // Only a track that actually captured something belongs in meta —
        // a screen entry with no file behind it would strand every reader.
        let screenStart = screen.firstBufferAt
        let earliest = min(micStart, systemStart, screenStart ?? .distantFuture)

        var files = ["mic": "mic.caf", "system": "system.caf"]
        var offsets = [
            "mic": Int(micStart.timeIntervalSince(earliest) * 1000),
            "system": Int(systemStart.timeIntervalSince(earliest) * 1000),
        ]
        if let screenStart {
            files["screen"] = "screen.mp4"
            offsets["screen"] = Int(screenStart.timeIntervalSince(earliest) * 1000)
        }

        let meta: [String: Any] = [
            "title": title,
            "started": iso.string(from: startedAt),
            "ended": iso.string(from: ended),
            "duration_seconds": Int(ended.timeIntervalSince(startedAt)),
            "files": files,
            "start_offset_ms": offsets,
        ]
        if let data = try? JSONSerialization.data(
            withJSONObject: meta,
            options: [.prettyPrinted, .sortedKeys]
        ) {
            try? data.write(to: dir.appendingPathComponent("meta.json"))
        }
    }
}
