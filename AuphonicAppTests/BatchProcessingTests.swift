import Testing
import Foundation
import AVFoundation
@testable import AuphonicApp

// MARK: - Test WAV Helpers

func tempWavURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("auphonic_test_\(UUID().uuidString).wav")
}

/// Create a WAV where every channel holds a constant sample value.
func makeWav(
    url: URL,
    channels: Int,
    frames: Int = 4800,
    bitDepth: Int = 24,
    isFloat: Bool = false,
    sampleRate: Double = 48000,
    channelValue: (Int) -> Float
) throws {
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: sampleRate,
        AVNumberOfChannelsKey: channels,
        AVLinearPCMBitDepthKey: bitDepth,
        AVLinearPCMIsFloatKey: isFloat,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false
    ]
    let file = try AVAudioFile(forWriting: url, settings: settings)
    // Formats with >2 channels need an explicit channel layout
    guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)) else {
        throw NSError(domain: "test", code: 1)
    }
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                               sampleRate: sampleRate,
                               interleaved: false,
                               channelLayout: layout)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
        throw NSError(domain: "test", code: 1)
    }
    buffer.frameLength = AVAudioFrameCount(frames)
    for ch in 0..<channels {
        let value = channelValue(ch)
        for i in 0..<frames {
            buffer.floatChannelData![ch][i] = value
        }
    }
    try file.write(from: buffer)
}

/// Read all samples of one 0-based channel as floats
func readChannel(_ url: URL, channel: Int) throws -> [Float] {
    let file = try AVAudioFile(forReading: url)
    let frames = AVAudioFrameCount(file.length)
    guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
        throw NSError(domain: "test", code: 2)
    }
    try file.read(into: buffer)
    return Array(UnsafeBufferPointer(start: buffer.floatChannelData![channel],
                                     count: Int(buffer.frameLength)))
}

/// bext chunk payload with the given TimeReference
func bextData(timeReference: UInt64) -> Data {
    var data = Data(count: 602)
    data.withUnsafeMutableBytes { raw in
        raw.storeBytes(of: UInt32(truncatingIfNeeded: timeReference).littleEndian,
                       toByteOffset: 338, as: UInt32.self)
        raw.storeBytes(of: UInt32(truncatingIfNeeded: timeReference >> 32).littleEndian,
                       toByteOffset: 342, as: UInt32.self)
    }
    return data
}

// MARK: - BWF Timecode

struct BextTimecodeTests {

    @Test func readTimeReferenceRoundtrip() throws {
        let url = tempWavURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try makeWav(url: url, channels: 2) { _ in 0 }

        let tc: UInt64 = 48000 * 3600 * 10 + 12345   // 10h + a bit, exceeds 32 bits
        #expect(WavChunkCopier.writeChunk(to: url, chunkId: "bext", data: bextData(timeReference: tc)))
        #expect(WavChunkCopier.readBextTimeReference(from: url) == tc)
    }

    @Test func missingBextReturnsNil() throws {
        let url = tempWavURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try makeWav(url: url, channels: 1) { _ in 0 }
        #expect(WavChunkCopier.readBextTimeReference(from: url) == nil)
    }

    @Test func readsTimecodeRateFromIxml() throws {
        let url = tempWavURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try makeWav(url: url, channels: 1) { _ in 0 }

        let ixml = "<BWFXML><SPEED><TIMECODE_RATE>25/1</TIMECODE_RATE></SPEED></BWFXML>"
        #expect(WavChunkCopier.writeChunk(to: url, chunkId: "iXML", data: ixml.data(using: .utf8)!))
        #expect(WavChunkCopier.readIxmlTimecodeRate(from: url) == 25.0)
    }

