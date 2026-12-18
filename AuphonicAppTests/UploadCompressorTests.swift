import Testing
import Foundation
import AVFoundation
@testable import AuphonicApp

struct UploadCompressorTests {

    /// A WAV with a different ramp per channel, scaled to `peak`
    private func makeTake(channels: Int, bitDepth: Int, isFloat: Bool, peak: Float = 0.5) throws -> URL {
        let url = tempWavURL()
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000.0, AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: bitDepth, AVLinearPCMIsFloatKey: isFloat, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 24000))
        buffer.frameLength = 24000
        for channel in 0..<channels {
            for frame in 0..<24000 {
                buffer.floatChannelData![channel][frame] = peak * sin(Float(frame) * 0.01 * Float(channel + 1))
            }
        }
        try file.write(from: buffer)
        return url
    }

    private func maxDifference(_ a: URL, _ b: URL, channels: Int) throws -> Float {
        var difference: Float = 0
        for channel in 0..<channels {
            let left = try readChannel(a, channel: channel), right = try readChannel(b, channel: channel)
            #expect(left.count == right.count)
            for (x, y) in zip(left, right) { difference = max(difference, abs(x - y)) }
        }
        return difference
    }

    @Test(arguments: [(1, 16), (2, 24), (6, 24), (8, 24)])
    func integerAudioSurvivesBitForBit(channels: Int, bitDepth: Int) throws {
        let wav = try makeTake(channels: channels, bitDepth: bitDepth, isFloat: false)
        defer { try? FileManager.default.removeItem(at: wav) }
        let flac = try #require(try UploadCompressor.flacCopy(of: wav))
        defer { UploadCompressor.remove(flac) }

        #expect(flac.pathExtension == "flac")
        let format = try AVAudioFile(forReading: flac).fileFormat
        #expect(format.streamDescription.pointee.mFormatID == kAudioFormatFLAC)
        #expect(try maxDifference(wav, flac, channels: channels) == 0)
    }

    @Test func floatAudioStaysWithin24BitQuantization() throws {
        let wav = try makeTake(channels: 2, bitDepth: 32, isFloat: true, peak: 1)   // exactly full scale is fine
        defer { try? FileManager.default.removeItem(at: wav) }
        let flac = try #require(try UploadCompressor.flacCopy(of: wav, named: "Ch_1"))
        defer { UploadCompressor.remove(flac) }

        #expect(flac.lastPathComponent == "Ch_1.flac")
        #expect(try maxDifference(wav, flac, channels: 2) <= 1 / Float(1 << 23))
        let sizes = try [wav, flac].map { try #require($0.resourceValues(forKeys: [.fileSizeKey]).fileSize) }
        #expect(sizes[1] < sizes[0] / 2)
    }

    /// FLAC would clip them, so such a file is uploaded as it is
    @Test func peaksAboveFullScaleAreLeftAlone() throws {
        let wav = try makeTake(channels: 1, bitDepth: 32, isFloat: true, peak: 1.5)
        defer { try? FileManager.default.removeItem(at: wav) }
        // A folder of its own: other tests convert in the shared one meanwhile
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("flac_test_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        #expect(try UploadCompressor.flacCopy(of: wav, in: parent) == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
    }

    @Test func formatsFlacCannotHoldExactlyAreLeftAlone() throws {
        let int32 = try makeTake(channels: 1, bitDepth: 32, isFloat: false)
        defer { try? FileManager.default.removeItem(at: int32) }
        #expect(try UploadCompressor.flacCopy(of: int32) == nil)

        // Already compressed: a second conversion gains nothing
        let wav = try makeTake(channels: 1, bitDepth: 24, isFloat: false)
        defer { try? FileManager.default.removeItem(at: wav) }
        let flac = try #require(try UploadCompressor.flacCopy(of: wav))
        defer { UploadCompressor.remove(flac) }
        #expect(try UploadCompressor.flacCopy(of: flac) == nil)
    }
}
