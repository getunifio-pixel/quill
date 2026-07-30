import AppKit
import ArgumentParser
import Foundation

@main
struct Quill: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "quill",
        abstract: "Local meeting recorder + transcriber. Records mic and system audio as two tracks, then transcribes on-device.",
        subcommands: [
            Run.self, Start.self, Stop.self, StatusCommand.self,
            Record.self, Summarize.self, Remux.self,
            Doctor.self, GrantScreen.self, Install.self,
        ],
        defaultSubcommand: Run.self
    )
}

/// Shared plumbing for the commands that drive an already-running daemon.
enum DaemonControl {
    struct State {
        let recording: Bool
        let pid: Int32
        let session: String?
    }

    static let stateURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/quill/state.json")

    static func readState() -> State? {
        guard
            let data = try? Data(contentsOf: stateURL),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let pid = json["pid"] as? Int
        else { return nil }
        return State(
            recording: json["recording"] as? Bool ?? false,
            pid: Int32(pid),
            session: json["session"] as? String
        )
    }

    /// The daemon writes its pid on every state change; a stale file after a
    /// crash would otherwise have us signalling whatever process inherited
    /// that number.
    static func liveState() throws -> State {
        guard let state = readState() else {
            throw CleanExit.message("quill isn't running (no state file) — start it with `quill`")
        }
        guard kill(state.pid, 0) == 0 else {
            throw CleanExit.message("quill isn't running (stale pid \(state.pid))")
        }
        return state
    }

    static func signal(_ sig: Int32, to state: State) throws {
        guard kill(state.pid, sig) == 0 else {
            throw CleanExit.message("couldn't signal quill (pid \(state.pid))")
        }
    }
}

struct Start: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Tell the running daemon to start recording."
    )

    @Option(name: .long, help: "Name this meeting (e.g. the calendar event title).")
    var title: String?

    func run() throws {
        let state = try DaemonControl.liveState()
        guard !state.recording else {
            print("already recording")
            return
        }
        // Written before the signal so the daemon sees it when it builds the
        // session — afterwards would be a race it would usually lose.
        if let title, !title.isEmpty {
            try MeetingTitle.writePending(title)
        }
        try DaemonControl.signal(SIGUSR1, to: state)
        print("recording started")
    }
}

struct Stop: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Tell the running daemon to stop recording."
    )

    func run() throws {
        let state = try DaemonControl.liveState()
        guard state.recording else {
            print("not recording")
            return
        }
        try DaemonControl.signal(SIGUSR2, to: state)
        print("recording stopped")
    }
}

struct StatusCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status",
        abstract: "Print whether the daemon is recording, as JSON."
    )

    func run() throws {
        guard let state = DaemonControl.readState(), kill(state.pid, 0) == 0 else {
            print(#"{"running":false,"recording":false}"#)
            return
        }
        let session = state.session.map { "\"\($0)\"" } ?? "null"
        print(#"{"running":true,"recording":\#(state.recording),"session":\#(session)}"#)
    }
}

/// Re-run the summary pass over an already-transcribed session. Useful for
/// sessions recorded before summaries were configured, for retrying after a
/// network failure, and for anything that wants a summary on demand rather
/// than at stop time.
struct Summarize: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "summarize",
        abstract: "Write summary.md for an already-transcribed session folder."
    )

    @Argument(help: "Session folder (the one holding transcript.json).")
    var directory: String

    func run() throws {
        let dir = URL(
            fileURLWithPath: (directory as NSString).expandingTildeInPath,
            isDirectory: true
        )
        let transcriptURL = dir.appendingPathComponent("transcript.json")
        guard FileManager.default.fileExists(atPath: transcriptURL.path) else {
            throw ValidationError("no transcript.json in \(dir.path)")
        }
        let transcript = try JSONDecoder().decode(
            Transcript.self,
            from: try Data(contentsOf: transcriptURL)
        )

        // ParsableCommand.run() is synchronous; bridge to the async summarizer.
        let result = Box<Result<Void, Error>>()
        let done = DispatchSemaphore(value: 0)
        Task {
            do {
                try await Summarizer.summarize(transcript, in: dir)
                result.value = .success(())
            } catch {
                result.value = .failure(error)
            }
            done.signal()
        }
        done.wait()

        if case .failure(let error) = result.value {
            throw CleanExit.message("summary failed: \(error)")
        }
        FileHandle.standardError.write(Data(
            "summary → \(dir.appendingPathComponent("summary.md").path)\n".utf8
        ))
    }
}

