import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Small reference box for hoisting a value out of a completion handler that
/// runs on another queue while we wait on a semaphore.
private final class Box<T>: @unchecked Sendable {
    var value: T?
}

/// Records the main display as a third track next to mic and system audio.
///
/// Meeting screens are nearly static — a slide, a shared doc, a grid of small
/// video tiles — so we capture at a low frame rate and roughly half resolution
/// and let HEVC do the rest. That lands near 300 MB/hour instead of the ~2 GB
/// a naive full-rate Retina capture would cost, and slide text stays readable.
///
/// Screen capture is best-effort: the audio tracks are the point of a session,
/// so `RecordingSession` logs a screen failure and keeps recording rather than
/// aborting the meeting.
///
/// The writer flushes a fragment every few seconds, so an interrupted session
/// still leaves a playable file — the same crash-safety property CAF gives the
/// audio tracks (a plain MP4 would be an unreadable stub until finalized).
final class ScreenRecorder: NSObject, @unchecked Sendable {
    enum RecorderError: Error, CustomStringConvertible {
        case noDisplay
        case captureUnavailable(Error)
        case fileCreationFailed(Error)
        case writerStartFailed(String)

        var description: String {
            switch self {
            case .noDisplay:
                return "no display available to capture"
            case .captureUnavailable(let e):
                return "screen capture unavailable (\(e.localizedDescription)) — check System Settings → Privacy & Security → Screen & System Audio Recording"
            case .fileCreationFailed(let e):
                return "video file creation failed: \(e)"
            case .writerStartFailed(let m):
                return "video writer failed to start: \(m)"
            }
        }
    }

    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?

    /// Frames land here. Kept free of blocking work so a slow teardown can
    /// never stall the encoder.
    private let queue = DispatchQueue(label: "com.digimata.quill.screen")
    /// Setup and teardown run here, serially, so a `stop()` that arrives while
    /// startup is still negotiating with ScreenCaptureKit is simply next in
    /// line rather than a race.
    private let controlQueue = DispatchQueue(label: "com.digimata.quill.screen.control")

    /// Guards the writer trio below, which the capture queue touches on every
    /// frame while teardown tears them down.
    private let lock = NSLock()
    private var sessionStarted = false
    private var wantsRecording = false
    private var _firstBufferAt: Date?

    private(set) var isRecording = false

    /// Wall-clock time of the first captured frame — the track's true start,
    /// used to offset-align this track against the audio in transcript time.
    /// Nil means the track never captured anything and should be left out of
    /// meta.json entirely.
    var firstBufferAt: Date? {
        lock.lock()
        defer { lock.unlock() }
        return _firstBufferAt
    }

    /// Begin capturing the main display into `url` (use .mp4).
    ///
    /// Returns immediately. Everything ScreenCaptureKit needs — enumerating
    /// displays, negotiating the stream — can take seconds and may sit behind
    /// a TCC permission prompt, and this is called from the main thread that
    /// draws the menu bar and that any prompt needs to run. Blocking it would
    /// freeze the UI at exactly the moment the user is trying to start a
    /// meeting. Failures are logged; the audio tracks carry on regardless.
    func start(writingTo url: URL) {
        lock.lock()
        guard !wantsRecording else { lock.unlock(); return }
        wantsRecording = true
        lock.unlock()

        isRecording = true
        controlQueue.async { [weak self] in
            guard let self else { return }
            do {
                try self.beginCapture(writingTo: url)
            } catch {
                FileHandle.standardError.write(Data(
                    "warning: screen track unavailable, recording audio only — \(error)\n".utf8
                ))
                self.teardownWriter()
            }
        }
    }

    /// Stop capturing and finalize the video. Idempotent. Blocks until the
    /// file is playable, because transcription and the on_stop hook run right
    /// after and must not observe a half-written session.
    func stop() {
        lock.lock()
        guard wantsRecording else { lock.unlock(); return }
        wantsRecording = false
        lock.unlock()

        isRecording = false

        // Serial queue: this lands after any in-flight startup, so we never
        // tear down a stream that is still being built.
        let done = DispatchSemaphore(value: 0)
        controlQueue.async { [weak self] in
            self?.endCapture()
            done.signal()
        }
        if done.wait(timeout: .now() + 40) == .timedOut {
            FileHandle.standardError.write(Data("screen track teardown timed out\n".utf8))
        }
    }

    // MARK: -

    private func beginCapture(writingTo url: URL) throws {
        let display = try mainDisplay()
        let (width, height) = Self.captureSize(for: display)

        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(
            value: 1,
            timescale: CMTimeScale(max(1, Config.screenFPS()))
        )
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorSpaceName = CGColorSpace.sRGB
        config.showsCursor = true
        // quill already captures system audio through the Core Audio tap;
        // a second copy here would only be another thing to keep in sync.
        config.capturesAudio = false
        config.queueDepth = 5

        try makeWriter(url: url, width: width, height: height)

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        } catch {
            teardownWriter()
            throw RecorderError.captureUnavailable(error)
        }

