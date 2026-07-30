import Foundation

/// Optional user config at ~/.config/quill/config.json:
///
///     {
///       "recordings_dir": "~/Recordings",
///       "transcription": { "enabled": true, "engine": "parakeet" },
///       "screen": { "enabled": true, "fps": 5, "height": 832, "bitrate": 800000 },
///       "summary": { "enabled": true, "model": "claude-opus-5" },
///       "mic_voice_processing": true,
///       "on_stop": "my-hook"
///     }
///
/// Resolution order for the recordings root: --out flag > config file >
/// ~/Recordings. `on_stop` is a shell command spawned with the session
/// directory as its argument — after the transcript is written, or right
/// after recording when transcription is disabled.
enum Config {
    static let path = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/quill/config.json")

    static let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Recordings", isDirectory: true)

    /// The configured recordings root, or nil if no config file / no key.
    static func recordingsDir() -> URL? {
        guard let dir = load()?["recordings_dir"] as? String, !dir.isEmpty else { return nil }
        return URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// Shell command to spawn after each session's transcript is written (or
    /// after recording, if transcription is disabled), or nil.
    static func onStop() -> String? {
        guard let cmd = load()?["on_stop"] as? String, !cmd.isEmpty else { return nil }
        return cmd
    }

    /// Whether finished recordings are transcribed automatically. Default on.
    static func transcriptionEnabled() -> Bool {
        transcription()?["enabled"] as? Bool ?? true
    }

    /// Configured engine name. Only "parakeet" ships today; the coordinator
    /// warns and falls back for anything else.
    static func transcriptionEngine() -> String {
        transcription()?["engine"] as? String ?? "parakeet"
    }

    private static func transcription() -> [String: Any]? {
        load()?["transcription"] as? [String: Any]
    }

    /// Whether the screen is recorded alongside the two audio tracks. Default
    /// on. Screen capture is best-effort — a failure here never aborts the
    /// audio, which is the part of a meeting you can't reconstruct.
    static func screenEnabled() -> Bool {
        screen()?["enabled"] as? Bool ?? true
    }

    /// Capture frame rate. Meeting screens barely move, so 5fps keeps slide
    /// transitions legible for a fraction of the bitrate of real-time video.
    static func screenFPS() -> Int {
        screen()?["fps"] as? Int ?? 5
    }

    /// Target capture height in pixels; width follows the display's aspect
    /// ratio. 832 halves a 1664-tall Retina display — still sharp enough to
    /// read slide text, a quarter of the pixels to encode.
    static func screenHeight() -> Int {
        screen()?["height"] as? Int ?? 832
    }

    /// Average HEVC bitrate. 800 kbps on mostly-static meeting content works
    /// out to roughly 360 MB/hour.
    static func screenBitrate() -> Int {
        screen()?["bitrate"] as? Int ?? 800_000
    }

    private static func screen() -> [String: Any]? {
        load()?["screen"] as? [String: Any]
    }

    /// Whether finished transcripts are summarized via the Claude API. Default
    /// on, but summarization is gated on an API key existing at all — without
    /// one this does nothing and no transcript leaves the machine.
    static func summaryEnabled() -> Bool {
        summary()?["enabled"] as? Bool ?? true
    }

    static func summaryModel() -> String {
        summary()?["model"] as? String ?? "claude-opus-5"
    }

    /// Last-resort API key source. Prefer the Keychain — a key here sits in
    /// plaintext in a file every process you run can read.
    static func summaryAPIKey() -> String? {
        summary()?["api_key"] as? String
    }

    private static func summary() -> [String: Any]? {
        load()?["summary"] as? [String: Any]
    }

    /// Whether a finished session's notes open on screen automatically. Default
    /// on — a transcript nobody can find is a transcript nobody reads.
    static func openWhenReady() -> Bool {
        load()?["open_when_ready"] as? Bool ?? true
    }

    /// Apple voice processing (acoustic echo cancellation) on the mic, so
    /// speaker playback doesn't bleed into the mic track and get transcribed
    /// as "me". Default off — the live voice unit ducks all other playback,
    /// and on headphones there's no echo to cancel anyway. Set true when
    /// recording meetings through the speakers.
    static func micVoiceProcessing() -> Bool {
        load()?["mic_voice_processing"] as? Bool ?? false
    }

    /// Parse the config file. A malformed config is reported on stderr rather
    /// than silently ignored — recordings landing in an unexpected place is
    /// worse than a warning.
    private static func load() -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        guard
            let data = try? Data(contentsOf: path),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            FileHandle.standardError.write(Data(
                "warning: \(path.path) is not valid JSON — ignoring config\n".utf8
            ))
            return nil
        }
        return json
    }

    /// Resolve the recordings root from an optional CLI override.
    static func resolveRoot(cliOverride: String?) -> URL {
        if let cliOverride {
            return URL(
                fileURLWithPath: (cliOverride as NSString).expandingTildeInPath,
                isDirectory: true
            )
        }
        return recordingsDir() ?? defaultRoot
    }
}
