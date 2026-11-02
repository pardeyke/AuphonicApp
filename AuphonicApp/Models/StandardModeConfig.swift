import Foundation

/// Settings for Standard mode: every file is sent to Auphonic as a whole, one
/// production per file, and comes back in the chosen output format. No channel
/// extraction and no grouping — the counterpart to `ChannelConfig`, which
/// exists for Mix Preparation mode.
@Observable
final class StandardModeConfig {
    /// Algorithms plus the output format/bitrate (`ManualOptionsState` already
    /// emits `output_files` for anything but "keep format")
    let options = ManualOptionsState()

    /// Automatic cutting (silence, fillers, coughs, music) — Standard mode
    /// only, because it changes the length of the audio
    let cutting = CuttingOptions()

    var selectedPresetUuid = ""
    var presetModified = false

    /// Write the settings that produced a file next to it as JSON
    var writeSettingsJson = false

    /// Preset to run the production with; empty once the user edited the
    /// settings, because then the manual settings are authoritative
    var presetUuidForProduction: String {
        presetModified ? "" : selectedPresetUuid
    }

    var productionSettings: [String: Any] {
        var settings = options.getSettings()
        var algorithms = (settings["algorithms"] as? [String: Any]) ?? [:]
        cutting.apply(to: &algorithms)
        settings["algorithms"] = algorithms
        return settings
    }

    var outputFormat: OutputFormat {
        options.outputFormat
    }

    /// Audio format written back into videos. The picker does not apply to
    /// them: the processed audio goes into a copy of the video as PCM, which
    /// is the only format that lands sample-exact in the container (see
    /// `VideoContainer`), and Auphonic is asked for it regardless of preset.
    static let videoAudioFormat: OutputFormat = .wav24

    /// Format Auphonic is asked for when processing `file`. Auphonic has no
    /// "same as input" audio format and will not start a production without
    /// `output_files`, so "Keep Format" is resolved from the file's own codec
    /// and bit depth. `nil` when an unmodified preset is in charge: its own
    /// output files stay authoritative then. Videos always get
    /// `videoAudioFormat`.
    func outputFormat(for file: BatchFile) -> OutputFormat? {
        if file.isVideo { return Self.videoAudioFormat }
        if outputFormat != .keep { return outputFormat }
        guard presetUuidForProduction.isEmpty else { return nil }
        return OutputFormat.matching(formatID: file.formatID, bitDepth: file.bitDepth, isFloat: file.isFloat)
    }

    /// Request settings for one file: `productionSettings` plus the resolved
    /// output file where "Keep Format" would otherwise send none. Videos
    /// always request PCM and never cut: cutting would shorten the audio and
    /// pull it out of sync with the picture.
    func productionSettings(for file: BatchFile) -> [String: Any] {
        var settings = productionSettings
        if file.isVideo {
            settings["output_files"] = [["format": Self.videoAudioFormat.rawValue]]
            var algorithms = (settings["algorithms"] as? [String: Any]) ?? [:]
            CuttingOptions.disableAll(in: &algorithms)
            settings["algorithms"] = algorithms
        } else if outputFormat == .keep, let format = outputFormat(for: file) {
            var outputFile: [String: Any] = ["format": format.rawValue]
            if let bitrate = format.bitrate(matchingBytes: file.fileSize, duration: file.duration) {
                outputFile["bitrate"] = "\(bitrate)"
            }
            settings["output_files"] = [outputFile]
        }
        return settings
    }

    /// Extension of the file Auphonic will return for `file`; `nil` when a
    /// preset decides the format, so the caller has to look at what arrived.
    /// Videos keep their own container, so this is the audio's extension only.
    func outputFileExtension(for file: BatchFile) -> String? {
        outputFormat(for: file)?.fileExtension
    }

    /// Whether there is anything worth sending: a preset, at least one enabled
    /// algorithm, a cutter, or a format conversion.
    var hasValidConfiguration: Bool {
        !presetUuidForProduction.isEmpty
            || options.hasAnyAlgorithmEnabled()
            || cutting.isActive
            || outputFormat != .keep
    }
}
