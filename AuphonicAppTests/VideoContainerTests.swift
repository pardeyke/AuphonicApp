import Testing
import Foundation
import AVFoundation
@testable import AuphonicApp

// MARK: - Video fixture

/// Writes a small QuickTime/MPEG-4 movie the way a camera would: an H.264
/// picture track, one audio track (PCM or AAC), a timecode track and a
/// metadata item. The audio holds one constant sample value so tests can tell
/// the original audio from a processed replacement.
///
/// `nonisolated`: the feed closures run on dispatch queues, which the test
/// target's default main-actor isolation would otherwise trap on.
nonisolated enum VideoFixture {
    enum Audio {
        case pcm(bitDepth: Int, value: Float)
        case aac(value: Float)
    }

    static let frameRate = 25
    static let width = 64
    static let height = 48
    /// 14:08:31:00 at 25 fps
    static let timecodeFrames: UInt32 = ((14 * 60 + 8) * 60 + 31) * 25
    static let metadataTitle = "Take 1"

    static func write(
        to url: URL,
        fileType: AVFileType = .mov,
        audio: Audio? = .pcm(bitDepth: 24, value: 0.25),
        timecode: Bool = true,
        seconds: Double = 1
    ) async throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: fileType)

        let title = AVMutableMetadataItem()
        title.identifier = .quickTimeMetadataTitle
        title.value = metadataTitle as NSString
        title.extendedLanguageTag = "und"
        writer.metadata = [title]

        var feeds: [(input: AVAssetWriterInput, appendNext: () -> Bool)] = []

        // Picture: a gradient that moves every frame
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ])
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        writer.add(videoInput)
        let frameCount = Int(seconds * Double(frameRate))
        let frames = FrameSource(count: frameCount)
        feeds.append((videoInput, {
            guard let index = frames.next(), let pool = adaptor.pixelBufferPool else { return false }
            var pixelBuffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixelBuffer)
            guard let buffer = pixelBuffer else { return false }
            fill(buffer, frame: index)
            return adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: CMTimeScale(frameRate)))
        }))

        // Audio: taken from a WAV with a constant value, passed through or encoded
        var audioReader: AVAssetReader?
        var audioWav: URL?
        if let audio {
            let wav = FileManager.default.temporaryDirectory
                .appendingPathComponent("video_fixture_audio_\(UUID().uuidString).wav")
            let (bitDepth, value): (Int, Float) = switch audio {
            case .pcm(let bitDepth, let value): (bitDepth, value)
            case .aac(let value): (24, value)
            }
            // makeWav lives on the main actor (test target default isolation)
            try await MainActor.run {
                try makeWav(url: wav, channels: 2, frames: Int(seconds * 48000), bitDepth: bitDepth) { _ in value }
            }
            audioWav = wav

            let wavAsset = AVURLAsset(url: wav)
            let wavTrack = try #require(try await wavAsset.loadTracks(withMediaType: .audio).first)
            let reader = try AVAssetReader(asset: wavAsset)
            let output = AVAssetReaderTrackOutput(track: wavTrack, outputSettings: nil)
            reader.add(output)
            audioReader = reader

            let audioInput: AVAssetWriterInput
            switch audio {
            case .pcm:
                let hint = try await wavTrack.load(.formatDescriptions).first
                audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
            case .aac:
                audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 128_000
                ])
            }
            audioInput.expectsMediaDataInRealTime = false
            writer.add(audioInput)
            feeds.append((audioInput, {
                guard let sample = output.copyNextSampleBuffer() else { return false }
                return audioInput.append(sample)
            }))
        }

        // Timecode: one sample covering the whole clip, attached to the picture
        if timecode {
            var description: CMTimeCodeFormatDescription?
            CMTimeCodeFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                timeCodeFormatType: kCMTimeCodeFormatType_TimeCode32,
                frameDuration: CMTime(value: 1, timescale: CMTimeScale(frameRate)),
                frameQuanta: UInt32(frameRate),
                flags: kCMTimeCodeFlag_24HourMax,
                extensions: nil,
                formatDescriptionOut: &description
            )
            let formatDescription = try #require(description)
            let timecodeInput = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: formatDescription)
            timecodeInput.expectsMediaDataInRealTime = false
            writer.add(timecodeInput)
            videoInput.addTrackAssociation(withTrackOf: timecodeInput, type: AVAssetTrack.AssociationType.timecode.rawValue)
            let sample = try timecodeSample(formatDescription: formatDescription, duration: CMTime(seconds: seconds, preferredTimescale: 600))
            let pending = FrameSource(count: 1)
            feeds.append((timecodeInput, {
                guard pending.next() != nil else { return false }
                return timecodeInput.append(sample)
            }))
        }

        guard writer.startWriting() else { throw writer.error ?? NSError(domain: "fixture", code: 1) }
        if let audioReader, !audioReader.startReading() {
            throw audioReader.error ?? NSError(domain: "fixture", code: 2)
        }
        writer.startSession(atSourceTime: .zero)
        await feed(feeds)
        await writer.finishWriting()
        if let audioWav { try? FileManager.default.removeItem(at: audioWav) }
        if writer.status != .completed { throw writer.error ?? NSError(domain: "fixture", code: 3) }
    }

    /// Hands out frame indices to the (serial) feed closure
    private final class FrameSource: @unchecked Sendable {
        private var index = 0
        private let count: Int
        init(count: Int) { self.count = count }
        func next() -> Int? {
            guard index < count else { return nil }
            defer { index += 1 }
            return index
        }
    }

    private static func fill(_ buffer: CVPixelBuffer, frame: Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                row[x * 4] = UInt8((x * 4 + frame * 9) & 0xFF)          // B
                row[x * 4 + 1] = UInt8((y * 5 + frame * 3) & 0xFF)      // G
                row[x * 4 + 2] = UInt8((x + y + frame * 7) & 0xFF)      // R
                row[x * 4 + 3] = 255
            }
        }
    }

    private static func timecodeSample(formatDescription: CMTimeCodeFormatDescription, duration: CMTime) throws -> CMSampleBuffer {
        var frameNumber = timecodeFrames.bigEndian
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: 4, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: 4, flags: 0, blockBufferOut: &blockBuffer
        )
        guard status == noErr, let block = blockBuffer else { throw NSError(domain: "fixture", code: Int(status)) }
        status = withUnsafeBytes(of: &frameNumber) { bytes in
            CMBlockBufferReplaceDataBytes(with: bytes.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: 4)
        }
        guard status == noErr else { throw NSError(domain: "fixture", code: Int(status)) }

        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var size = 4
        var sample: CMSampleBuffer?
        status = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: block, dataReady: true, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: formatDescription, sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample
        )
        guard status == noErr, let sample else { throw NSError(domain: "fixture", code: Int(status)) }
        return sample
    }

    /// Pumps every input until its source is exhausted; concurrent so the
    /// writer can interleave the tracks
    private static func feed(_ feeds: [(input: AVAssetWriterInput, appendNext: () -> Bool)]) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()
            for (index, feed) in feeds.enumerated() {
                group.enter()
                feed.input.requestMediaDataWhenReady(on: DispatchQueue(label: "fixture.feed.\(index)")) {
                    while feed.input.isReadyForMoreMediaData {
                        if !feed.appendNext() {
                            feed.input.markAsFinished()
                            group.leave()
                            return
                        }
                    }
                }
            }
            group.notify(queue: .global()) { continuation.resume() }
        }
    }
}