/// Ask macOS for screen-recording permission, and say plainly what happened.
///
/// Exists because the failure mode is otherwise invisible: without the grant a
/// meeting records audio and silently no video, and the settings pane lists
/// bare executables in a way that's hard to match up with anything.
struct GrantScreen: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "grant-screen",
        abstract: "Request screen-recording permission (or say why it can't be requested)."
    )

    func run() throws {
        if CGPreflightScreenCaptureAccess() {
            print("screen recording: already granted ✓")
            return
        }
        print("screen recording: not granted — asking macOS now…")
        // Returns true only if the grant is already in place; a fresh prompt
        // returns false and the grant lands after the user acts on it.
        if CGRequestScreenCaptureAccess() {
            print("granted ✓")
            return
        }
        print("""

            If a permission dialog appeared, click "Open System Settings" and \
            turn quill on.

            If NOTHING appeared, macOS is remembering an older answer. Open:
              System Settings → Privacy & Security → Screen & System Audio Recording
            Remove any existing "quill" entry with the − button, then add this \
            file with +:
              \(Bundle.main.executableURL?.path ?? "~/code/quill/.build/release/quill")

            Then restart the daemon:
              launchctl kickstart -k gui/$(id -u)/com.digimata.quill
            """)
    }
}

/// Fold the audio into a session's screen.mp4 after the fact — for sessions
/// recorded before this existed, or when the automatic pass failed.
struct Remux: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "remux",
        abstract: "Attach the session's audio to its screen.mp4 so it plays with sound."
    )

    @Argument(help: "Session folder (the one holding screen.mp4).")
    var directory: String

    func run() throws {
        let dir = URL(
            fileURLWithPath: (directory as NSString).expandingTildeInPath,
            isDirectory: true
        )
        let result = Box<Result<Void, Error>>()
        let done = DispatchSemaphore(value: 0)
        Task {
            do {
                try await Muxer.attachAudio(in: dir)
                result.value = .success(())
            } catch {
                result.value = .failure(error)
            }
            done.signal()
        }
        done.wait()

        if case .failure(let error) = result.value {
            throw CleanExit.message("remux failed: \(error)")
        }
        print("audio attached → \(dir.appendingPathComponent("screen.mp4").path)")
    }
}

/// Reference box for hoisting a value out of a Task into the waiting caller.
private final class Box<T>: @unchecked Sendable {
    var value: T?
}

/// Headless one-shot capture: no menu bar, no run loop, stops on a timer or
/// ^C. Exists so a recording can be driven by something other than a human
/// clicking the feather — a script, a calendar trigger, a voice assistant —
/// and so the capture path can be exercised without a GUI session.
struct Record: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "record",
        abstract: "Record one session headlessly, then stop (no menu bar)."
    )

    @Option(name: .long, help: "Recordings root directory (overrides the config file).")
    var out: String?

    @Option(name: .long, help: "How long to record, in seconds. Omit to record until ^C.")
    var seconds: Int?

    func run() throws {
        let root = Config.resolveRoot(cliOverride: out)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let session = try RecordingSession(root: root)
        try session.start()
        FileHandle.standardError.write(Data("● recording → \(session.dir.path)\n".utf8))

        // Stop exactly once, whether we got here by timer or by ^C.
        let stopped = NSLock()
        var didStop = false
        let finish = {
            stopped.lock()
            defer { stopped.unlock() }
            guard !didStop else { return }
            didStop = true
            session.stop()
            FileHandle.standardError.write(Data("○ stopped · \(session.dir.path)\n".utf8))
        }

        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        // Darwin.exit — ParsableCommand has its own static exit(withError:).
        sigint.setEventHandler { finish(); Darwin.exit(0) }
        sigint.resume()
        signal(SIGINT, SIG_IGN)

        if let seconds {
            Thread.sleep(forTimeInterval: Double(seconds))
        } else {
            dispatchMain()
        }
        finish()
    }
}

struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run the menu-bar daemon (default)."
    )

    @Option(name: .long, help: "Recordings root directory (overrides the config file).")
    var out: String?

    /// Signal sources must outlive `runMain()` or they're cancelled the moment
    /// it returns into `app.run()`.
    nonisolated(unsafe) static var signalSources: [DispatchSourceSignal] = []

    func run() throws {
        // ArgumentParser invokes run() on the main thread; promote that fact
        // to the type system so AppKit calls are cleanly isolated.
        try MainActor.assumeIsolated { try runMain() }
    }

    @MainActor
    private func runMain() throws {
        let root = Config.resolveRoot(cliOverride: out)

        // Non-blocking: permissions prompt on first recording, so warnings at
        // startup are informational, not fatal.
        let checks = DoctorReport.run(recordingsRoot: root)
        if !DoctorReport.allOK(checks) {
            FileHandle.standardError.write(Data("startup checks failed:\n".utf8))
            DoctorReport.print(checks)
            throw ExitCode(1)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let controller = AppController(root: root)

        let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        sigint.setEventHandler {
            FileHandle.standardError.write(Data("\nshutting down\n".utf8))
            MainActor.assumeIsolated { controller.shutdown() }
        }
        sigint.resume()
        signal(SIGINT, SIG_IGN)

        // Remote control. Signals rather than a socket or an HTTP port: the
        // daemon already has a pid, the calls are idempotent, and nothing new
        // has to be listening for a voice assistant or a cron job to start a
        // recording. `quill start` / `quill stop` are the friendly front end.
        let sigusr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        sigusr1.setEventHandler {
            MainActor.assumeIsolated { controller.startFromSignal() }
        }
        sigusr1.resume()
        signal(SIGUSR1, SIG_IGN)

        let sigusr2 = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        sigusr2.setEventHandler {
            MainActor.assumeIsolated { controller.stopFromSignal() }
        }
        sigusr2.resume()
        signal(SIGUSR2, SIG_IGN)

        // Keep the sources alive for the process lifetime.
        Self.signalSources = [sigint, sigusr1, sigusr2]

        FileHandle.standardError.write(Data(
            "quill up · recordings → \(root.path) · ^C to quit\n".utf8
        ))
        app.run()
    }
}

struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Check microphone, system audio, and recordings folder."
    )

    func run() throws {
        let checks = DoctorReport.run(recordingsRoot: Config.resolveRoot(cliOverride: nil))
        DoctorReport.print(checks)
        if !DoctorReport.allOK(checks) {
            throw ExitCode(1)
        }
    }
}

/// Owns the menu bar, the current recording session, and the elapsed-time
/// ticker. All state transitions happen on the main actor.
@MainActor
final class AppController {
    private let root: URL
    private let menuBar = MenuBarController()
    private let transcription = TranscriptionCoordinator()
    private var session: RecordingSession?
    private var ticker: Timer?

    init(root: URL) {
        self.root = root
        menuBar.onToggle = { [weak self] in self?.toggle() }
        menuBar.onOpenFolder = { [weak self] in self?.openFolder() }
        menuBar.onQuit = { [weak self] in self?.shutdown() }
        menuBar.onOpenSession = { [weak self] dir in self?.openSession(dir) }
        menuBar.recentSessions = { Self.recentSessions(in: root) }
        menuBar.update(recording: false, elapsed: nil)
        // Publish immediately, not just on the first state change — otherwise a
        // daemon that has been up all day but hasn't recorded yet looks, to
        // `quill start` and anything else reading the state file, like nothing
        // is running at all.
        writeState()

        Task { [transcription, root] in
            await transcription.setStatusHandler { status in
                Task { @MainActor [weak self] in
                    self?.showTranscription(status)
                }
            }
            await transcription.setCompletionHandler { dir in
                Task { @MainActor [weak self] in
                    guard Config.openWhenReady() else { return }
                    self?.openSession(dir)
                }
            }
            await transcription.resumePending(root: root)
        }
    }