    @Test func readsFractionalTimecodeRate() throws {
        let url = tempWavURL()
        defer { try? FileManager.default.removeItem(at: url) }
        try makeWav(url: url, channels: 1) { _ in 0 }

        let ixml = "<BWFXML><SPEED><TIMECODE_RATE>30000/1001</TIMECODE_RATE></SPEED></BWFXML>"
        #expect(WavChunkCopier.writeChunk(to: url, chunkId: "iXML", data: ixml.data(using: .utf8)!))
        let rate = try #require(WavChunkCopier.readIxmlTimecodeRate(from: url))
        #expect(abs(rate - 29.97) < 0.01)
    }
}

// MARK: - Grouping

struct FileGrouperTests {

    private func makeBatchFile(channels: Int, timecode: UInt64?) throws -> BatchFile {
        let url = tempWavURL()
        try makeWav(url: url, channels: channels) { _ in 0 }
        if let tc = timecode {
            _ = WavChunkCopier.writeChunk(to: url, chunkId: "bext", data: bextData(timeReference: tc))
        }
        guard let file = BatchFile(url: url) else { throw NSError(domain: "test", code: 3) }
        return file
    }

    @Test func groupsAdjacentFilesWithSameChannelCount() throws {
        // Added out of order on purpose; timecode order is 2ch, 2ch, 5ch, 2ch
        let a = try makeBatchFile(channels: 2, timecode: 1_000_000)
        let b = try makeBatchFile(channels: 5, timecode: 3_000_000)
        let c = try makeBatchFile(channels: 2, timecode: 2_000_000)
        let d = try makeBatchFile(channels: 2, timecode: 4_000_000)
        defer { for f in [a, b, c, d] { try? FileManager.default.removeItem(at: f.url) } }

        let groups = FileGrouper.makeGroups(from: [d, b, a, c])

        #expect(groups.count == 3)
        #expect(groups[0].channelCount == 2)
        #expect(groups[0].files.map(\.id) == [a.id, c.id])
        #expect(groups[1].channelCount == 5)
        #expect(groups[1].files.map(\.id) == [b.id])
        #expect(groups[2].channelCount == 2)
        #expect(groups[2].files.map(\.id) == [d.id])
    }

    @Test func headingShowsRangeSingleTimecodeOrNone() throws {
        let rate = UInt64(48_000)
        let a = try makeBatchFile(channels: 2, timecode: 3_600 * rate)          // 01:00:00
        let b = try makeBatchFile(channels: 2, timecode: 3_600 * rate + 30 * rate)
        let same = try makeBatchFile(channels: 3, timecode: 7_200 * rate)
        let none = try makeBatchFile(channels: 4, timecode: nil)
        defer { for f in [a, b, same, none] { try? FileManager.default.removeItem(at: f.url) } }

        let groups = FileGrouper.makeGroups(from: [b, same, none, a])

        let headings = groups.map(\.timecodeRangeString)
        #expect(headings.contains("No timecode"))
        #expect(headings.contains("01:00:00–01:00:30"))
        #expect(headings.contains("02:00:00"))        // one take: no "x–x" range
    }

    @Test func regroupingKeepsExistingConfig() throws {
        let a = try makeBatchFile(channels: 4, timecode: 1_000_000)
        let b = try makeBatchFile(channels: 4, timecode: 2_000_000)
        defer { for f in [a, b] { try? FileManager.default.removeItem(at: f.url) } }

        let firstPass = FileGrouper.makeGroups(from: [a])
        firstPass[0].config.linkedSettings = false
        firstPass[0].config.channels[1].enabled = false

        let secondPass = FileGrouper.makeGroups(from: [a, b], previousGroups: firstPass)

        #expect(secondPass.count == 1)
        #expect(secondPass[0].files.count == 2)
        #expect(secondPass[0].config === firstPass[0].config)
        #expect(secondPass[0].config.linkedSettings == false)
        #expect(secondPass[0].config.channels[1].enabled == false)
    }
}

// MARK: - Channel Extraction

struct ChannelExtractionTests {

