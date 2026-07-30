import Foundation
import ScreenCaptureKit

/// Works out what to call a recording.
///
/// Order matters: an explicitly supplied title always wins, because whoever set
/// it knows more than we can infer — Jarvis reads the actual calendar event.
/// Failing that we read the meeting window's title, which costs no accounts and
/// no auth. Failing that the session is just "Miscellaneous".
enum MeetingTitle {
    /// Where `quill start --title` leaves a title for the daemon to pick up.
    /// A file rather than an argument because starting a recording is a signal,
    /// and signals carry no payload.
    static let pendingFile = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/quill/pending-title")

    static func writePending(_ title: String) throws {
        try FileManager.default.createDirectory(
            at: pendingFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try title.write(to: pendingFile, atomically: true, encoding: .utf8)
    }

    /// Resolve a title for a session starting now, consuming any pending one.
    static func resolve() -> String {
        if let pending = takePending(), !pending.isEmpty { return pending }
        if let detected = detectFromWindows(), !detected.isEmpty { return detected }
        return "Miscellaneous"
    }

    /// Read-and-delete: a title is for one recording. Leaving it behind would
    /// silently name every later meeting after the first one.
    private static func takePending() -> String? {
        guard let raw = try? String(contentsOf: pendingFile, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(at: pendingFile)
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Window sniffing

    /// Apps whose window title names the meeting. For a browser the title is
    /// the active tab, which is how Google Meet gets picked up without any
    /// Google account being connected to quill at all.
    private static let meetingMarkers = [
        "Google Meet", "Zoom Meeting", "Zoom Webinar", "Microsoft Teams",
        "Webex", "Whereby", "Huddle", "Around", "Gather",
    ]

    /// Trailing app/product chrome to strip: "Standup - Google Meet - Google
    /// Chrome" should read as "Standup".
    private static let suffixes = [
        " - Google Chrome", " — Google Chrome", " - Chrome", " - Safari",
        " - Arc", " - Microsoft Edge", " - Brave", " - Firefox",
        " - Google Meet", " — Google Meet", " - Zoom", " - Microsoft Teams",
    ]

    private static func detectFromWindows() -> String? {
        // Needs the Screen Recording permission — the same one the video track
        // needs. Without it there are no window titles to read and we fall
        // through to the default name.
        let box = Box<SCShareableContent>()
        let sem = DispatchSemaphore(value: 0)
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) {
            content, _ in
            box.value = content
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 5) == .success, let content = box.value else {
            return nil
        }

        for window in content.windows {
            guard let title = window.title, !title.isEmpty else { continue }
            guard meetingMarkers.contains(where: { title.localizedCaseInsensitiveContains($0) })
            else { continue }
            if let cleaned = clean(title) { return cleaned }
        }
        return nil
    }

    private static func clean(_ raw: String) -> String? {
        var title = raw
        // Repeat: a Meet tab in Chrome carries two suffixes at once.
        var changed = true
        while changed {
            changed = false
            for suffix in suffixes where title.hasSuffix(suffix) {
                title = String(title.dropLast(suffix.count))
                changed = true
            }
        }
        title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // "Meet - abc-defg-hij" is the placeholder Meet shows for an unnamed
        // call; it's noise, not a name.
        if title.isEmpty || title.range(of: #"^Meet\s*[-–]\s*\w{3}-\w{4}-\w{3}$"#,
                                        options: .regularExpression) != nil {
            return nil
        }
        return title
    }
}

private final class Box<T>: @unchecked Sendable {
    var value: T?
}
