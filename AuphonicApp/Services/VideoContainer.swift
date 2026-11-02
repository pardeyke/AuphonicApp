import Foundation
import AVFoundation
import UniformTypeIdentifiers
import os

enum VideoContainerError: LocalizedError {
    case unsupportedContainer(String)
    case noAudioTrack(URL)
    case processedAudioUnreadable(URL)
    case readFailed(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedContainer(let ext):
            return "Unsupported video container .\(ext) — only QuickTime (.mov) and MPEG-4 (.mp4, .m4v) are supported"
        case .noAudioTrack(let url):
            return "\(url.lastPathComponent) has no audio track"
        case .processedAudioUnreadable(let url):
            return "Cannot read processed audio \(url.lastPathComponent)"
        case .readFailed(let msg):
            return "Cannot read video: \(msg)"
        case .writeFailed(let msg):
            return "Cannot write video: \(msg)"
        }
    }
}

/// Video support for Standard mode: pulls the audio track out of a QuickTime
/// or MPEG-4 file for upload and writes the processed audio back into a
/// remuxed copy of the video.
///
/// The video, timecode and any further tracks are copied sample for sample
/// (`AVAssetReader`/`AVAssetWriter` passthrough: no decoding, no
/// re-encoding) and the container metadata is carried over. Only the first
/// audio track is replaced; its replacement is written as PCM.
///
/// Why PCM and not the source codec: camera files carry edit lists and AAC
/// encoder delay, and the sample position of a passed-through AAC packet is
/// interpreted differently by every reader and writer in the chain — a
/// round trip through AAC moved the audio by one or two AAC frames (20–40 ms)
/// in tests. PCM written at movie time zero is sample-exact in every player.
/// The extraction decodes through `AVAssetReader`, which applies the edit
/// list the way a player does (`AVAudioFile` does not), so the processed
/// audio lands exactly where the original audio was heard.
nonisolated enum VideoContainer {
    /// Containers the remux can write
    static let extensions: Set<String> = ["mov", "qt", "mp4", "m4v"]

    /// Content types offered in the open panel
    static let openPanelTypes: [UTType] = [.quickTimeMovie, .mpeg4Movie]

    static func isVideoFile(_ url: URL) -> Bool {
        if extensions.contains(url.pathExtension.lowercased()) { return true }
        if let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType {
            return openPanelTypes.contains { type.conforms(to: $0) }
        }
        return false
    }

    /// The writer's file type for a video URL, derived from its extension
    static func fileType(for url: URL) -> AVFileType? {
        switch url.pathExtension.lowercased() {
        case "mov", "qt": return .mov
        case "mp4": return .mp4
        case "m4v": return .m4v
        default: return nil
        }
    }

    // MARK: - Extraction

    /// Decodes the first audio track into a temp WAV, on the movie timeline
    /// (edit lists applied, starting at movie time zero). PCM sources keep
    /// their bit depth; compressed sources are decoded to 24-bit. `maxDuration`
    /// trims the excerpt (settings test drive).
    static func extractAudio(from url: URL, maxDuration: Double? = nil) async throws -> URL {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw VideoContainerError.noAudioTrack(url)
        }
        let formatDescriptions = try await track.load(.formatDescriptions)
        guard let formatDescription = formatDescriptions.first,
              let source = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)?.pointee else {
            throw VideoContainerError.readFailed("audio track has no format description")
        }

        let isPCM = source.mFormatID == kAudioFormatLinearPCM
        let isFloat = isPCM && source.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let bitDepth = isPCM && source.mBitsPerChannel > 0 ? Int(source.mBitsPerChannel) : 24
        let sampleRate = source.mSampleRate > 0 ? source.mSampleRate : 48000
        let channels = max(Int(source.mChannelsPerFrame), 1)

        let pcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: bitDepth,
            AVLinearPCMIsFloatKey: isFloat,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: pcmSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw VideoContainerError.readFailed("cannot decode the audio track")
        }
        reader.add(output)
        if let maxDuration {
            reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: maxDuration, preferredTimescale: 48000))
        }

        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("auphonic_video_audio_\(UUID().uuidString).wav")
        let writer = try AVAssetWriter(outputURL: tempFile, fileType: .wav)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: pcmSettings)
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else {
            throw VideoContainerError.writeFailed("cannot write PCM")
        }
        writer.add(input)

        do {
            try await transfer([TransferPair(output: output, input: input)], readers: [reader], writer: writer, progress: nil)
        } catch {
            try? FileManager.default.removeItem(at: tempFile)
            throw error
        }
        return tempFile
    }

    // MARK: - Replacement

    /// Writes `output`: a remux of `original` in which the first audio track
    /// is replaced by the audio in `audio` (any file Core Media can read; it
    /// is converted to PCM) and every other track is passed through
    /// untouched. The processed audio starts at movie time zero.
    static func replaceAudio(
        in original: URL,
        with audio: URL,
        output: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        guard let fileType = fileType(for: original) else {
            throw VideoContainerError.unsupportedContainer(original.pathExtension)
        }

        let asset = AVURLAsset(url: original)
        let tracks = try await asset.load(.tracks)
        guard tracks.contains(where: { $0.mediaType == .audio }) else {
            throw VideoContainerError.noAudioTrack(original)
        }

        // A file Core Media cannot parse at all throws from loadTracks;
        // one without audio simply has no track — both are the same failure here
        let audioAsset = AVURLAsset(url: audio)
        let newAudioTracks = (try? await audioAsset.loadTracks(withMediaType: .audio)) ?? []
        guard let newAudioTrack = newAudioTracks.first,
              let newAudioFormat = try await newAudioTrack.load(.formatDescriptions).first,
              let newAudioDescription = CMAudioFormatDescriptionGetStreamBasicDescription(newAudioFormat)?.pointee else {
            throw VideoContainerError.processedAudioUnreadable(audio)
        }

        try? FileManager.default.removeItem(at: output)
        let writer = try AVAssetWriter(outputURL: output, fileType: fileType)
        writer.metadata = try await asset.load(.metadata)

        let reader = try AVAssetReader(asset: asset)
        let audioReader = try AVAssetReader(asset: audioAsset)
        var pairs: [TransferPair] = []
        var videoInput: AVAssetWriterInput?
        var timecodeInputs: [AVAssetWriterInput] = []
        var replacedAudio = false

        // Every track except the first audio track is passed through as-is
        for track in tracks {
            if track.mediaType == .audio, !replacedAudio {
                replacedAudio = true
                continue
            }

            let formatDescriptions = try await track.load(.formatDescriptions)
            let trackOutput = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            trackOutput.alwaysCopiesSampleData = false
            guard reader.canAdd(trackOutput) else { continue }

            let input = AVAssetWriterInput(
                mediaType: track.mediaType,
                outputSettings: nil,
                sourceFormatHint: formatDescriptions.first
            )
            input.expectsMediaDataInRealTime = false
            input.mediaTimeScale = try await track.load(.naturalTimeScale)
            if track.mediaType == .video {
                input.transform = try await track.load(.preferredTransform)
            }
            if let language = try await track.load(.languageCode) {
                input.languageCode = language
            }
            // MPEG-4 cannot hold a timecode track, for example; such tracks are dropped
            guard writer.canAdd(input) else { continue }

            reader.add(trackOutput)
            writer.add(input)
            pairs.append(TransferPair(output: trackOutput, input: input))

            if track.mediaType == .video, videoInput == nil { videoInput = input }
            if track.mediaType == .timecode { timecodeInputs.append(input) }
        }

        // The processed audio, as PCM in its own sample format
        let bitDepth = newAudioDescription.mFormatID == kAudioFormatLinearPCM && newAudioDescription.mBitsPerChannel > 0
            ? Int(newAudioDescription.mBitsPerChannel) : 24
        let isFloat = newAudioDescription.mFormatID == kAudioFormatLinearPCM
            && newAudioDescription.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let pcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: newAudioDescription.mSampleRate,
            AVNumberOfChannelsKey: Int(max(newAudioDescription.mChannelsPerFrame, 1)),
            AVLinearPCMBitDepthKey: bitDepth,
            AVLinearPCMIsFloatKey: isFloat,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let newAudioOutput = AVAssetReaderTrackOutput(track: newAudioTrack, outputSettings: pcmSettings)
        newAudioOutput.alwaysCopiesSampleData = false
        guard audioReader.canAdd(newAudioOutput) else {
            throw VideoContainerError.processedAudioUnreadable(audio)
        }
        audioReader.add(newAudioOutput)

        let newAudioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: pcmSettings)
        newAudioInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(newAudioInput) else {
            throw VideoContainerError.writeFailed("the container cannot hold PCM audio")
        }
        writer.add(newAudioInput)
        pairs.append(TransferPair(output: newAudioOutput, input: newAudioInput))

        // Keep the timecode track attached to the picture
        if let videoInput {
            let association = AVAssetTrack.AssociationType.timecode.rawValue
            for timecodeInput in timecodeInputs
            where videoInput.canAddTrackAssociation(withTrackOf: timecodeInput, type: association) {
                videoInput.addTrackAssociation(withTrackOf: timecodeInput, type: association)
            }
        }

        let duration = try await asset.load(.duration).seconds
        let onProgress: (@Sendable (CMTime) -> Void)? = progress.map { report in
            { @Sendable time in
                guard duration > 0 else { return }
                report(min(max(time.seconds / duration, 0), 1))
            }
        }
        try await transfer(pairs, readers: [reader, audioReader], writer: writer, progress: onProgress)
    }

    // MARK: - Transfer

    /// One reader output feeding one writer input. The pump touches both
    /// only from its own serial queue, hence the unchecked Sendable.
    private struct TransferPair: @unchecked Sendable {
        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput
    }

    /// Pumps every reader output into its writer input. All inputs run at
    /// once so the writer interleaves the tracks the way the original was.
    /// `progress` receives the presentation time of the first pair's samples.
    private static func transfer(
        _ pairs: [TransferPair],
        readers: [AVAssetReader],
        writer: AVAssetWriter,
        progress: (@Sendable (CMTime) -> Void)?
    ) async throws {
        for reader in readers {
            guard reader.startReading() else {
                throw VideoContainerError.readFailed(reader.error?.localizedDescription ?? "unknown error")
            }
        }
        guard writer.startWriting() else {
            throw VideoContainerError.writeFailed(writer.error?.localizedDescription ?? "unknown error")
        }
        writer.startSession(atSourceTime: .zero)

        // The pump runs on dispatch queues, which cannot see the calling
        // task's cancellation; a flag carries it over
        let cancelled = OSAllocatedUnfairLock(initialState: false)

        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let group = DispatchGroup()
                for (index, pair) in pairs.enumerated() {
                    group.enter()
                    let queue = DispatchQueue(label: "com.kpgbr.AuphonicApp.remux.\(index)")
                    let reportsProgress = index == 0
                    pair.input.requestMediaDataWhenReady(on: queue) {
                        while pair.input.isReadyForMoreMediaData {
                            if cancelled.withLock({ $0 }) {
                                pair.input.markAsFinished()
                                group.leave()
                                return
                            }
                            guard let sample = pair.output.copyNextSampleBuffer() else {
                                pair.input.markAsFinished()
                                group.leave()
                                return
                            }
                            guard pair.input.append(sample) else {
                                // The writer records the failure; finishWriting surfaces it
                                pair.input.markAsFinished()
                                group.leave()
                                return
                            }
                            if reportsProgress, let progress {
                                progress(CMSampleBufferGetPresentationTimeStamp(sample))
                            }
                        }
                    }
                }
                group.notify(queue: .global()) { continuation.resume() }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }

        let failedReader = readers.first { $0.status == .failed }
        for reader in readers where reader.status == .reading {
            reader.cancelReading()
        }

        func discardOutput() {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: writer.outputURL)
        }

        if cancelled.withLock({ $0 }) {
            discardOutput()
            throw CancellationError()
        }
        if let failedReader {
            discardOutput()
            throw VideoContainerError.readFailed(failedReader.error?.localizedDescription ?? "unknown error")
        }

        await writer.finishWriting()
        if writer.status != .completed {
            try? FileManager.default.removeItem(at: writer.outputURL)
            throw VideoContainerError.writeFailed(writer.error?.localizedDescription ?? "unknown error")
        }
    }
}