        let failure = Box<Error>()
        let sem = DispatchSemaphore(value: 0)
        stream.startCapture { error in
            failure.value = error
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 10) == .success else {
            teardownWriter()
            throw RecorderError.writerStartFailed("timed out starting screen capture")
        }
        if let error = failure.value {
            teardownWriter()
            throw RecorderError.captureUnavailable(error)
        }

        // A stop() that arrived while we were still negotiating already ran
        // its teardown against nothing. Don't leave a live stream behind it.
        lock.lock()
        let stillWanted = wantsRecording
        lock.unlock()
        guard stillWanted else {
            stream.stopCapture { _ in }
            teardownWriter()
            return
        }

        self.stream = stream
    }

    private func endCapture() {
        if let stream {
            let sem = DispatchSemaphore(value: 0)
            stream.stopCapture { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 5)
        }
        stream = nil

        lock.lock()
        let input = self.input
        let writer = self.writer
        let didStart = sessionStarted
        self.input = nil
        self.writer = nil
        lock.unlock()

        // Never finalize a writer that never got a frame — startSession was
        // never called, so finishWriting would fail and leave a 0-byte file.
        guard let writer, didStart, writer.status == .writing else {
            writer?.cancelWriting()
            return
        }

        input?.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        if sem.wait(timeout: .now() + 30) == .timedOut {
            FileHandle.standardError.write(Data("screen track finalize timed out\n".utf8))
        }
    }

    // MARK: -

    private func mainDisplay() throws -> SCDisplay {
        let result = Box<Result<SCShareableContent, Error>>()
        let sem = DispatchSemaphore(value: 0)
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) {
            content, error in
            if let content {
                result.value = .success(content)
            } else {
                result.value = .failure(error ?? RecorderError.noDisplay)
            }
            sem.signal()
        }
        guard sem.wait(timeout: .now() + 10) == .success, let value = result.value else {
            throw RecorderError.noDisplay
        }

        switch value {
        case .failure(let error):
            throw RecorderError.captureUnavailable(error)
        case .success(let content):
            let mainID = CGMainDisplayID()
            guard
                let display = content.displays.first(where: { $0.displayID == mainID })
                    ?? content.displays.first
            else { throw RecorderError.noDisplay }
            return display
        }
    }

    /// Scale the display down to the configured target height, preserving
    /// aspect ratio. Encoders want even dimensions.
    private static func captureSize(for display: SCDisplay) -> (Int, Int) {
        let target = Double(Config.screenHeight())
        let w = Double(display.width)
        let h = Double(display.height)
        guard w > 0, h > 0 else { return (1280, 832) }

        let scale = min(1.0, target / h)
        let width = max(2, Int((w * scale / 2).rounded()) * 2)
        let height = max(2, Int((h * scale / 2).rounded()) * 2)
        return (width, height)
    }

    private func makeWriter(url: URL, width: Int, height: Int) throws {
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        } catch {
            throw RecorderError.fileCreationFailed(error)
        }

        // Flush a fragment every few seconds so a crash mid-meeting leaves a
        // playable prefix instead of an unfinalized stub.
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 1)

        let fps = max(1, Config.screenFPS())
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Config.screenBitrate(),
                AVVideoExpectedSourceFrameRateKey: fps,
                // A keyframe every 5s keeps seeking usable without spending
                // the bitrate a per-second keyframe would on static slides.
                AVVideoMaxKeyFrameIntervalDurationKey: 5,
            ],
        ]

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true

        guard writer.canAdd(input) else {
            throw RecorderError.writerStartFailed("writer rejected the HEVC input")
        }
        writer.add(input)

        guard writer.startWriting() else {
            throw RecorderError.writerStartFailed(
                writer.error?.localizedDescription ?? "unknown error"
            )
        }

        lock.lock()
        self.writer = writer
        self.input = input
        sessionStarted = false
        lock.unlock()
    }

    private func teardownWriter() {
        lock.lock()
        let writer = self.writer
        self.writer = nil
        self.input = nil
        sessionStarted = false
        lock.unlock()
        writer?.cancelWriting()
    }
}

extension ScreenRecorder: SCStreamOutput {
    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen, sampleBuffer.isValid else { return }

        // ScreenCaptureKit keeps emitting frames when nothing on screen has
        // changed; only `.complete` ones carry new pixels. Dropping the rest
        // is most of the size win on a slide nobody is advancing.
        guard
            let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sampleBuffer,
                createIfNecessary: false
            ) as? [[SCStreamFrameInfo: Any]],
            let raw = attachments.first?[.status] as? Int,
            SCFrameStatus(rawValue: raw) == .complete
        else { return }

        lock.lock()
        guard let writer, let input, writer.status == .writing else {
            lock.unlock()
            return
        }
        if !sessionStarted {
            writer.startSession(atSourceTime: sampleBuffer.presentationTimeStamp)
            sessionStarted = true
            _firstBufferAt = Date()
        }
        let ready = input.isReadyForMoreMediaData
        lock.unlock()

        // Dropping a frame the encoder isn't ready for is correct here: this
        // is a screen recording, not a source of truth we can stall for.
        if ready { input.append(sampleBuffer) }
    }
}

extension ScreenRecorder: SCStreamDelegate {
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        FileHandle.standardError.write(Data("screen track stopped: \(error)\n".utf8))
    }
}