    @Test func extractsSelectedChannelsInJobOrder() throws {
        let source = tempWavURL()
        defer { try? FileManager.default.removeItem(at: source) }
        try makeWav(url: source, channels: 4) { ch in Float(ch + 1) * 0.1 }

        let extracted = try BatchWorkflow.extractChannels(
            from: source, channels: [2, 4], isFloat: false, bitDepth: 24)
        defer { try? FileManager.default.removeItem(at: extracted) }

        let left = try readChannel(extracted, channel: 0)
        let right = try readChannel(extracted, channel: 1)
        #expect(abs(left[0] - 0.2) < 1e-5)
        #expect(abs(right[0] - 0.4) < 1e-5)
        #expect(left.count == 4800)
    }

    @Test func maxDurationTrimsTheExcerpt() throws {
        let source = tempWavURL()
        defer { try? FileManager.default.removeItem(at: source) }
        // 4 seconds at 48 kHz
        try makeWav(url: source, channels: 3, frames: 192_000) { ch in Float(ch + 1) * 0.1 }

        let extracted = try BatchWorkflow.extractChannels(
            from: source, channels: [1, 2], isFloat: false, bitDepth: 24, maxDuration: 2.0)
        defer { try? FileManager.default.removeItem(at: extracted) }

        let file = try AVAudioFile(forReading: extracted)
        #expect(file.length == 96_000)   // exactly 2 seconds
        let samples = try readChannel(extracted, channel: 0)
        #expect(abs(samples[0] - 0.1) < 1e-5)
    }

    @Test func preservesFloatFormat() throws {
        let source = tempWavURL()
        defer { try? FileManager.default.removeItem(at: source) }
        try makeWav(url: source, channels: 3, bitDepth: 32, isFloat: true) { ch in Float(ch) * 0.25 }

        let extracted = try BatchWorkflow.extractChannels(
            from: source, channels: [3], isFloat: true, bitDepth: 32)
        defer { try? FileManager.default.removeItem(at: extracted) }

        let info = try #require(WavChunkCopier.readFormatInfo(from: extracted))
        #expect(info.isFloat)
        #expect(info.bitsPerSample == 32)
        let samples = try readChannel(extracted, channel: 0)
        #expect(samples[0] == 0.5)
    }
}

// MARK: - Channel Replacement

struct ChannelReplacerTests {

    @Test func replacesOnlySelectedChannelsAndKeepsMetadata() throws {
        let original = tempWavURL()
        let processed = tempWavURL()
        let output = tempWavURL()
        defer { for f in [original, processed, output] { try? FileManager.default.removeItem(at: f) } }

        try makeWav(url: original, channels: 4, bitDepth: 24) { ch in Float(ch + 1) * 0.1 }

        // Attach metadata that must survive untouched
        let ixml = "<BWFXML><PROJECT>TestShoot</PROJECT></BWFXML>".data(using: .utf8)!
        #expect(WavChunkCopier.writeChunk(to: original, chunkId: "iXML", data: ixml))
        #expect(WavChunkCopier.writeChunk(to: original, chunkId: "bext", data: bextData(timeReference: 123456789)))

        // Stereo "processed" file replaces channels 2 and 4
        try makeWav(url: processed, channels: 2, bitDepth: 24) { ch in ch == 0 ? 0.7 : -0.5 }

        let originalBytesBefore = try Data(contentsOf: original)

        try ChannelReplacer.replaceChannels(
            original: original,
            output: output,
            replacements: [(channelIndices: [2, 4], file: processed)]
        )

        // Original untouched
        #expect(try Data(contentsOf: original) == originalBytesBefore)

        // Untouched channels are bit-identical, replaced channels carry new audio
        let ch1 = try readChannel(output, channel: 0)
        let ch2 = try readChannel(output, channel: 1)
        let ch3 = try readChannel(output, channel: 2)
        let ch4 = try readChannel(output, channel: 3)
        let origCh1 = try readChannel(original, channel: 0)
        let origCh3 = try readChannel(original, channel: 2)

        #expect(ch1 == origCh1)
        #expect(ch3 == origCh3)
        #expect(abs(ch2[0] - 0.7) < 1e-5)
        #expect(abs(ch4[0] - (-0.5)) < 1e-5)
        #expect(abs(ch2[ch2.count - 1] - 0.7) < 1e-5)

        // Metadata preserved in the output
        #expect(WavChunkCopier.readChunk(from: output, chunkId: "iXML") == ixml)
        #expect(WavChunkCopier.readBextTimeReference(from: output) == 123456789)
    }

