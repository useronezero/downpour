import AVFoundation
import Foundation

/// Turns joined stream parts into one ordinary video file. Never re-encodes.
enum Muxer {
    struct Input { var url: URL; var container: String; var isVideo: Bool }

    /// Returns the finished file, whose extension says what it turned out to be.
    static func mux(_ inputs: [Input], in work: URL) async throws -> URL {
        let mp4 = work.appendingPathComponent("output.mp4")
        try? FileManager.default.removeItem(at: mp4)

        if let ffmpeg = Tool.find("ffmpeg") {
            if try await run(ffmpeg, inputs, to: mp4, extra: ["-movflags", "+faststart", "-f", "mp4"]) { return mp4 }
            // VP9, Opus and a few others don't belong in MP4 on every version of ffmpeg.
            let mkv = work.appendingPathComponent("output.mkv")
            if try await run(ffmpeg, inputs, to: mkv, extra: ["-f", "matroska"]) { return mkv }
        }

        if inputs.allSatisfy({ $0.container == "mp4" }), try await passthrough(inputs, to: mp4) { return mp4 }
        if inputs.allSatisfy({ ["ts", "aac"].contains($0.container) }) {
            do {
                try await TSRemuxer.remux(inputs.map(\.url), to: mp4)
                return mp4
            } catch { try? FileManager.default.removeItem(at: mp4) }
        }

        guard inputs.count == 1 else {
            throw DownloadError.unsupported("Joining this video's sound and picture needs ffmpeg. Install it with “brew install ffmpeg”, then resume.")
        }
        let plain = work.appendingPathComponent("output." + inputs[0].container)
        try? FileManager.default.removeItem(at: plain)
        try FileManager.default.moveItem(at: inputs[0].url, to: plain)
        return plain
    }

    private static func run(_ ffmpeg: URL, _ inputs: [Input], to output: URL, extra: [String]) async throws -> Bool {
        // The input came from the internet. Naming its format and allowing only files stops a
        // disguised playlist from making ffmpeg open other files or addresses.
        var arguments = ["-hide_banner", "-loglevel", "error", "-nostdin", "-y"]
        for i in inputs {
            let format = ["ts": "mpegts", "mp4": "mov", "webm": "matroska"][i.container] ?? i.container
            arguments += ["-protocol_whitelist", "file", "-f", format, "-i", i.url.path]
        }
        arguments += inputs.count > 1 ? ["-map", "0:v:0", "-map", "1:a:0"] : ["-map", "0:v?", "-map", "0:a?"]
        arguments += ["-c", "copy"] + extra + [output.path]
        let result = try await Tool.run(ffmpeg, arguments)
        let size = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int64) ?? 0
        if result.status == 0, size > 0 { return true }
        try? FileManager.default.removeItem(at: output)
        return false
    }

    /// Apple's own frameworks can join MP4 tracks without any extra software.
    private static func passthrough(_ inputs: [Input], to output: URL) async throws -> Bool {
        let composition = AVMutableComposition()
        for input in inputs {
            let asset = AVURLAsset(url: input.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let types: [AVMediaType] = inputs.count == 1 ? [.video, .audio] : [input.isVideo ? .video : .audio]
            for type in types {
                guard let track = try? await asset.loadTracks(withMediaType: type).first,
                      let range = try? await track.load(.timeRange),
                      let target = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                try? target.insertTimeRange(range, of: track, at: .zero)
            }
        }
        guard !composition.tracks.isEmpty,
              let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else { return false }
        export.outputURL = output
        export.outputFileType = .mp4
        export.shouldOptimizeForNetworkUse = true
        await export.export()
        return export.status == .completed
    }
}
