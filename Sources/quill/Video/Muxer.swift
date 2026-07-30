import AVFoundation
import Foundation

/// Folds the two audio tracks into the screen recording so `screen.mp4` is a
/// single file you can just play.
///
/// The tracks are captured separately and stay that way on disk — transcription
/// needs them clean and unmixed, and mic-vs-system is what makes speaker tagging
/// free. But a silent video is a broken video, so once a session is finished we
/// mix a copy of the audio into it.
///
/// Two passes, both deliberate:
///
///  1. Mix mic + system into one AAC track. Exporting a composition as M4A is
///     what collapses several audio tracks into one — leaving them as separate
///     tracks would look fine in QuickTime and play only the first one in a
///     browser `<video>`, which is exactly where the Recordings tab plays it.
///  2. Mux that audio onto the video with a **passthrough** export, so the HEVC
///     bitstream is copied rather than re-encoded. Re-encoding an hour of
///     screen capture to attach an audio track would be slow and would throw
///     away quality for nothing.
enum Muxer {
    enum MuxError: Error, CustomStringConvertible {
        case noVideo
        case noAudio
        case exportFailed(String, Error?)

        var description: String {
            switch self {
            case .noVideo: return "no screen.mp4 to attach audio to"
            case .noAudio: return "no audio tracks found to attach"
            case .exportFailed(let stage, let e):
                return "\(stage) failed: \(e?.localizedDescription ?? "unknown")"
            }
        }
    }

    /// Attach mixed audio to `screen.mp4` in place. No-op when the session has
    /// no video, or when the video already carries audio (so re-running over an
    /// already-processed session is harmless).
    static func attachAudio(in dir: URL) async throws {
        let video = dir.appendingPathComponent("screen.mp4")
        guard FileManager.default.fileExists(atPath: video.path) else {
            throw MuxError.noVideo
        }
        let existing = AVURLAsset(url: video)
        if try await !existing.loadTracks(withMediaType: .audio).isEmpty { return }

        let offsets = readOffsets(dir)
        let videoOffset = offsets["screen"] ?? 0

        // Each track records how far it started after the earliest one, so the
        // shift we want is relative to when the video began, not to zero.
        var sources: [(url: URL, shiftMs: Int)] = []
        for name in ["mic", "system"] {
            let url = dir.appendingPathComponent("\(name).caf")
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            sources.append((url, (offsets[name] ?? 0) - videoOffset))
        }
        guard !sources.isEmpty else { throw MuxError.noAudio }

        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("quill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }

        let mixed = temp.appendingPathComponent("mixed.m4a")
        try await mixAudio(sources: sources, to: mixed)

        let combined = temp.appendingPathComponent("combined.mp4")
        try await mux(video: video, audio: mixed, to: combined)

        // Swap in only after a successful export — a failed mux must never cost
        // the user the video they already have.
        _ = try FileManager.default.replaceItemAt(video, withItemAt: combined)
    }

    // MARK: -

    private static func readOffsets(_ dir: URL) -> [String: Int] {
        guard
            let data = try? Data(contentsOf: dir.appendingPathComponent("meta.json")),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let offsets = json["start_offset_ms"] as? [String: Int]
        else { return [:] }
        return offsets
    }

    private static func mixAudio(sources: [(url: URL, shiftMs: Int)], to output: URL) async throws {
        let composition = AVMutableComposition()

        for source in sources {
            let asset = AVURLAsset(url: source.url)
            guard let sourceTrack = try await asset.loadTracks(withMediaType: .audio).first else {
                continue
            }
            guard let track = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else { continue }

            let duration = try await asset.load(.duration)
            let shift = CMTime(value: CMTimeValue(abs(source.shiftMs)), timescale: 1000)

            if source.shiftMs >= 0 {
                // Audio started after the video: hold it back by the gap.
                try track.insertTimeRange(
                    CMTimeRange(start: .zero, duration: duration),
                    of: sourceTrack,
                    at: shift
                )
            } else {
                // Audio started first: drop the head that predates the video,
                // rather than letting everything drift out of sync.
                guard duration > shift else { continue }
                try track.insertTimeRange(
                    CMTimeRange(start: shift, duration: duration - shift),
                    of: sourceTrack,
                    at: .zero
                )
            }
        }

        guard let export = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetAppleM4A
        ) else {
            throw MuxError.exportFailed("audio mix setup", nil)
        }
        try await run(export, to: output, as: .m4a, stage: "audio mix")
    }

    private static func mux(video: URL, audio: URL, to output: URL) async throws {
        let composition = AVMutableComposition()

        let videoAsset = AVURLAsset(url: video)
        guard let sourceVideo = try await videoAsset.loadTracks(withMediaType: .video).first,
              let videoTrack = composition.addMutableTrack(
                  withMediaType: .video,
                  preferredTrackID: kCMPersistentTrackID_Invalid
              )
        else { throw MuxError.noVideo }
        let videoDuration = try await videoAsset.load(.duration)
        try videoTrack.insertTimeRange(
            CMTimeRange(start: .zero, duration: videoDuration),
            of: sourceVideo,
            at: .zero
        )

        let audioAsset = AVURLAsset(url: audio)
        if let sourceAudio = try await audioAsset.loadTracks(withMediaType: .audio).first,
           let audioTrack = composition.addMutableTrack(
               withMediaType: .audio,
               preferredTrackID: kCMPersistentTrackID_Invalid
           ) {
            // Deliberately NOT clamped to the video length. A screen that stops
            // changing stops producing frames, so the video track can end well
            // before the meeting does — trimming the audio to match would throw
            // away whatever was said after the last visual change. A frozen or
            // black tail is a far smaller problem than missing speech.
            let audioDuration = try await audioAsset.load(.duration)
            try audioTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: audioDuration),
                of: sourceAudio,
                at: .zero
            )
        }

        guard let export = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            throw MuxError.exportFailed("mux setup", nil)
        }
        try await run(export, to: output, as: .mp4, stage: "mux")
    }

    private static func run(
        _ export: AVAssetExportSession,
        to output: URL,
        as type: AVFileType,
        stage: String
    ) async throws {
        do {
            try await export.export(to: output, as: type)
        } catch {
            throw MuxError.exportFailed(stage, error)
        }
    }
}