    /// NaN or infinite samples in a float processed file must become
    /// silence, not trap in the integer conversion
    @Test func nonFiniteSamplesBecomeSilence() throws {
        let original = tempWavURL()
        let processed = tempWavURL()
        let output = tempWavURL()
        defer { for f in [original, processed, output] { try? FileManager.default.removeItem(at: f) } }

        try makeWav(url: original, channels: 2, bitDepth: 24) { _ in 0.3 }
        try makeWav(url: processed, channels: 1, bitDepth: 32, isFloat: true) { _ in .nan }

        try ChannelReplacer.replaceChannels(
            original: original,
            output: output,
            replacements: [(channelIndices: [2], file: processed)]
        )

        let ch1 = try readChannel(output, channel: 0)
        let ch2 = try readChannel(output, channel: 1)
        #expect(abs(ch1[0] - 0.3) < 1e-5)
        #expect(ch2.allSatisfy { $0 == 0 })
    }

    /// Originals pulled from a read-only card keep 0444; the copy must still
    /// be patchable, otherwise the failure only shows after billing
    @Test func readOnlyOriginalStillProducesOutput() throws {
        let original = tempWavURL()
        let processed = tempWavURL()
        let output = tempWavURL()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: original.path)
            for f in [original, processed, output] { try? FileManager.default.removeItem(at: f) }
        }

        try makeWav(url: original, channels: 2, bitDepth: 24) { _ in 0.1 }
        try makeWav(url: processed, channels: 1, bitDepth: 24) { _ in 0.9 }
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: original.path)

        try ChannelReplacer.replaceChannels(
            original: original,
            output: output,
            replacements: [(channelIndices: [1], file: processed)]
        )

        let ch1 = try readChannel(output, channel: 0)
        #expect(abs(ch1[0] - 0.9) < 1e-5)
        let mode = try #require(FileManager.default.attributesOfItem(atPath: output.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o200 != 0)
    }

    @Test func preserves32BitFloatContainer() throws {
        let original = tempWavURL()
        let processed = tempWavURL()
        let output = tempWavURL()
        defer { for f in [original, processed, output] { try? FileManager.default.removeItem(at: f) } }

        try makeWav(url: original, channels: 3, bitDepth: 32, isFloat: true) { ch in Float(ch + 1) * 0.2 }
        try makeWav(url: processed, channels: 1, bitDepth: 24) { _ in 0.65 }

        try ChannelReplacer.replaceChannels(
            original: original,
            output: output,
            replacements: [(channelIndices: [2], file: processed)]
        )

        let info = try #require(WavChunkCopier.readFormatInfo(from: output))
        #expect(info.isFloat)
        #expect(info.bitsPerSample == 32)

        let ch1 = try readChannel(output, channel: 0)
        let ch2 = try readChannel(output, channel: 1)
        let ch3 = try readChannel(output, channel: 2)
        #expect(ch1[0] == 0.2)              // untouched, bit-exact
        #expect(abs(ch2[0] - 0.65) < 1e-5)  // replaced (24-bit source precision)
        #expect(ch3[0] == 0.6000000238418579 || abs(ch3[0] - 0.6) < 1e-6)
    }

    @Test func shorterProcessedFileFillsRestWithSilence() throws {
        let original = tempWavURL()
        let processed = tempWavURL()
        let output = tempWavURL()
        defer { for f in [original, processed, output] { try? FileManager.default.removeItem(at: f) } }

        try makeWav(url: original, channels: 2, frames: 4800, bitDepth: 24) { _ in 0.3 }
        try makeWav(url: processed, channels: 1, frames: 2400, bitDepth: 24) { _ in 0.9 }

        try ChannelReplacer.replaceChannels(
            original: original,
            output: output,
            replacements: [(channelIndices: [1], file: processed)]
        )

        let ch1 = try readChannel(output, channel: 0)
        #expect(abs(ch1[0] - 0.9) < 1e-5)
        #expect(ch1[4799] == 0)
        let ch2 = try readChannel(output, channel: 1)
        #expect(abs(ch2[4799] - 0.3) < 1e-5)
    }

    @Test func refusesToOverwriteOriginal() throws {
        let original = tempWavURL()
        defer { try? FileManager.default.removeItem(at: original) }
        try makeWav(url: original, channels: 2) { _ in 0 }

        #expect(throws: ChannelReplacerError.self) {
            try ChannelReplacer.replaceChannels(original: original, output: original, replacements: [])
        }
    }
}

