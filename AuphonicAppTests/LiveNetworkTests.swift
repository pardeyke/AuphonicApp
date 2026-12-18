import Testing
import Foundation
import AVFoundation
@testable import AuphonicApp

/// Runs the real client and batch engine against the real Auphonic API while
/// `Tools/chaos_proxy.py` disturbs the connection. Costs credits (3 minutes
/// per production), so it only runs on request:
///
///     python3 Tools/chaos_proxy.py &
///     TEST_RUNNER_AUPHONIC_LIVE_TESTS=1 xcodebuild … test -only-testing:AuphonicAppTests/LiveNetworkTests
///
/// Uses the token stored by the app and deletes the productions it made.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AUPHONIC_LIVE_TESTS"] == "1"))
struct LiveNetworkTests {

    /// Ports of the proxy's scenarios
    private enum Connection: Int {
        case clean = 8901, uploadCut, stall, outage, downloadCut, drive
    }

    private func makeClient(_ connection: Connection, stallTimeout: TimeInterval = 60) throws -> AuphonicAPIClient {
        let token = SettingsManager().apiToken
        try #require(!token.isEmpty, "no token stored in the app")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [
            "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": connection.rawValue
        ]
        let client = AuphonicAPIClient(configuration: configuration, stallTimeout: stallTimeout)
        client.token = token
        return client
    }

    /// Noise bursts, different per channel: cannot be compressed in transit
    /// and gives Auphonic something to process
    private func makeTake(_ name: String, channels: Int, seconds: Double, in folder: URL) throws -> BatchFile {
        let url = folder.appendingPathComponent(name)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000.0, AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings)
            let frames = AVAudioFrameCount(48000 * seconds)
            // More than 2 channels need an explicit channel layout
            let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)))
            let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, interleaved: false, channelLayout: layout)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            let data = try #require(buffer.floatChannelData)
            var seed: UInt32 = 1
            for channel in 0..<channels {
                for frame in 0..<Int(frames) {
                    seed = seed &* 1664525 &+ 1013904223
                    let noise = Float(Int32(bitPattern: seed)) / Float(Int32.max)
                    let isLoud = (frame / 12000 + channel) % 2 == 0
                    data[channel][frame] = noise * (isLoud ? 0.2 : 0.02)
                }
            }
            try file.write(from: buffer)
        }
        return try #require(BatchFile(url: url))
    }

    private struct Result {
        var status: BatchFileStatus
        var steps: [String]
        var seconds: Double
        var sameLength: Bool
        var changedChannels: [Bool]
    }

    private func run(_ connection: Connection, channels: Int, seconds: Double, stallTimeout: TimeInterval = 60,
                     mode: ProductionMode? = nil, uploadFormat: UploadFormat = .flac) async throws -> Result {
        let client = try makeClient(connection, stallTimeout: stallTimeout)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("live_\(UUID().uuidString)")
        let destination = folder.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let file = try makeTake("network-test-\(connection).wav", channels: channels, seconds: seconds, in: folder)
        let workflow = BatchWorkflow(apiClient: client)
        workflow.deleteProductionsAfterDownload = true
        workflow.uploadFormat = uploadFormat
        let start = Date()

        if let mode {
            let groups = FileGrouper.makeGroups(from: [file])
            groups[0].config.productionMode = mode
            groups[0].config.sharedOptions.levelerEnabled = true
            workflow.start(groups: groups, destination: destination)
        } else {
            let config = StandardModeConfig()
            config.options.levelerEnabled = true
            workflow.start(files: [file], config: config, destination: destination)
        }

        var steps: [String] = []
        while workflow.isRunning, Date().timeIntervalSince(start) < 900 {
            if case .processing(let step) = file.status, steps.last != step { steps.append(step) }
            try await Task.sleep(for: .milliseconds(20))
        }
        if workflow.isRunning { workflow.cancel() }

        var result = Result(status: file.status, steps: steps, seconds: Date().timeIntervalSince(start),
                            sameLength: false, changedChannels: [])
        if case .done(let output) = file.status {
            result.sameLength = try AVAudioFile(forReading: output).length == file.frameCount
            for channel in 0..<channels {
                result.changedChannels.append(
                    try readChannel(output, channel: channel) != readChannel(file.url, channel: channel))
            }
        }
        print("LIVE \(connection) \(mode.map { "\($0)" } ?? "standard"): \(result)")
        return result
    }

    private func expectProcessed(_ result: Result) {
        guard case .done = result.status else { Issue.record("not finished: \(result.status)"); return }
        #expect(result.sameLength)
        #expect(result.changedChannels.allSatisfy { $0 })
    }

    @Test func cleanConnection() async throws {
        expectProcessed(try await run(.clean, channels: 2, seconds: 20))
    }

    @Test func cleanConnectionOriginalUpload() async throws {
        expectProcessed(try await run(.clean, channels: 2, seconds: 20, uploadFormat: .original))
    }

    @Test func uploadCutTwice() async throws {
        let result = try await run(.uploadCut, channels: 2, seconds: 20)
        expectProcessed(result)
        #expect(result.steps.filter { $0 == "Connection problem, retrying…" }.count == 2)
    }

    @Test func uploadStalls() async throws {
        let result = try await run(.stall, channels: 2, seconds: 60, stallTimeout: 10)
        expectProcessed(result)
        #expect(result.steps.contains("Connection problem, retrying…"))
    }

    @Test func outageDuringUpload() async throws {
        let result = try await run(.outage, channels: 2, seconds: 20)
        expectProcessed(result)
        #expect(result.steps.contains("Waiting for connection…"))
    }

    /// An interrupted download continues where it stopped and is identical to
    /// one made without interruption
    @Test func downloadResumes() async throws {
        let client = try makeClient(.clean)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("live_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try makeTake("network-test-resume.wav", channels: 2, seconds: 30, in: folder)
        let config = StandardModeConfig()
        config.options.levelerEnabled = true

        let uuid = try await client.createProduction(
            presetUuid: "", manualSettings: config.productionSettings(for: file), title: "network-test-resume")
        let created = try await client.getProductionStatus(productionUuid: uuid)
        try await client.uploadFile(productionUuid: uuid, file: file.url)
        let uploaded = try await client.getProductionStatus(productionUuid: uuid)
        #expect(!uploaded.hasStarted)
        try await client.startProduction(productionUuid: uuid)
        var status = try await client.getProductionStatus(productionUuid: uuid)
        #expect(status.hasStarted)
        print("LIVE states: created \(created.statusCode), uploaded \(uploaded.statusCode), started \(status.statusCode)")
        for _ in 0..<150 where !status.isDone && !status.isError {
            try await Task.sleep(for: .seconds(2))
            status = try await client.getProductionStatus(productionUuid: uuid)
        }
        try #require(status.isDone)

        let reference = try await client.downloadFile(from: status.outputFileUrl)
        defer { try? FileManager.default.removeItem(at: reference) }

        let disturbed = try makeClient(.downloadCut)
        var interruptions = 0
        var downloaded: URL?
        while downloaded == nil, interruptions < 5 {
            do { downloaded = try await disturbed.downloadFile(from: status.outputFileUrl) } catch {
                #expect(NetworkRetry.isConnectionError(error))
                interruptions += 1
            }
        }
        let result = try #require(downloaded)
        defer { try? FileManager.default.removeItem(at: result) }
        #expect(interruptions == 2)
        #expect(try Data(contentsOf: result) == Data(contentsOf: reference))
        try await client.deleteProduction(uuid: uuid)
    }

    @Test func driveStandard() async throws {
        expectProcessed(try await run(.drive, channels: 2, seconds: 10))
    }

    @Test func driveSingletrack() async throws {
        expectProcessed(try await run(.drive, channels: 3, seconds: 10, mode: .singletrack))
    }

    @Test func driveMultitrack() async throws {
        expectProcessed(try await run(.drive, channels: 3, seconds: 7, mode: .multitrack))
    }

    /// Runs last: interrupted runs can leave productions behind (a lost answer
    /// to a create or delete request). Found by output file
    /// name, because Auphonic rewrites the titles.
    @Test func removeLeftoverProductions() async throws {
        let client = try makeClient(.clean)
        func leftovers() async throws -> [(uuid: String, name: String)] {
            var request = URLRequest(url: URL(string: "https://auphonic.com/api/productions.json?limit=60&minimal_data=1")!)
            request.setValue("Bearer \(client.token)", forHTTPHeaderField: "Authorization")
            let (data, _) = try await URLSession.shared.data(for: request)
            let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try #require(json["data"] as? [[String: Any]]).compactMap { entry in
                let names = (entry["output_files"] as? [[String: Any]] ?? []).compactMap { $0["filename"] as? String }
                guard let uuid = entry["uuid"] as? String,
                      let name = names.first(where: { $0.hasPrefix("network-test-") }) else { return nil }
                return (uuid, name)
            }
        }
        for production in try await leftovers() {
            print("LIVE removing \(production.name)")
            try await client.deleteProduction(uuid: production.uuid)
        }
        #expect(try await leftovers().isEmpty)
    }
}
