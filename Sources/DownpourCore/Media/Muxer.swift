import AVFoundation
import Foundation

/// Turns joined stream parts into one ordinary video file. Never re-encodes.
enum Muxer {
    /// `turns` are the places in the file where something else begins, if the playlist says so.
    struct Input { var url: URL; var container: String; var isVideo: Bool; var turns: [Int] = [] }

    /// Returns the finished file, whose extension says what it turned out to be.
    /// - Parameters:
    ///   - soundOnly: leaves out the picture. This works for MP4.
    ///   - say: gets a sentence for the user if the file isn't quite what they expect.
    static func mux(_ given: [Input], in work: URL, soundOnly: Bool = false, say: (String) -> Void = { _ in }) async throws -> URL {
        // Sites aren't always right about what they send.
        let inputs = given.map { Input(url: $0.url, container: container(of: $0.url) ?? $0.container, isVideo: $0.isVideo) }, files = inputs.map(\.url), kinds = Set(inputs.map(\.container))
        let turns = given.filter { !$0.turns.isEmpty }.reduce(into: [URL: [Int]]()) { $0[$1.url] = $1.turns }
        if soundOnly { return try MP4Joiner.join(files, in: work, soundOnly: true, turns: turns, say: say) }
        // A file that is complete can have more in it than a picture and a sound, such as other languages. And an MP3 is one.
        if inputs.count == 1, isComplete(inputs[0]) { return try keep(inputs[0], in: work) }
        // Everything else makes a second copy.
        try PartFile.makeSure(of: PartFile.size(of: files), in: work)

        var problem: DownloadError?
        do {
            if kinds == ["webm"] { return try WebMJoiner.join(files, in: work, say: say) }
            if !kinds.contains("webm") { return try MP4Joiner.join(files, in: work, turns: turns, say: say) }
        } catch let e as DownloadError {
            // Others may still make something of it. When there is no room, or it is protected, they can't do better.
            switch e { case .damaged, .unsupported: problem = e; default: throw e }
        }

        // A stream that doesn't fit into an MP4 stays one. Players that know such things take it as it is, and ffmpeg would
        // lose everything after an advert.
        if inputs.count > 1 || kinds.isDisjoint(with: ["ts", "aac"]) {
            let mp4 = work.appendingPathComponent("output.mp4")
            try? FileManager.default.removeItem(at: mp4)
            if let ffmpeg = Tool.find("ffmpeg") {
                if try await run(ffmpeg, inputs, to: mp4, extra: ["-movflags", "+faststart", "-f", "mp4"]) { return mp4 }
                // VP9, Opus and a few others don't belong in MP4 on every version of ffmpeg.
                let mkv = work.appendingPathComponent("output.mkv")
                if try await run(ffmpeg, inputs, to: mkv, extra: ["-f", "matroska"]) { return mkv }
            }
            if kinds == ["mp4"], problem != .damaged, try await passthrough(inputs, to: mp4) { return mp4 }
        }
        guard inputs.count == 1 else { throw problem ?? .unsupported("The sound and picture of this video don’t fit together. Try another quality.") }
        let file = try keep(inputs[0], in: work)
        if problem == .damaged { say("Much of this video is damaged, so it may not play to the end.") }
        else if file.pathExtension == "ts" { say("Not everything in this video fits into an MP4, so it stays a .ts file. VLC and IINA play it.") }
        return file
    }

    private static func isComplete(_ input: Input) -> Bool {
        switch input.container {
        case "mp4": MP4Joiner.isComplete(input.url)
        case "webm": WebMJoiner.isComplete(input.url)
        case "ts", "aac": false
        default: true
        }
    }

    /// Nothing to join, so it stays as it is. Unless it isn't a video at all: a server can call an error message one, too.
    private static func keep(_ input: Input, in work: URL) throws -> URL {
        let head = beginning(of: input.url) ?? Data(), type = ContentFinder.contents(head)
        // There are kinds of video that nobody here knows. Then the site knows better, as long as it doesn't call them by a name that is known.
        guard type.map({ $0.hasPrefix("video/") || $0.hasPrefix("audio/") || $0 == ContentFinder.piece }) ?? (!head.isEmpty && !["ts", "aac", "mp4", "webm"].contains(input.container)) else {
            throw DownloadError.unsupported("What the site sent isn’t a video. Try again later, or choose another quality.")
        }
        let plain = work.appendingPathComponent("output." + (type == "video/x-matroska" ? "mkv" : input.container))
        try? FileManager.default.removeItem(at: plain)
        try FileManager.default.moveItem(at: input.url, to: plain)
        if input.container == "mp4" { MP4Joiner.makePlayable(plain) }
        return plain
    }