// MARK: - Folder Expansion

struct CollectAudioURLsTests {

    @Test func expandsFoldersRecursivelyAndFiltersNonAudio() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("auphonic_folder_\(UUID().uuidString)")
        let sub = root.appendingPathComponent("Card1")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let wavA = root.appendingPathComponent("b.wav")
        let wavB = sub.appendingPathComponent("a.WAV")
        let other = root.appendingPathComponent("notes.txt")
        for f in [wavA, wavB, other] { try Data([1]).write(to: f) }

        let loose = FileManager.default.temporaryDirectory
            .appendingPathComponent("auphonic_loose_\(UUID().uuidString).wav")
        try Data([1]).write(to: loose)
        defer { try? FileManager.default.removeItem(at: loose) }

        // Folder + loose file + duplicate of a file already inside the folder
        let collected = AppViewModel.collectAudioURLs(from: [root, loose, wavA])

        #expect(collected.count == 3)
        #expect(Set(collected.map(\.lastPathComponent)) == ["a.WAV", "b.wav", loose.lastPathComponent])
    }

    /// Everything Core Audio can decode is collected, not just WAV — and
    /// videos, whose audio track Standard mode processes
    @Test func collectsAllAudioFormats() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("auphonic_formats_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audioNames = ["take.wav", "take.aif", "take.aiff", "take.caf",
                          "take.mp3", "take.m4a", "take.flac", "take.aac", "clip.mov", "clip.mp4"]
        let ignoredNames = ["notes.txt", "sheet.pdf", "clip.mkv", "art.png"]
        for name in audioNames + ignoredNames {
            try Data([1]).write(to: root.appendingPathComponent(name))
        }

        let collected = AppViewModel.collectAudioURLs(from: [root])
        #expect(Set(collected.map(\.lastPathComponent)) == Set(audioNames))
    }

    @Test func nonexistentURLsAreIgnored() {
        let ghost = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).wav")
        #expect(AppViewModel.collectAudioURLs(from: [ghost]).isEmpty)
    }
}

// MARK: - Output Naming

struct OutputNamingTests {

    @Test func neverResolvesToOriginalPath() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("auphonic_test_dir_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let original = dir.appendingPathComponent("scene.wav")
        try Data([1]).write(to: original)

        let resolved = BatchWorkflow.resolveOutputURL(for: original, destination: dir)
        #expect(resolved.lastPathComponent == "scene_2.wav")
    }

    @Test func usesOriginalNameInOtherFolder() throws {
        let srcDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("auphonic_src_\(UUID().uuidString)")
        let destDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("auphonic_dest_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: srcDir)
            try? FileManager.default.removeItem(at: destDir)
        }

        let original = srcDir.appendingPathComponent("scene.wav")
        try Data([1]).write(to: original)

        let resolved = BatchWorkflow.resolveOutputURL(for: original, destination: destDir)
        #expect(resolved.lastPathComponent == "scene.wav")

        // Occupied name falls back to a counter
        try Data([1]).write(to: resolved)
        let second = BatchWorkflow.resolveOutputURL(for: original, destination: destDir)
        #expect(second.lastPathComponent == "scene_2.wav")
    }
}