// MARK: - Read-back helpers

nonisolated enum VideoProbe {
    static func tracks(_ url: URL, type: AVMediaType) async throws -> [AVAssetTrack] {
        try await AVURLAsset(url: url).loadTracks(withMediaType: type)
    }

    /// The compressed bytes of every sample of the first track of `type`, in order
    static func sampleData(_ url: URL, type: AVMediaType) async throws -> [Data] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: type).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        #expect(reader.startReading())
        var result: [Data] = []
        while let sample = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer)
            if let pointer { result.append(Data(bytes: pointer, count: length)) }
        }
        return result
    }

    /// Channel 0 of the first audio track decoded the way a player does
    /// (edit lists applied), as 32-bit float
    static func decodedAudio(_ url: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false
        ])
        reader.add(output)
        #expect(reader.startReading())
        var samples: [Float] = []
        var channels = 1
        while let sample = output.copyNextSampleBuffer() {
            if let description = CMSampleBufferGetFormatDescription(sample),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description) {
                channels = Int(asbd.pointee.mChannelsPerFrame)
            }
            guard let block = CMSampleBufferGetDataBuffer(sample) else { continue }
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer)
            guard let pointer else { continue }
            pointer.withMemoryRebound(to: Float.self, capacity: length / 4) { floats in
                samples.append(contentsOf: UnsafeBufferPointer(start: floats, count: length / 4))
            }
        }
        return stride(from: 0, to: samples.count, by: channels).map { samples[$0] }
    }

    static func audioFormat(_ url: URL) async throws -> AudioStreamBasicDescription {
        let track = try #require(try await tracks(url, type: .audio).first)
        let description = try #require(try await track.load(.formatDescriptions).first)
        return try #require(CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee)
    }
}

