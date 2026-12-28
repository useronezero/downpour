import AVFoundation
import CoreMedia
import Foundation

/// Converts MPEG transport streams with H.264 or HEVC video and AAC sound to MP4, without ffmpeg and
/// without re-encoding.
enum TSRemuxer {
    /// Leaves nothing behind if it doesn't work out.
    static func remux(_ inputs: [URL], to output: URL) async throws {
        let folder = output.deletingLastPathComponent()
        // The system writes to a file beside it at first, whose name begins the same.
        func clear() {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(output.lastPathComponent) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
        }
        clear()
        do { try await write(inputs, to: output) } catch {
            clear()
            // When a disk is full, the system doesn't always say so.
            if !Task.isCancelled { try PartFile.makeSure(of: PartFile.size(of: inputs), in: folder) }
            throw error
        }
    }

    private static func write(_ inputs: [URL], to output: URL) async throws {
        var streams: [Demuxed] = []
        for url in inputs { streams.append(try demux(try Data(contentsOf: url, options: .mappedIfSafe))) }
        let video = streams.lazy.compactMap(\.video).first
        let audio = streams.lazy.compactMap(\.audio).first
        guard video != nil || audio != nil else { throw DownloadError.unsupported("No supported tracks.") }

        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        var feeds: [(AVAssetWriterInput, [CMSampleBuffer])] = []
        // Both tracks keep their original clock, so sound stays in step with the picture.
        let zero = [video?.first, audio?.first].compactMap { $0 }.min() ?? 0
        if let video { feeds.append((AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: video.format), try video.samples(from: zero))) }
        if let audio { feeds.append((AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audio.format), try audio.samples(from: zero))) }
        for (input, _) in feeds {
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw DownloadError.unsupported("Unsupported track.") }
            writer.add(input)
        }
        guard writer.startWriting() else { throw writer.error ?? DownloadError.unsupported("Couldn't write the video.") }
        writer.startSession(atSourceTime: .zero)

        await withTaskGroup(of: Void.self) { group in
            for feed in feeds {
                // Each is only ever touched by its own task.
                nonisolated(unsafe) let (input, samples) = feed, writer = writer
                group.addTask {
                    // `requestMediaDataWhenReady` is made for this. But once in a few thousand times, on a busy Mac, its call
                    // never comes, and the video would never be finished.
                    for sample in samples {
                        while !input.isReadyForMoreMediaData, writer.status == .writing, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
                        // Not when it isn't ready: that would be an exception, which nobody can catch.
                        guard input.isReadyForMoreMediaData, !Task.isCancelled, input.append(sample) else { break }
                    }
                    input.markAsFinished()
                }
            }
        }
        if Task.isCancelled { writer.cancelWriting(); throw CancellationError() }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? DownloadError.unsupported("Couldn't write the video.") }
    }

    // MARK: Tracks

    struct Track {
        struct Sample { var data: Data; var pts: Int64; var dts: Int64; var isKey: Bool }
        var format: CMFormatDescription
        var items: [Sample]
        /// Units of 1/90000 s. Audio frames are spaced by `frame` instead when it is set.
        var frame: CMTime?
        var first: Int64 { items.first?.dts ?? 0 }

        func samples(from zero: Int64) throws -> [CMSampleBuffer] {
            try items.indices.map { i in
                let s = items[i]
                var block: CMBlockBuffer?
                CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: s.data.count, blockAllocator: nil,
                                                   customBlockSource: nil, offsetToData: 0, dataLength: s.data.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
                guard let block else { throw DownloadError.unsupported("Out of memory.") }
                s.data.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: s.data.count) }
                let next = i + 1 < items.count ? items[i + 1].dts - s.dts : i > 0 ? s.dts - items[i - 1].dts : 3000
                var timing = CMSampleTimingInfo(duration: frame ?? CMTime(value: max(1, next), timescale: 90000),
                                                presentationTimeStamp: CMTime(value: s.pts - zero, timescale: 90000),
                                                decodeTimeStamp: frame != nil ? .invalid : CMTime(value: s.dts - zero, timescale: 90000))
                var size = s.data.count
                var sample: CMSampleBuffer?
                CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 1,
                                          sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample)
                guard let sample else { throw DownloadError.unsupported("Couldn't build the video.") }
                if frame == nil, !s.isKey,
                   let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
                    list.first?[kCMSampleAttachmentKey_NotSync] = true
                }
                return sample
            }
        }
    }

    struct Demuxed { var video: Track?; var audio: Track? }

    // MARK: Transport stream

    private struct Packet { var data = Data(); var pts: Int64 = 0; var dts: Int64 = 0 }

    static func demux(_ ts: Data) throws -> Demuxed {
        if ts.count > 1, ts[ts.startIndex] == 0xFF || ts.prefix(3) == Data("ID3".utf8) {
            return Demuxed(video: nil, audio: try adts(ts, pts: 0)) // a bare AAC file
        }
        var programMap: Int?
        var videoPID: Int?, audioPID: Int?, videoType = 0
        var open: [Int: Packet] = [:]
        var video: [Packet] = [], audio: [Packet] = []

        ts.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            var p = 0
            while p + 188 <= b.count {
                guard b[p] == 0x47 else { p += 1; continue } // out of step: look for the next packet
                defer { p += 188 }
                let starts = b[p + 1] & 0x40 != 0
                let pid = Int(b[p + 1] & 0x1F) << 8 | Int(b[p + 2])
                let adaptation = (b[p + 3] >> 4) & 3
                var i = p + 4
                if adaptation & 2 != 0 { i += 1 + Int(b[i]) }
                guard adaptation & 1 != 0, i < p + 188 else { continue }
                let end = p + 188

                if pid == 0 || pid == programMap {
                    if starts { i += 1 + Int(b[i]) }
                    guard i + 12 < end else { continue }
                    let length = Int(b[i + 1] & 0x0F) << 8 | Int(b[i + 2])
                    let stop = min(end, i + 3 + length - 4)
                    if pid == 0, b[i] == 0 {
                        var e = i + 8
                        while e + 4 <= stop {
                            if Int(b[e]) << 8 | Int(b[e + 1]) != 0 { programMap = Int(b[e + 2] & 0x1F) << 8 | Int(b[e + 3]); break }
                            e += 4
                        }
                    } else if b[i] == 2 {
                        var e = i + 12 + (Int(b[i + 10] & 0x0F) << 8 | Int(b[i + 11]))
                        while e + 5 <= stop {
                            let type = Int(b[e]), stream = Int(b[e + 1] & 0x1F) << 8 | Int(b[e + 2])
                            if [0x1B, 0x24].contains(type), videoPID == nil { videoPID = stream; videoType = type }
                            if type == 0x0F, audioPID == nil { audioPID = stream }
                            e += 5 + (Int(b[e + 3] & 0x0F) << 8 | Int(b[e + 4]))
                        }
                    }
                    continue
                }
                guard pid == videoPID || pid == audioPID else { continue }
                if starts {
                    if let done = open[pid] { if pid == videoPID { video.append(done) } else { audio.append(done) } }
                    open[pid] = nil
                    guard i + 9 < end, b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 else { continue }
                    func stamp(_ o: Int) -> Int64 {
                        Int64(b[o] >> 1 & 7) << 30 | Int64(b[o + 1]) << 22 | Int64(b[o + 2] >> 1) << 15 | Int64(b[o + 3]) << 7 | Int64(b[o + 4] >> 1)
                    }
                    var packet = Packet()
                    let flags = b[i + 7] >> 6
                    if flags & 2 != 0, i + 14 <= end { packet.pts = stamp(i + 9); packet.dts = packet.pts }
                    if flags == 3, i + 19 <= end { packet.dts = stamp(i + 14) }
                    i += 9 + Int(b[i + 8])
                    if i < end { packet.data.append(UnsafeBufferPointer(rebasing: b[i..<end])) }
                    open[pid] = packet
                } else if open[pid] != nil {
                    open[pid]!.data.append(UnsafeBufferPointer(rebasing: b[i..<end]))
                }
            }
        }
        if let v = videoPID, let last = open[v] { video.append(last) }
        if let a = audioPID, let last = open[a] { audio.append(last) }
        unwrap(&video); unwrap(&audio)
        if videoPID == nil && audioPID == nil { throw DownloadError.unsupported("Not a transport stream.") }

        let sound = audio.isEmpty ? nil : try adts(audio.reduce(into: Data()) { $0.append($1.data) }, pts: audio[0].pts)
        return Demuxed(video: video.isEmpty ? nil : try pictures(video, hevc: videoType == 0x24), audio: sound)
    }

    /// Clocks are 33 bits and wrap around after 26 hours, sometimes in the middle of a recording.
    private static func unwrap(_ packets: inout [Packet]) {
        var offset: Int64 = 0, last: Int64?
        for i in packets.indices {
            var d = packets[i].dts + offset
            if let last, d < last - 1 << 32 { offset += 1 << 33; d += 1 << 33 }
            packets[i].pts += offset
            packets[i].dts = d
            last = d
        }
    }

    // MARK: Video

    private static func pictures(_ packets: [Packet], hevc: Bool) throws -> Track {
        var parameterSets: [Int: Data] = [:]
        var items: [Track.Sample] = []
        for packet in packets {
            var body = Data()
            var isKey = false
            for unit in units(packet.data) {
                guard let head = unit.first else { continue }
                let type = hevc ? Int(head >> 1 & 0x3F) : Int(head & 0x1F)
                if hevc ? (32...34).contains(type) : (type == 7 || type == 8) {
                    if parameterSets[type] == nil { parameterSets[type] = Data(unit) }
                    continue
                }
                if hevc ? type == 35 : type == 9 { continue } // access unit delimiters have no place in MP4
                if hevc ? (16...21).contains(type) : type == 5 { isKey = true }
                withUnsafeBytes(of: UInt32(unit.count).bigEndian) { body.append(contentsOf: $0) }
                body.append(unit)
            }
            if !body.isEmpty { items.append(.init(data: body, pts: packet.pts, dts: packet.dts, isKey: isKey)) }
        }
        let sets = (hevc ? [32, 33, 34] : [7, 8]).compactMap { parameterSets[$0] }
        guard sets.count == (hevc ? 3 : 2), !items.isEmpty else { throw DownloadError.unsupported("No picture found.") }

        // Decode times must never go backwards, even across a splice.
        for i in items.indices.dropFirst() where items[i].dts <= items[i - 1].dts { items[i].dts = items[i - 1].dts + 1 }

        var format: CMFormatDescription?
        let status = withPointers(sets) { pointers, sizes in
            hevc ? CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                                                                       parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
                 : CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: pointers.count, parameterSetPointers: pointers,
                                                                       parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &format)
        }
        guard status == noErr, let format else { throw DownloadError.unsupported("Unreadable picture format.") }
        return Track(format: format, items: items)
    }

    private static func withPointers<R>(_ sets: [Data], _ body: ([UnsafePointer<UInt8>], [Int]) -> R) -> R {
        let copies = sets.map { set -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: set.count)
            set.copyBytes(to: p, count: set.count)
            return p
        }
        defer { copies.forEach { $0.deallocate() } }
        return body(copies.map { UnsafePointer($0) }, sets.map(\.count))
    }

    /// Splits on the 00 00 01 markers between NAL units.
    private static func units(_ data: Data) -> [Data] {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [Data] in
            let b = raw.bindMemory(to: UInt8.self)
            var result: [Data] = []
            var start: Int?
            var i = 0
            while i + 2 < b.count {
                if b[i + 2] > 1 { i += 3; continue }
                if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                    if let start { result.append(trimmed(b, start, i)) }
                    start = i + 3
                    i += 3
                } else { i += 1 }
            }
            if let start, start < b.count { result.append(trimmed(b, start, b.count)) }
            return result
        }
    }

    private static func trimmed(_ b: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> Data {
        var end = end
        while end > start, b[end - 1] == 0 { end -= 1 }
        return Data(UnsafeBufferPointer(rebasing: b[start..<end]))
    }

    // MARK: Sound

    private static let sampleRates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

    private static func adts(_ data: Data, pts: Int64) throws -> Track {
        var items: [Track.Sample] = []
        var format: CMFormatDescription?
        var rate = 44100
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            var i = 0
            while i + 7 <= b.count {
                guard b[i] == 0xFF, b[i + 1] & 0xF6 == 0xF0 else { i += 1; continue }
                let header = b[i + 1] & 1 == 1 ? 7 : 9
                let length = Int(b[i + 3] & 3) << 11 | Int(b[i + 4]) << 3 | Int(b[i + 5] >> 5)
                guard length > header, i + length <= b.count else { i += 1; continue }
                if format == nil {
                    let object = Int(b[i + 2] >> 6) + 1, index = Int(b[i + 2] >> 2 & 0xF)
                    let channels = Int(b[i + 2] & 1) << 2 | Int(b[i + 3] >> 6)
                    guard index < sampleRates.count else { i += 1; continue }
                    rate = sampleRates[index]
                    let config: [UInt8] = [UInt8(object << 3 | index >> 1), UInt8(index & 1) << 7 | UInt8(channels << 3)]
                    var description = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: UInt32(object),
                                                                  mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0,
                                                                  mChannelsPerFrame: UInt32(max(1, channels)), mBitsPerChannel: 0, mReserved: 0)
                    let cookie = esds(config)
                    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: cookie.count,
                                                   magicCookie: cookie, extensions: nil, formatDescriptionOut: &format)
                }
                let n = Int64(items.count) * 1024 * 90000 / Int64(rate)
                items.append(.init(data: Data(UnsafeBufferPointer(rebasing: b[(i + header)..<(i + length)])), pts: pts + n, dts: pts + n, isKey: true))
                i += length
            }
        }
        guard let format, !items.isEmpty else { throw DownloadError.unsupported("No sound found.") }
        return Track(format: format, items: items, frame: CMTime(value: 1024, timescale: CMTimeScale(rate)))
    }

    /// The decoder settings, wrapped the way Core Audio expects them.
    private static func esds(_ config: [UInt8]) -> [UInt8] {
        let decoder: [UInt8] = [0x40, 0x15, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x05, UInt8(config.count)] + config
        return [0x03, UInt8(3 + 2 + decoder.count + 3), 0, 0, 0, 0x04, UInt8(decoder.count - 0)] + decoder + [0x06, 0x01, 0x02]
    }
}
