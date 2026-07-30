import Foundation

/// Turns a finished transcript into a short summary with decisions and action
/// items, via the Claude API.
///
/// This is the only part of quill that leaves the machine. Recording and
/// transcription are fully local; summarization sends the transcript text to
/// api.anthropic.com. It is therefore strictly opt-in: with no API key
/// configured, `isConfigured()` is false, nothing is sent anywhere, and a
/// session ends up exactly as it would have before this file existed.
///
/// Failures here never fail a session. The transcript is the thing you can't
/// reconstruct; a summary is a convenience, so a network error or an expired
/// key is logged and the session stands on its transcript alone.
enum Summarizer {
    enum SummaryError: Error, CustomStringConvertible {
        case noAPIKey
        case requestFailed(status: Int, body: String)
        case refused(String)
        case emptyResponse

        var description: String {
            switch self {
            case .noAPIKey:
                return "no Anthropic API key configured — see `quill doctor`"
            case .requestFailed(let status, let body):
                return "summary request failed (HTTP \(status)): \(body)"
            case .refused(let why):
                return "the model declined to summarize this transcript (\(why))"
            case .emptyResponse:
                return "summary response contained no text"
            }
        }
    }

    static var isConfigured: Bool { apiKey() != nil }

    /// Summarize `transcript` and write summary.md into `dir`.
    static func summarize(_ transcript: Transcript, in dir: URL) async throws {
        guard let key = apiKey() else { throw SummaryError.noAPIKey }
        guard !transcript.segments.isEmpty else { throw SummaryError.emptyResponse }

        let text = try await complete(transcript: render(transcript), key: key)
        let header = "# Summary — \(dir.lastPathComponent)\n\n"
        try (header + text + "\n").write(
            to: dir.appendingPathComponent("summary.md"),
            atomically: true,
            encoding: .utf8
        )
    }

    // MARK: - API key

    /// Resolution order: environment, then Keychain, then the config file.
    ///
    /// Keychain is the one that matters in practice — quill usually runs as a
    /// LaunchAgent, which inherits none of your shell's environment, so an
    /// exported variable that works in Terminal is invisible to the daemon.
    private static func apiKey() -> String? {
        if let env = ProcessInfo.processInfo.environment["ANTHROPIC_API_KEY"],
           !env.isEmpty {
            return env
        }
        if let item = keychainKey(), !item.isEmpty { return item }
        if let configured = Config.summaryAPIKey(), !configured.isEmpty {
            return configured
        }
        return nil
    }

    private static func keychainKey() -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        task.arguments = ["find-generic-password", "-s", "quill-anthropic", "-w"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Prompt

    private static let system = """
    You summarize meeting transcripts. The transcript is speaker-tagged: "me" \
    is the person who recorded it, "them" is everyone else on the call. \
    Timestamps are minutes into the meeting.

    Write GitHub-flavored Markdown with exactly these sections, in this order, \
    and omit any section that would be empty:

    ## Summary
    Three to six sentences on what the meeting was about and where it landed.

    ## Decisions
    Bullets. Only things that were actually settled, not things discussed.

    ## Action items
    Bullets, each starting with the owner in bold — **me** or **them**, or a \
    name if one was used. Include any deadline that was stated.

    ## Open questions
    Bullets. Things raised and left unresolved.

    Do not invent anything that isn't in the transcript. Transcription is \
    imperfect — if a passage is garbled, work from what is clear rather than \
    guessing at names or numbers. If the transcript is too short or too \
    garbled to summarize, say exactly that and write nothing else.
    """

    private static func render(_ transcript: Transcript) -> String {
        transcript.segments.map { segment in
            let total = segment.start_ms / 1000
            let stamp = String(format: "%d:%02d", total / 60, total % 60)
            return "[\(stamp)] \(segment.speaker): \(segment.text)"
        }
        .joined(separator: "\n")
    }

    // MARK: - Claude API

    private static func complete(transcript: String, key: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        // Transcription already took its time; no reason for the summary to
        // hang a queued session indefinitely if the network is wedged.
        request.timeoutInterval = 180

        let body: [String: Any] = [
            "model": Config.summaryModel(),
            "max_tokens": 16000,
            // Meeting summarization is not a reasoning-heavy task, and Opus 5
            // is strong at lower effort — this keeps latency and cost down
            // without a quality cliff.
            "output_config": ["effort": "medium"],
            "system": system,
            "messages": [
                ["role": "user", "content": "Summarize this meeting transcript.\n\n\(transcript)"]
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let detail = String(data: data, encoding: .utf8) ?? "<unreadable>"
            throw SummaryError.requestFailed(status: status, body: detail.prefix(500).description)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SummaryError.emptyResponse
        }

        // A safety decline is a 200 with an empty content array — reading
        // content[0] straight through would crash on exactly the responses
        // that need explaining.
        if json["stop_reason"] as? String == "refusal" {
            let details = json["stop_details"] as? [String: Any]
            throw SummaryError.refused(details?["category"] as? String ?? "unspecified")
        }

        let blocks = json["content"] as? [[String: Any]] ?? []
        let text = blocks
            .filter { $0["type"] as? String == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !text.isEmpty else { throw SummaryError.emptyResponse }
        return text
    }
}