// MARK: - Tests

struct VideoContainerTests {

    private func tempURL(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("video_test_\(UUID().uuidString).\(ext)")
    }

    @Test func recognisesVideoContainersByExtension() {
        #expect(VideoContainer.isVideoFile(URL(fileURLWithPath: "/tmp/clip.MOV")))
        #expect(VideoContainer.isVideoFile(URL(fileURLWithPath: "/tmp/clip.mp4")))
        #expect(VideoContainer.isVideoFile(URL(fileURLWithPath: "/tmp/clip.m4v")))
        #expect(VideoContainer.isVideoFile(URL(fileURLWithPath: "/tmp/take.wav")) == false)
        #expect(VideoContainer.isVideoFile(URL(fileURLWithPath: "/tmp/song.m4a")) == false)
        #expect(VideoContainer.fileType(for: URL(fileURLWithPath: "/tmp/clip.mov")) == .mov)
        #expect(VideoContainer.fileType(for: URL(fileURLWithPath: "/tmp/clip.mp4")) == .mp4)
        #expect(VideoContainer.fileType(for: URL(fileURLWithPath: "/tmp/clip.mkv")) == nil)
    }

    /// The fixture itself must look like a camera file, or the other tests prove nothing
    @Test func fixtureHasPictureAudioTimecodeAndMetadata() async throws {
        let video = tempURL("mov")
        defer { try? FileManager.default.removeItem(at: video) }
        try await VideoFixture.write(to: video)

        #expect(try await VideoProbe.tracks(video, type: .video).count == 1)
        #expect(try await VideoProbe.tracks(video, type: .audio).count == 1)
        #expect(try await VideoProbe.tracks(video, type: .timecode).count == 1)
        #expect(try await VideoProbe.sampleData(video, type: .video).count == VideoFixture.frameRate)
        let metadata = try await AVURLAsset(url: video).load(.metadata)
        #expect(metadata.contains { $0.identifier == .quickTimeMetadataTitle })

        // The batch sees it as a 2-channel file via Core Audio, flagged as video
        let file = try #require(BatchFile(url: video))
        #expect(file.isVideo)
        #expect(file.channelCount == 2)
        #expect(abs(file.duration - 1) < 0.05)
    }

    @Test func pcmAudioIsExtractedBitExactWithItsBitDepth() async throws {
        let video = tempURL("mov")
        defer { try? FileManager.default.removeItem(at: video) }
        try await VideoFixture.write(to: video, audio: .pcm(bitDepth: 16, value: 0.25))

        let wav = try await VideoContainer.extractAudio(from: video)
        defer { try? FileManager.default.removeItem(at: wav) }

        let format = try #require(WavChunkCopier.readFormatInfo(from: wav))
        #expect(format.bitsPerSample == 16)
        #expect(format.channels == 2)
        let samples = try readChannel(wav, channel: 0)
        #expect(samples.count == 48000)
        #expect(samples.allSatisfy { abs($0 - 0.25) < 1.0 / 32768 })
    }