// MARK: - Cancellation

struct CancellationClassificationTests {

    @Test func cancellationErrorIsCancellation() {
        #expect(BatchWorkflow.isCancellation(CancellationError()))
    }

    /// A cancelled URLSession transfer throws URLError.cancelled, not
    /// CancellationError; it used to mark the file as failed.
    @Test func cancelledTransferIsCancellation() {
        #expect(BatchWorkflow.isCancellation(URLError(.cancelled)))
    }

    @Test func otherErrorsAreFailures() {
        #expect(!BatchWorkflow.isCancellation(URLError(.timedOut)))
        #expect(!BatchWorkflow.isCancellation(AuphonicAPIClient.APIError.invalidToken))
    }

    /// Any error surfacing after the task was cancelled counts as cancellation
    @Test func errorsInsideCancelledTaskAreCancellation() async {
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return BatchWorkflow.isCancellation(URLError(.timedOut))
        }
        task.cancel()
        #expect(await task.value)
    }
}


// MARK: - Duration text

struct DurationTextTests {

    @Test func minutesAndSeconds() {
        #expect(DurationText.clock(0) == "0:00")
        #expect(DurationText.clock(9.9) == "0:09")
        #expect(DurationText.clock(9.9, rounded: true) == "0:10")
        #expect(DurationText.clock(83) == "1:23")
    }

    @Test func hoursFromSixtyMinutes() {
        #expect(DurationText.clock(3600) == "1:00:00")
        #expect(DurationText.clock(3599) == "59:59")
        #expect(DurationText.clock(47 * 3600 + 7 * 60 + 9) == "47:07:09")
    }

    @Test func negativeDurationsKeepTheSign() {
        #expect(DurationText.clock(-90, rounded: true) == "-1:30")
        #expect(DurationText.clock(-3601) == "-1:00:01")
    }
}


// MARK: - Poll error handling

struct PollFailureTests {

    @Test func tokenAndMissingProductionErrorsAreNotRetried() {
        #expect(!BatchWorkflow.isRetryablePollError(AuphonicAPIClient.APIError.invalidToken))
        #expect(!BatchWorkflow.isRetryablePollError(AuphonicAPIClient.APIError.noToken))
        #expect(!BatchWorkflow.isRetryablePollError(AuphonicAPIClient.APIError.httpError(404, "not found")))
    }

    @Test func transportAndServerErrorsAreRetried() {
        #expect(BatchWorkflow.isRetryablePollError(URLError(.timedOut)))
        #expect(BatchWorkflow.isRetryablePollError(URLError(.notConnectedToInternet)))
        #expect(BatchWorkflow.isRetryablePollError(AuphonicAPIClient.APIError.httpError(502, "bad gateway")))
        #expect(BatchWorkflow.isRetryablePollError(AuphonicAPIClient.APIError.networkError("offline")))
        #expect(BatchWorkflow.isRetryablePollError(AuphonicAPIClient.APIError.decodingError("garbage")))
    }

    /// A revoked token used to be swallowed for the full one-hour timeout
    @Test func recordThrowsImmediatelyForNonRetryableErrors() {
        var failures = BatchWorkflow.PollFailures()
        #expect(throws: AuphonicAPIClient.APIError.self) {
            try failures.record(AuphonicAPIClient.APIError.invalidToken)
        }
    }

    @Test func recordThrowsAfterTooManyConsecutiveFailures() throws {
        var failures = BatchWorkflow.PollFailures()
        for _ in 1..<BatchWorkflow.maxConsecutivePollFailures {
            try failures.record(URLError(.timedOut))
        }
        #expect(failures.consecutive == BatchWorkflow.maxConsecutivePollFailures - 1)
        #expect(throws: URLError.self) {
            try failures.record(URLError(.timedOut))
        }
    }

    @Test func successfulPollResetsTheCounter() throws {
        var failures = BatchWorkflow.PollFailures()
        for _ in 1..<BatchWorkflow.maxConsecutivePollFailures {
            try failures.record(URLError(.timedOut))
        }
        failures.reset()
        try failures.record(URLError(.timedOut))
        #expect(failures.consecutive == 1)
    }
}


