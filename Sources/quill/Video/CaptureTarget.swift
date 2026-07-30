import Foundation
import ScreenCaptureKit

/// What the screen recorder points at.
///
/// Recording the whole display is the safe default, but it captures every
/// notification, every other window, and whatever else is on screen — which is
/// usually more than you meant to put in a meeting recording. Picking a single
/// app narrows it to that app's windows and nothing else.
enum CaptureTarget: Equatable {
    case display
    /// A bundle identifier, plus the human name to show in the menu.
    case application(bundleID: String, name: String)

    var label: String {
        switch self {
        case .display: return "Entire screen"
        case .application(_, let name): return name
        }
    }

    // MARK: - Persistence

    /// Kept in its own file rather than config.json: the config file is
    /// hand-edited, and a program that rewrites a file a human owns will
    /// eventually eat a comment or a setting it didn't understand.
    private static let file = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/quill/capture-target.json")

    static func load() -> CaptureTarget {
        guard
            let data = try? Data(contentsOf: file),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let bundleID = json["bundle_id"] as? String,
            !bundleID.isEmpty
        else { return .display }
        return .application(bundleID: bundleID, name: json["name"] as? String ?? bundleID)
    }

    static func save(_ target: CaptureTarget) {
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        switch target {
        case .display:
            try? FileManager.default.removeItem(at: file)
        case .application(let bundleID, let name):
            let json: [String: Any] = ["bundle_id": bundleID, "name": name]
            if let data = try? JSONSerialization.data(
                withJSONObject: json,
                options: [.prettyPrinted, .sortedKeys]
            ) {
                try? data.write(to: file)
            }
        }
    }
}

/// A snapshot of what's on screen right now, for building the picker.
struct CaptureCandidate: Equatable {
    let bundleID: String
    let name: String
}

enum CaptureSources {
    /// Apps that currently have an on-screen window, newest-frontmost first by
    /// name. quill itself is excluded — recording our own menu is not useful.
    static func candidates(completion: @escaping @Sendable ([CaptureCandidate]) -> Void) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) {
            content, _ in
            guard let content else { return completion([]) }
            let ownBundle = Bundle.main.bundleIdentifier ?? "com.digimata.quill"

            var seen = Set<String>()
            var out: [CaptureCandidate] = []
            for window in content.windows {
                guard let app = window.owningApplication else { continue }
                guard app.bundleIdentifier != ownBundle else { continue }
                // Menu bar extras and other chrome report zero-ish frames and
                // aren't things anyone means by "record this app".
                guard window.frame.width > 120, window.frame.height > 120 else { continue }
                guard seen.insert(app.bundleIdentifier).inserted else { continue }
                out.append(CaptureCandidate(
                    bundleID: app.bundleIdentifier,
                    name: app.applicationName.isEmpty ? app.bundleIdentifier : app.applicationName
                ))
            }
            completion(out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending })
        }
    }
}