    @Test func compressedAudioIsDecodedTo24Bit() async throws {
        let video = tempURL("mov")
        defer { try? FileManager.default.removeItem(at: video) }
        try await VideoFixture.write(to: video, audio: .aac(value: 0.1))

        let wav = try await VideoContainer.extractAudio(from: video)
        defer { try? FileManager.default.removeItem(at: wav) }

        let format = try #require(WavChunkCopier.readFormatInfo(from: wav))
        #expect(format.bitsPerSample == 24)
        let samples = try readChannel(wav, channel: 0)
        // Decoded on the movie timeline: whole second, encoder delay removed
        #expect(abs(Double(samples.count) - 48000) < 2048)
    }

    @Test func testDriveTrimsTheExtract() async throws {
        let video = tempURL("mov")
        defer { try? FileManager.default.removeItem(at: video) }
        try await VideoFixture.write(to: video, seconds: 2)

        let wav = try await VideoContainer.extractAudio(from: video, maxDuration: 0.5)
        defer { try? FileManager.default.removeItem(at: wav) }
        let samples = try readChannel(wav, channel: 0)
        #expect(abs(Double(samples.count) - 24000) < 1024)
    }

    @Test func extractionRejectsVideoWithoutAudio() async throws {
        let video = tempURL("mov")
        defer { try? FileManager.default.removeItem(at: video) }
        try await VideoFixture.write(to: video, audio: nil)

        #expect(BatchFile(url: video) == nil)
        await #expect(throws: VideoContainerError.self) {
            _ = try await VideoContainer.extractAudio(from: video)
        }
    }

    /// The core promise: picture and timecode pass through byte for byte, the
    /// metadata survives and only the audio changes
    @Test func replacementKeepsPictureTimecodeAndMetadataAndSwapsAudio() async throws {
        let video = tempURL("mov")
        let processed = tempURL("wav")
        let output = tempURL("mov")
        defer {
            for url in [video, processed, output] { try? FileManager.default.removeItem(at: url) }
        }
        try await VideoFixture.write(to: video, audio: .aac(value: 0.1))
        try makeWav(url: processed, channels: 2, frames: 48000, bitDepth: 24) { _ in 0.5 }

        let reported = ProgressLog()
        try await VideoContainer.replaceAudio(in: video, with: processed, output: output) { progress in
            reported.record(progress)
        }

        // Picture: identical compressed samples
        let originalFrames = try await VideoProbe.sampleData(video, type: .video)
        let outputFrames = try await VideoProbe.sampleData(output, type: .video)
        #expect(outputFrames == originalFrames)
        #expect(outputFrames.count == VideoFixture.frameRate)

        // Timecode: same track, same frame number, still attached to the picture
        let originalTimecode = try await VideoProbe.sampleData(video, type: .timecode)
        let outputTimecode = try await VideoProbe.sampleData(output, type: .timecode)
        #expect(outputTimecode == originalTimecode)
        #expect(outputTimecode.first?.count == 4)
        // Association picture ↔ timecode as the fixture carries it (ffprobe
        // shows the output's video stream tagged with the clip timecode)
        let originalVideoTrack = try #require(try await VideoProbe.tracks(video, type: .video).first)
        let outputVideoTrack = try #require(try await VideoProbe.tracks(output, type: .video).first)
        #expect(try await outputVideoTrack.loadAssociatedTracks(ofType: .timecode).count
                == originalVideoTrack.loadAssociatedTracks(ofType: .timecode).count)

        // Metadata
        let metadata = try await AVURLAsset(url: output).load(.metadata)
        let title = metadata.first { $0.identifier == .quickTimeMetadataTitle }
        #expect(try await title?.load(.stringValue) == VideoFixture.metadataTitle)

        // Audio: the processed PCM, one track, starting at movie time zero
        #expect(try await VideoProbe.tracks(output, type: .audio).count == 1)
        let format = try await VideoProbe.audioFormat(output)
        #expect(format.mFormatID == kAudioFormatLinearPCM)
        #expect(format.mBitsPerChannel == 24)
        let samples = try await VideoProbe.decodedAudio(output)
        #expect(samples.count == 48000)
        #expect(samples.allSatisfy { abs($0 - 0.5) < 1.0 / 8_388_608 })
        let audioTrack = try #require(try await VideoProbe.tracks(output, type: .audio).first)
        #expect(try await audioTrack.load(.timeRange).start == .zero)

        #expect(reported.last.map { $0 > 0.9 } == true)
    }

    /// Collects progress callbacks, which arrive off the test's task
    nonisolated private final class ProgressLog: @unchecked Sendable {
        private var values: [Double] = []
        private let lock = NSLock()
        func record(_ value: Double) { lock.lock(); values.append(value); lock.unlock() }
        var last: Double? { lock.lock(); defer { lock.unlock() }; return values.last }
    }

    /// A 16-bit result keeps its 16 bits; nothing is silently upsampled
    @Test func replacementKeepsTheProcessedBitDepth() async throws {
        let video = tempURL("mov")
        let processed = tempURL("wav")
        let output = tempURL("mov")
        defer {
            for url in [video, processed, output] { try? FileManager.default.removeItem(at: url) }
        }
        try await VideoFixture.write(to: video, timecode: false)
        try makeWav(url: processed, channels: 2, frames: 48000, bitDepth: 16) { _ in -0.5 }

        try await VideoContainer.replaceAudio(in: video, with: processed, output: output)
        let format = try await VideoProbe.audioFormat(output)
        #expect(format.mBitsPerChannel == 16)
        let samples = try await VideoProbe.decodedAudio(output)
        #expect(samples.allSatisfy { abs($0 + 0.5) < 1.0 / 32768 })
    }

    @Test func mpeg4KeepsPictureAndTakesPCM() async throws {
        let video = tempURL("mp4")
        let processed = tempURL("wav")
        let output = tempURL("mp4")
        defer {
            for url in [video, processed, output] { try? FileManager.default.removeItem(at: url) }
        }
        try await VideoFixture.write(to: video, fileType: .mp4, audio: .aac(value: 0.1), timecode: false)
        try makeWav(url: processed, channels: 2, frames: 48000, bitDepth: 24) { _ in 0.5 }

        try await VideoContainer.replaceAudio(in: video, with: processed, output: output)
        #expect(try await VideoProbe.sampleData(output, type: .video) == VideoProbe.sampleData(video, type: .video))
        let format = try await VideoProbe.audioFormat(output)
        #expect(format.mFormatID == kAudioFormatLinearPCM)
    }

    @Test func replacementRejectsUnreadableProcessedAudio() async throws {
        let video = tempURL("mov")
        let bogus = tempURL("wav")
        let output = tempURL("mov")
        defer {
            for url in [video, bogus, output] { try? FileManager.default.removeItem(at: url) }
        }
        try await VideoFixture.write(to: video, timecode: false)
        try Data("not audio".utf8).write(to: bogus)

        await #expect(throws: VideoContainerError.self) {
            try await VideoContainer.replaceAudio(in: video, with: bogus, output: output)
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test func replacementRejectsUnknownContainers() async throws {
        let processed = tempURL("wav")
        defer { try? FileManager.default.removeItem(at: processed) }
        try makeWav(url: processed, channels: 2) { _ in 0.5 }
        await #expect(throws: VideoContainerError.self) {
            try await VideoContainer.replaceAudio(in: tempURL("mkv"), with: processed, output: tempURL("mkv"))
        }
    }
}