    /// Session folders newest-first. Names are yyyy.MM.dd-HHmm, so a reverse
    /// name sort is a reverse chronological sort — no stat() per folder.
    private static func recentSessions(in root: URL) -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil
        ) else { return [] }
        return entries
            .filter { fm.fileExists(atPath: $0.appendingPathComponent("meta.json").path) }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// Open the most useful artifact a session has: the summary if one was
    /// written, else the readable transcript, else the folder itself (which is
    /// all there is when transcription is off or still running).
    private func openSession(_ dir: URL) {
        let fm = FileManager.default
        for name in ["summary.md", "transcript.md"] {
            let candidate = dir.appendingPathComponent(name)
            if fm.fileExists(atPath: candidate.path) {
                open(candidate)
                return
            }
        }
        open(dir)
    }

    /// Logged because opening a file is otherwise invisible in a headless
    /// context — a locked screen, a LaunchAgent with no one watching — and
    /// "did it open?" is the exact question this feature exists to answer.
    private func open(_ url: URL) {
        NSWorkspace.shared.open(url)
        FileHandle.standardError.write(Data("opened \(url.path)\n".utf8))
    }

    /// Stop any live session cleanly (finalizing files) and exit.
    func shutdown() {
        stopSession()
        writeState()
        NSApp.terminate(nil)
    }

    /// SIGUSR1. Idempotent on purpose: a caller that can't see the menu bar —
    /// a voice command, a calendar trigger — shouldn't be able to stop a
    /// meeting by asking to start one.
    func startFromSignal() {
        guard session == nil else { return }
        startSession(source: "signal")
    }

    /// SIGUSR2. Same reasoning in reverse.
    func stopFromSignal() {
        guard session != nil else { return }
        stopSession()
    }

    private static let stateURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/quill/state.json")

    /// Publish recording state to disk so anything outside the process can
    /// answer "is it recording, and where is the session?" without scraping
    /// the menu bar or guessing from `ps`.
    private func writeState() {
        var state: [String: Any] = [
            "recording": session != nil,
            "pid": ProcessInfo.processInfo.processIdentifier,
            "recordings_dir": root.path,
            "updated": ISO8601DateFormatter().string(from: Date()),
        ]
        if let dir = session?.dir.path { state["session"] = dir }

        let url = Self.stateURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if let data = try? JSONSerialization.data(
            withJSONObject: state,
            options: [.prettyPrinted, .sortedKeys]
        ) {
            try? data.write(to: url)
        }
    }

    private func toggle() {
        if session == nil {
            startSession(source: "menu")
        } else {
            stopSession()
        }
    }

    /// `source` is recorded in the log because a recording that starts without
    /// the user clicking anything is alarming and must be attributable —
    /// menu, signal, or otherwise. Never start a session without naming why.
    private func startSession(source: String) {
        do {
            let newSession = try RecordingSession(root: root)
            try newSession.start()
            session = newSession
            FileHandle.standardError.write(Data(
                "● recording (\(source)) → \(newSession.dir.path)\n".utf8
            ))
        } catch {
            FileHandle.standardError.write(Data("recording start failed: \(error)\n".utf8))
            notifyUser(title: "quill — recording failed", body: "\(error)")
            return
        }

        menuBar.update(recording: true, elapsed: "0:00")
        writeState()
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func stopSession() {
        guard let session else { return }
        session.stop()
        let elapsed = Self.format(Date().timeIntervalSince(session.startedAt))
        FileHandle.standardError.write(Data(
            "○ stopped · \(elapsed) · \(session.dir.path)\n".utf8
        ))
        self.session = nil
        ticker?.invalidate()
        ticker = nil
        menuBar.update(recording: false, elapsed: nil)
        writeState()

        let dir = session.dir
        Task { [transcription] in await transcription.enqueue(dir) }
    }

    private func showTranscription(_ status: TranscriptionCoordinator.Status) {
        switch status {
        case .idle:
            menuBar.updateTranscription(nil)
        case .transcribing(let name, let queued):
            menuBar.updateTranscription(
                queued > 0 ? "transcribing \(name) · \(queued) queued" : "transcribing \(name)"
            )
        case .failed(let name):
            menuBar.updateTranscription("transcription failed · \(name)")
        }
    }

    private func tick() {
        guard let session else { return }
        menuBar.update(
            recording: true,
            elapsed: Self.format(Date().timeIntervalSince(session.startedAt))
        )
    }

    private func openFolder() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(root)
    }

    private static func format(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%d:%02d", m, s)
    }
}
