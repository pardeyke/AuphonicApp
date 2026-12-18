import Foundation
import Testing
@testable import AuphonicApp

@MainActor
struct AudioPlayerMixerTests {

    private func wav(channels: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mixer_\(UUID().uuidString).wav")
        try makeWav(url: url, channels: channels, bitDepth: 24, isFloat: false) { _ in 0.25 }
        return url
    }

    @Test func muteAndSoloAreSharedByOriginalAndProcessed() throws {
        let original = try wav(channels: 4)
        let processed = try wav(channels: 4)
        defer { for url in [original, processed] { try? FileManager.default.removeItem(at: url) } }

        let player = AudioPlayerService()
        player.loadOriginal(url: original)
        player.toggleSolo(slot: .original, channel: 2)

        // Loading the result keeps the selection and applies it to both lanes
        player.loadProcessed(url: processed)
        #expect(player.hasProcessed)
        for slot in AudioPlayerService.Slot.allCases {
            #expect(player.isChannelSoloed(slot: slot, channel: 2))
            #expect(player.isChannelAudible(slot: slot, channel: 2))
            #expect(!player.isChannelAudible(slot: slot, channel: 1))
        }

        // Changed in one lane, changed in the other
        player.toggleSolo(slot: .processed, channel: 3)
        #expect(player.isChannelAudible(slot: .original, channel: 3))
        player.clearMixerState(slot: .processed)
        #expect(player.isChannelAudible(slot: .original, channel: 1))

        // Mute is linked the same way
        player.toggleMute(slot: .original, channel: 1)
        for slot in AudioPlayerService.Slot.allCases {
            #expect(player.isChannelMuted(slot: slot, channel: 1))
            #expect(!player.isChannelAudible(slot: slot, channel: 1))
            #expect(player.isChannelAudible(slot: slot, channel: 2))
        }
        player.toggleMute(slot: .processed, channel: 1)
        #expect(player.isChannelAudible(slot: .original, channel: 1))
    }

    @Test func soloOfAMissingChannelDoesNotSilenceTheOtherLane() throws {
        let original = try wav(channels: 4)
        let processed = try wav(channels: 1)
        defer { for url in [original, processed] { try? FileManager.default.removeItem(at: url) } }

        let player = AudioPlayerService()
        player.loadOriginal(url: original)
        player.loadProcessed(url: processed)
        player.toggleSolo(slot: .original, channel: 3)
        #expect(!player.isChannelAudible(slot: .original, channel: 1))
        #expect(player.isChannelAudible(slot: .processed, channel: 1))
    }
}