// MARK: - Standard mode with videos

struct StandardModeVideoTests {

    private func tempURL(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("video_std_\(UUID().uuidString).\(ext)")
    }

    @Test func videosAreAcceptedInStandardModeOnly() {
        let clip = URL(fileURLWithPath: "/tmp/A001_C001.mov")
        #expect(AudioFileTypes.isAudioFile(clip, mode: .standard))
        #expect(AudioFileTypes.isAudioFile(clip, mode: .mixPreparation) == false)
        #expect(AudioFileTypes.openPanelTypes(for: .standard).contains(.quickTimeMovie))
        #expect(AudioFileTypes.openPanelTypes(for: .mixPreparation).contains(.quickTimeMovie) == false)
    }

    /// Whatever the picker says, a video asks Auphonic for PCM and never cuts
    @Test func videosRequestPCMAndDisableCutting() async throws {
        let video = tempURL("mov")
        defer { try? FileManager.default.removeItem(at: video) }
        try await VideoFixture.write(to: video, audio: .aac(value: 0.1), timecode: false)
        let file = try #require(BatchFile(url: video))

        let config = StandardModeConfig()
        config.options.outputFormat = .mp3
        config.cutting.enabled = true
        config.cutting.cutSilence = true

        #expect(config.outputFormat(for: file) == .wav24)
        #expect(config.outputFileExtension(for: file) == "wav")
        let settings = config.productionSettings(for: file)
        let outputFiles = settings["output_files"] as? [[String: Any]]
        #expect(outputFiles?.count == 1)
        #expect(outputFiles?.first?["format"] as? String == "wav-24bit")
        let algorithms = settings["algorithms"] as? [String: Any]
        #expect(algorithms?["silence_cutter"] as? Bool == false)
        #expect(algorithms?["filler_cutter"] as? Bool == false)

        // Even with an unmodified preset in charge: its output format may not fit a video
        config.options.outputFormat = .keep
        config.selectedPresetUuid = "preset-1"
        #expect(config.outputFormat(for: file) == .wav24)
        let presetSettings = config.productionSettings(for: file)
        #expect((presetSettings["output_files"] as? [[String: Any]])?.first?["format"] as? String == "wav-24bit")
    }