    private static func beginning(of file: URL) -> Data? {
        guard let h = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? h.close() }
        return try? h.read(upToCount: 377)
    }

    /// What its beginning says it is, see `ContentFinder.contents`.
    static func kind(of file: URL) -> String? { beginning(of: file).flatMap(ContentFinder.contents) }
    /// Whether a site has sent a page instead of what was asked for: "please log in", say.
    static func isWebPage(_ file: URL) -> Bool { kind(of: file) == "text/html" }

    /// What a file really is, judging by how it begins.
    static func container(of file: URL) -> String? {
        guard let head = beginning(of: file), head.count >= 12 else { return nil }
        if head.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) { return "webm" }
        if ["ftyp", "styp", "moov", "moof", "sidx", "emsg", "prft"].contains(String(decoding: head[4..<8], as: UTF8.self)) { return "mp4" }
        if head.count == 377, head[0] == 0x47, head[188] == 0x47, head[376] == 0x47 { return "ts" }
        if head[0] == 0xFF, head[1] & 0xF6 == 0xF0 { return "aac" }
        return nil
    }

    /// Whether there are pictures and sound in a film, and not only noise that looks like them from the outside. macOS says so when it
    /// decodes them. What it doesn't know is no reason for doubt, and neither is one damaged place, or a silent one that needed no key.
    /// - Parameter times: where to look, in seconds. The first is where it begins.
    static func isReadable(_ film: URL, at times: [Double]) async -> Bool {
        let asset = AVURLAsset(url: film)
        for (type, settings) in [(AVMediaType.video, [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)]), (.audio, [AVFormatIDKey: Int(kAudioFormatLinearPCM)])] {
            guard let track = try? await asset.loadTracks(withMediaType: type).first else { continue }
            var good = 0, bad = 0
            for time in times {
                guard let reader = try? AVAssetReader(asset: asset), case let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings), reader.canAdd(output) else { continue }
                reader.timeRange = CMTimeRange(start: CMTime(seconds: time, preferredTimescale: 600), duration: CMTime(value: 2, timescale: 1))
                reader.add(output)
                reader.startReading()
                // A single moment of noise can pass for sound. Two seconds of it can't.
                var isThere = false
                while output.copyNextSampleBuffer() != nil { isThere = true }
                if (reader.error as? AVError)?.code == .decodeFailed { bad += 1 } else if isThere { good += 1 }
            }
            // Not every film has pictures that can stand alone, except for the first. Then it can only be read from there.
            if type == .video ? bad > 0 && good == 0 : bad > good { return false }
        }
        return true
    }

    private static func run(_ ffmpeg: URL, _ inputs: [Input], to output: URL, extra: [String]) async throws -> Bool {
        // The input came from the internet. Naming its format and allowing only files stops a
        // disguised playlist from making ffmpeg open other files or addresses.
        var arguments = ["-hide_banner", "-loglevel", "error", "-nostdin", "-y"]
        for i in inputs {
            guard let format = ["ts": "mpegts", "mp4": "mov", "webm": "matroska", "aac": "aac", "mp3": "mp3"][i.container] else { return false }
            arguments += ["-protocol_whitelist", "file", "-f", format, "-i", i.url.path]
        }
        arguments += inputs.count > 1 ? ["-map", "0:v:0", "-map", "1:a:0"] : ["-map", "0:v?", "-map", "0:a?"]
        arguments += ["-c", "copy"] + extra + [output.path]
        return try await Tool.run(ffmpeg, arguments).status == 0 && isWhole(output, inputs)
    }

    /// Others can stop at the first thing they don't understand, and still call it a success. Nothing is encoded anew, so what
    /// comes out has to be about as large as what went in.
    private static func isWhole(_ output: URL, _ inputs: [Input]) -> Bool {
        if PartFile.size(of: [output]) > PartFile.size(of: inputs.map(\.url)) / 4 * 3 { return true }
        try? FileManager.default.removeItem(at: output)
        return false
    }

    /// Apple's own frameworks can join MP4 tracks too. They know formats that Downpour doesn't, but they aren't as exact.
    private static func passthrough(_ inputs: [Input], to output: URL) async throws -> Bool {
        let composition = AVMutableComposition()
        for input in inputs {
            let asset = AVURLAsset(url: input.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]), before = composition.tracks.count
            let types: [AVMediaType] = inputs.count == 1 ? [.video, .audio] : [input.isVideo ? .video : .audio]
            for type in types {
                guard let track = try? await asset.loadTracks(withMediaType: type).first,
                      let range = try? await track.load(.timeRange), range.duration > .zero,
                      let target = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
                try target.insertTimeRange(range, of: track, at: .zero)
            }
            // Better none at all than a video without its sound.
            guard composition.tracks.count > before else { return false }
        }
        guard !composition.tracks.isEmpty,
              let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else { return false }
        export.outputURL = output
        export.outputFileType = .mp4
        export.shouldOptimizeForNetworkUse = true
        await export.export()
        return export.status == .completed && isWhole(output, inputs)
    }
}