// MARK: - Adding files to the batch

@MainActor
struct AddFilesTests {

    private func makeViewModel() -> (AppViewModel, () -> Void) {
        let suite = "AuphonicAppTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let vm = AppViewModel(settingsManager: SettingsManager(defaults: defaults, tokenStore: InMemoryTokenStore()))
        return (vm, { defaults.removePersistentDomain(forName: suite) })
    }

    private func makeAiff() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_\(UUID().uuidString).aiff")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: true,
            AVLinearPCMIsNonInterleaved: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
        buffer.frameLength = 4800
        try file.write(from: buffer)
        return url
    }

    private func waitUntilLoaded(_ vm: AppViewModel) async {
        for _ in 0..<200 where vm.isLoadingFiles {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    @Test func mixPreparationKeepsOnlyWavAndDedupes() async throws {
        let (vm, tearDown) = makeViewModel()
        defer { tearDown() }
        vm.mode = .mixPreparation

        let wav = tempWavURL()
        try makeWav(url: wav, channels: 2) { _ in 0 }
        let aiff = try makeAiff()
        defer { try? FileManager.default.removeItem(at: wav); try? FileManager.default.removeItem(at: aiff) }

        vm.addFiles([wav, aiff, wav])
        await waitUntilLoaded(vm)

        #expect(vm.batchFiles.map(\.url) == [wav])
        #expect(vm.selectedFile?.url == wav)         // first take is selected

        // Two overlapping loads of the same file add it once
        vm.addFiles([wav])
        vm.addFiles([wav])
        #expect(vm.isLoadingFiles)
        await waitUntilLoaded(vm)
        #expect(vm.batchFiles.count == 1)
    }

    @Test func standardModeAcceptsOtherFormatsAndModeSwitchDropsThem() async throws {
        let (vm, tearDown) = makeViewModel()
        defer { tearDown() }
        vm.mode = .standard

        let wav = tempWavURL()
        try makeWav(url: wav, channels: 1) { _ in 0 }
        let aiff = try makeAiff()
        defer { try? FileManager.default.removeItem(at: wav); try? FileManager.default.removeItem(at: aiff) }

        vm.addFiles([wav, aiff])
        await waitUntilLoaded(vm)
        #expect(Set(vm.batchFiles.map(\.url)) == [wav, aiff])

        vm.mode = .mixPreparation
        #expect(vm.batchFiles.map(\.url) == [wav])
        #expect(vm.showingAlert)                    // the user is told why
    }
}


// MARK: - Waveform cache

@MainActor
struct WaveformCacheTests {

    private func makeFile(_ contents: String = "abc") throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("wf_\(UUID().uuidString).wav")
        try Data(contents.utf8).write(to: url)
        return url
    }

    @Test func hitsWhileTheFileIsUnchanged() throws {
        let cache = WaveformCache()
        let url = try makeFile()
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(cache.waveforms(for: url) == nil)
        cache.store([0: [0.5, 0.25]], for: url)
        #expect(cache.waveforms(for: url)?[0] == [0.5, 0.25])
    }

    /// The batch writes new output under a reused path; the old waveform
    /// must not come back for the new file
    @Test func missesOnceTheFileWasRewritten() throws {
        let cache = WaveformCache()
        let url = try makeFile("first version")
        defer { try? FileManager.default.removeItem(at: url) }
        cache.store([0: [1]], for: url)

        try FileManager.default.removeItem(at: url)
        try Data("second, longer version".utf8).write(to: url)
        #expect(cache.waveforms(for: url) == nil)

        // Same size, later modification date: still a miss
        cache.store([0: [2]], for: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: url.path)
        #expect(cache.waveforms(for: url) == nil)
    }

    @Test func evictsLeastRecentlyUsedBeyondTheLimit() throws {
        let cache = WaveformCache(limit: 2)
        let a = try makeFile("a"), b = try makeFile("b"), c = try makeFile("c")
        defer { for u in [a, b, c] { try? FileManager.default.removeItem(at: u) } }

        cache.store([0: [1]], for: a)
        cache.store([0: [2]], for: b)
        _ = cache.waveforms(for: a)          // a is now the most recent
        cache.store([0: [3]], for: c)        // evicts b

        #expect(cache.count == 2)
        #expect(cache.waveforms(for: a) != nil)
        #expect(cache.waveforms(for: b) == nil)
        #expect(cache.waveforms(for: c) != nil)
    }

    @Test func missingFilesAreNeverCached() {
        let cache = WaveformCache()
        let url = URL(fileURLWithPath: "/nonexistent/\(UUID().uuidString).wav")
        cache.store([0: [1]], for: url)
        #expect(cache.count == 0)
        #expect(cache.waveforms(for: url) == nil)
    }
}


