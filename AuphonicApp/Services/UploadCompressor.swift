import Foundation
import AVFoundation
import Accelerate

/// Packs uncompressed audio as FLAC before it is uploaded: about 40 % of the
/// size of a 32-bit float WAV, so less to send and less to lose when the
/// connection drops. Core Audio's own encoder does the work.
///
/// 16- and 24-bit audio survives bit for bit. 32-bit float becomes 24-bit,
/// which is also the most Auphonic returns; the difference stays below
/// -144 dBFS. FLAC holds integers, so anything above full scale would be
/// clipped: a file with such peaks is not converted at all.
nonisolated enum UploadCompressor {

    /// A FLAC copy of `source` in the temp folder, or `nil` when the file
    /// should be uploaded as it is: already compressed, a format FLAC cannot
    /// hold exactly, peaks above full scale, or no smaller as FLAC. Only
    /// cancellation and failures to open the source are thrown.
    static func flacCopy(
        of source: URL, named name: String? = nil,
        in parent: URL = FileManager.default.temporaryDirectory
    ) throws -> URL? {
        let input = try AVAudioFile(forReading: source)
        guard let bitDepth = flacBitDepth(for: input.fileFormat) else { return nil }

        let directory = parent
            .appendingPathComponent("auphonic_flac_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let output = directory
            .appendingPathComponent(name ?? source.deletingPathExtension().lastPathComponent)
            .appendingPathExtension("flac")

        do {
            guard try encode(input, to: output, bitDepth: bitDepth),
                  fileSize(output) < fileSize(source) else {
                try? FileManager.default.removeItem(at: directory)
                return nil
            }
            return output
        } catch {
            try? FileManager.default.removeItem(at: directory)
            if error is CancellationError { throw error }
            return nil      // the original can always be uploaded instead
        }
    }

    /// Removes a file made by `flacCopy` together with its private folder
    static func remove(_ flacCopy: URL) {
        try? FileManager.default.removeItem(at: flacCopy.deletingLastPathComponent())
    }

    /// Bit depth of the FLAC that holds `format`, or `nil` when FLAC is not
    /// an option: compressed audio, more than 8 channels, or integer samples
    /// other than 16 and 24 bits (the reader hands out 32-bit float, which
    /// carries at most 24 bits exactly).
    static func flacBitDepth(for format: AVAudioFormat) -> Int? {
        let description = format.streamDescription.pointee
        guard description.mFormatID == kAudioFormatLinearPCM,
              (1...8).contains(description.mChannelsPerFrame) else { return nil }
        if description.mFormatFlags & kAudioFormatFlagIsFloat != 0 {
            return description.mBitsPerChannel == 32 ? 24 : nil
        }
        return [16, 24].contains(description.mBitsPerChannel) ? Int(description.mBitsPerChannel) : nil
    }

    /// `false` when a sample above full scale turned up
    private static func encode(_ input: AVAudioFile, to output: URL, bitDepth: Int) throws -> Bool {
        let format = input.processingFormat
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatFLAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: Int(format.channelCount),
            AVEncoderBitDepthHintKey: bitDepth
        ]
        let file = try AVAudioFile(forWriting: output, settings: settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        let chunkFrames: AVAudioFrameCount = 1 << 18
        guard let readBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames),
              let writeBuffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames),
              let source = readBuffer.floatChannelData,
              let destination = writeBuffer.floatChannelData else { return false }

        while input.framePosition < input.length {
            try Task.checkCancellation()
            try input.read(into: readBuffer, frameCount: chunkFrames)
            let frames = Int(readBuffer.frameLength)
            if frames == 0 { break }

            for channel in 0..<Int(format.channelCount) {
                let samples = UnsafeBufferPointer(start: source[channel], count: frames)
                if vDSP.maximumMagnitude(samples) > 1 { return false }
                destination[channel].update(from: source[channel], count: frames)
            }
            writeBuffer.frameLength = AVAudioFrameCount(frames)
            try file.write(from: writeBuffer)
        }
        return true
    }

    private static func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
    }
}