    /// End to end against the mock API: only the audio is uploaded, the
    /// result lands in a remuxed copy of the video under the original name
    @MainActor
    @Test func workflowUploadsAudioAndWritesRemuxedVideo() async throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("video_wf_\(UUID().uuidString)", isDirectory: true)
        let source = base.appendingPathComponent("src", isDirectory: true)
        let destination = base.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let video = source.appendingPathComponent("A001_C001.mov")
        try await VideoFixture.write(to: video, audio: .aac(value: 0.1))
        let file = try #require(BatchFile(url: video))

        let processed = tempURL("wav")
        defer { try? FileManager.default.removeItem(at: processed) }
        try makeWav(url: processed, channels: 2, frames: 48000, bitDepth: 24) { _ in 0.5 }

        let api = MockAuphonicAPI()
        api.downloadContent[MockAuphonicAPI.singletrackOutputURL("prod-1")] = try Data(contentsOf: processed)
        defer { for url in api.downloadsReturned { try? FileManager.default.removeItem(at: url) } }
        let workflow = BatchWorkflow(apiClient: api)
        workflow.pollInterval = .milliseconds(5)
        let config = StandardModeConfig()
        config.options.levelerEnabled = true
        config.writeSettingsJson = true

        workflow.start(files: [file], config: config, destination: destination)
        for _ in 0..<2000 where workflow.isRunning {
            try? await Task.sleep(for: .milliseconds(10))
        }

        let expected = destination.appendingPathComponent("A001_C001.mov")
        #expect(file.status == .done(expected))
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted() == ["A001_C001.json", "A001_C001.mov"])

        let production = try #require(api.production("prod-1"))
        #expect(production.title == "A001_C001")
        #expect(production.uploads.count == 1)
        #expect(production.uploads[0].file.pathExtension == "wav")          // the audio track, not the video
        #expect(production.uploads[0].channels == 2)
        #expect(!FileManager.default.fileExists(atPath: production.uploads[0].file.path))   // temp extract removed
        #expect((production.settings["output_files"] as? [[String: Any]])?.first?["format"] as? String == "wav-24bit")

        // Picture untouched, audio replaced
        #expect(try await VideoProbe.sampleData(expected, type: .video) == VideoProbe.sampleData(video, type: .video))
        #expect(try await VideoProbe.tracks(expected, type: .timecode).count == 1)
        let samples = try await VideoProbe.decodedAudio(expected)
        #expect(samples.count == 48000)
        #expect(samples.allSatisfy { abs($0 - 0.5) < 1.0 / 8_388_608 })
    }
}