// MARK: - Cost estimate

/// Replaces the old CreditsCalculationTests, which tested a private copy of a
/// formula the app no longer uses. These drive the real estimate.
@MainActor
struct CostEstimateTests {

    private func makeViewModel() -> (AppViewModel, () -> Void) {
        let suite = "AuphonicAppTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let vm = AppViewModel(settingsManager: SettingsManager(defaults: defaults, tokenStore: InMemoryTokenStore()))
        return (vm, { defaults.removePersistentDomain(forName: suite) })
    }

    private func waitUntilLoaded(_ vm: AppViewModel) async {
        for _ in 0..<200 where vm.isLoadingFiles {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    /// Standard mode: one production per file, each billed at least 3 minutes
    @Test func standardModeBillsMinimumPerFile() async throws {
        let (vm, tearDown) = makeViewModel()
        defer { tearDown() }
        vm.mode = .standard

        let a = tempWavURL(), b = tempWavURL()
        try makeWav(url: a, channels: 1) { _ in 0 }          // 0.1 s
        try makeWav(url: b, channels: 1, frames: 48_000 * 240) { _ in 0 }   // 4 min
        defer { for u in [a, b] { try? FileManager.default.removeItem(at: u) } }

        vm.addFiles([a, b])
        await waitUntilLoaded(vm)

        #expect(vm.estimatedCostSeconds == 0)                 // nothing configured yet
        #expect(vm.totalApiCallCount == 0)

        vm.standardConfig.options.levelerEnabled = true
        #expect(vm.totalApiCallCount == 2)
        #expect(vm.estimatedCostSeconds == 180 + 240)
    }

    /// Mix Preparation: singletrack bills per channel, multitrack per file
    @Test func mixPreparationBillsPerChannelOrPerFile() async throws {
        let (vm, tearDown) = makeViewModel()
        defer { tearDown() }
        vm.mode = .mixPreparation

        let take = tempWavURL()
        try makeWav(url: take, channels: 3) { _ in 0 }
        defer { try? FileManager.default.removeItem(at: take) }

        vm.addFiles([take])
        await waitUntilLoaded(vm)
        let config = try #require(vm.groups.first?.config)

        config.sharedOptions.levelerEnabled = true
        #expect(vm.totalApiCallCount == 3)
        #expect(vm.estimatedCostSeconds == 3 * 180)

        config.channels[2].enabled = false
        #expect(vm.totalApiCallCount == 2)
        #expect(vm.estimatedCostSeconds == 2 * 180)

        config.productionMode = .multitrack
        #expect(vm.totalApiCallCount == 1)
        #expect(vm.estimatedCostSeconds == 180)
    }
}
