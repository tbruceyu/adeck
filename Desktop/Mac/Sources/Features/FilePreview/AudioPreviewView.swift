import AppKit
import AudioToolbox
import AVFoundation
import ImageIO
import SwiftUI

// MARK: - Formatting Helpers

enum AudioPreviewFormatter {
    static let supportedPlaybackRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    static func formatSampleRate(_ hz: Double) -> String {
        guard hz.isFinite, hz > 0 else { return "" }
        let khz = hz / 1000.0
        if abs(khz.rounded() - khz) < 0.05 {
            return "\(Int(khz.rounded())) kHz"
        }
        return String(format: "%.1f kHz", khz)
    }

    static func formatBitRate(_ bps: Double) -> String {
        guard bps.isFinite, bps > 0 else { return "" }
        let kbps = bps / 1000.0
        if kbps >= 1000.0 {
            return String(format: "%.1f Mbps", kbps / 1000.0)
        }
        return "\(Int(kbps.rounded())) kbps"
    }

    static func formatChannels(_ count: Int) -> String {
        switch count {
        case ...0:
            return ""
        case 1:
            return String(localized: "Mono")
        case 2:
            return String(localized: "Stereo")
        default:
            return String(localized: "\(count) ch")
        }
    }

    static func formatRate(_ rate: Float) -> String {
        if abs(rate - Float(Int(rate))) < 0.01 {
            return "\(Int(rate))×"
        }
        let roundedTwo = (rate * 100).rounded() / 100
        if abs(roundedTwo * 10 - (roundedTwo * 10).rounded()) < 0.01 {
            return String(format: "%.1f×", roundedTwo)
        }
        return String(format: "%.2f×", roundedTwo)
    }

    static func formatFileSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Normalizes raw peak amplitudes into a bounded display range (`0.08...1.0`)
    /// so quiet passages remain visible while loud peaks fill the bar height.
    static func normalizeWaveform(_ peaks: [Float]) -> [Float] {
        guard !peaks.isEmpty else { return [] }
        let maxPeak = peaks.max() ?? 0
        guard maxPeak > 0.0001 else {
            return Array(repeating: 0.12, count: peaks.count)
        }
        return peaks.map { value in
            let normalized = max(0, min(1, value / maxPeak))
            // Apply a gentle power curve so dynamic range reads naturally.
            let shaped = powf(normalized, 0.72)
            return max(0.08, min(1.0, shaped))
        }
    }
}

// MARK: - Metadata

struct AudioPreviewMetadata: Equatable {
    var title: String?
    var artist: String?
    var album: String?
    var artwork: NSImage?
    var formatLabel: String
    var sampleRateHz: Double?
    var channelCount: Int?
    var bitRateBps: Double?
    var fileSizeBytes: Int64

    static func placeholder(for url: URL) -> AudioPreviewMetadata {
        let ext = url.pathExtension.uppercased()
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return AudioPreviewMetadata(
            title: nil,
            artist: nil,
            album: nil,
            artwork: nil,
            formatLabel: ext.isEmpty ? "AUDIO" : ext,
            sampleRateHz: nil,
            channelCount: nil,
            bitRateBps: nil,
            fileSizeBytes: size
        )
    }

    func displayTitle(fallbackURL: URL) -> String {
        if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        let stem = fallbackURL.deletingPathExtension().lastPathComponent
        return stem.isEmpty ? fallbackURL.lastPathComponent : stem
    }

    func subtitle(fallbackURL: URL) -> String {
        let parts = [artist, album]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !parts.isEmpty {
            return parts.joined(separator: " · ")
        }
        return fallbackURL.lastPathComponent
    }

    func copyableSummary(url: URL, duration: Double) -> String {
        var lines: [String] = []
        lines.append("\(displayTitle(fallbackURL: url)) (\(url.lastPathComponent))")
        let artistAlbum = [artist, album]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !artistAlbum.isEmpty {
            lines.append(artistAlbum.joined(separator: " — "))
        }
        var specs: [String] = [formatLabel]
        if duration.isFinite && duration > 0 {
            specs.append(AudioPreviewFormatter.formatTime(duration))
        }
        if let sr = sampleRateHz {
            specs.append(AudioPreviewFormatter.formatSampleRate(sr))
        }
        if let ch = channelCount {
            let text = AudioPreviewFormatter.formatChannels(ch)
            if !text.isEmpty { specs.append(text) }
        }
        if let br = bitRateBps, br > 0 {
            specs.append(AudioPreviewFormatter.formatBitRate(br))
        }
        if fileSizeBytes > 0 {
            specs.append(AudioPreviewFormatter.formatFileSize(fileSizeBytes))
        }
        lines.append(specs.joined(separator: " · "))
        lines.append(url.path(percentEncoded: false))
        return lines.joined(separator: "\n")
    }

    static func == (lhs: AudioPreviewMetadata, rhs: AudioPreviewMetadata) -> Bool {
        lhs.title == rhs.title
            && lhs.artist == rhs.artist
            && lhs.album == rhs.album
            && (lhs.artwork === rhs.artwork)
            && lhs.formatLabel == rhs.formatLabel
            && lhs.sampleRateHz == rhs.sampleRateHz
            && lhs.channelCount == rhs.channelCount
            && lhs.bitRateBps == rhs.bitRateBps
            && lhs.fileSizeBytes == rhs.fileSizeBytes
    }
}

// MARK: - Streaming Waveform Extractor

private enum AudioWaveformExtractor {
    /// Maximum audio duration for waveform decoding (2 hours) to keep CPU work bounded.
    private static let maxWaveformDurationSeconds: Double = 2 * 60 * 60
    /// Low-rate mono PCM target keeps decoding fast and memory footprint minimal.
    private static let analysisSampleRate: Double = 8_000
    static let defaultBarCount = 120

    static func extract(from url: URL, duration: Double, barCount: Int = defaultBarCount) async -> [Float]? {
        guard duration.isFinite, duration > 0, duration <= maxWaveformDurationSeconds, barCount > 0 else {
            return nil
        }

        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio),
              let track = tracks.first,
              let reader = try? AVAssetReader(asset: asset) else {
            return nil
        }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: analysisSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]

        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        let estimatedTotalSamples = max(Int(duration * analysisSampleRate), barCount)
        let samplesPerBucket = max(1, estimatedTotalSamples / barCount)

        var peaks = [Float](repeating: 0, count: barCount)
        var currentSampleIndex = 0

        while reader.status == .reading {
            if Task.isCancelled {
                reader.cancelReading()
                return nil
            }
            guard let sampleBuffer = output.copyNextSampleBuffer() else { break }
            guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { continue }

            var length = 0
            var dataPointer: UnsafeMutablePointer<Int8>?
            let status = CMBlockBufferGetDataPointer(
                blockBuffer,
                atOffset: 0,
                lengthAtOffsetOut: nil,
                totalLengthOut: &length,
                dataPointerOut: &dataPointer
            )
            guard status == kCMBlockBufferNoErr, let dataPointer, length >= 2 else { continue }

            let sampleCount = length / MemoryLayout<Int16>.size
            dataPointer.withMemoryRebound(to: Int16.self, capacity: sampleCount) { samples in
                var i = 0
                while i < sampleCount {
                    let bucket = min(barCount - 1, currentSampleIndex / samplesPerBucket)
                    let sample = samples[i]
                    let magnitude = sample == Int16.min
                        ? 1.0 as Float
                        : Float(abs(Int32(sample))) / Float(Int16.max)
                    if magnitude > peaks[bucket] {
                        peaks[bucket] = magnitude
                    }
                    currentSampleIndex += 1
                    i += 1
                }
            }
        }

        guard currentSampleIndex > 0, !Task.isCancelled else { return nil }
        return AudioPreviewFormatter.normalizeWaveform(peaks)
    }
}

// MARK: - Player Resource Ownership (Deterministic Cleanup)

/// Holds AVFoundation playback objects and observers so teardown and `deinit`
/// can always release them deterministically without leaking timers or audio.
private final class AudioPlayerResourceBag: @unchecked Sendable {
    var player: AVPlayer?
    var timeObserver: Any?
    var endObserver: NSObjectProtocol?
    var statusObservation: NSKeyValueObservation?
    var timeControlObservation: NSKeyValueObservation?

    func releaseAll() {
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil

        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let player {
            if let timeObserver {
                player.removeTimeObserver(timeObserver)
                self.timeObserver = nil
            }
            player.pause()
            player.replaceCurrentItem(with: nil)
            self.player = nil
        } else {
            timeObserver = nil
        }
    }

    deinit {
        releaseAll()
    }
}

// MARK: - Audio Preview Controller

@MainActor
final class AudioPreviewController: ObservableObject {
    @Published private(set) var url: URL
    @Published private(set) var isLoading = true
    @Published private(set) var isPlaying = false
    @Published var isLooping = false
    @Published private(set) var isMuted = false
    @Published private(set) var volume: Float = 1.0
    @Published private(set) var playbackRate: Float = 1.0
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published var showRemainingTime = false
    @Published private(set) var waveform: [Float] = []
    @Published private(set) var isLoadingWaveform = false
    @Published private(set) var metadata: AudioPreviewMetadata
    @Published private(set) var errorMessage: String?

    private let resources = AudioPlayerResourceBag()
    private var loadTask: Task<Void, Never>?
    private var waveformTask: Task<Void, Never>?
    private var isScrubbing = false
    private var lastNonZeroVolume: Float = 1.0
    private var loadGeneration: UInt64 = 0

    init(url: URL) {
        self.url = url
        self.metadata = AudioPreviewMetadata.placeholder(for: url)
        load(url: url, preserveSettings: false)
    }

    deinit {
        loadTask?.cancel()
        waveformTask?.cancel()
        resources.releaseAll()
    }

    var progress: Double {
        guard duration.isFinite, duration > 0 else { return 0 }
        return max(0, min(1, currentTime / duration))
    }

    var canControlPlayback: Bool {
        errorMessage == nil && !isLoading && resources.player != nil
    }

    func reload() {
        load(url: url, preserveSettings: true)
    }

    func teardown() {
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        waveformTask?.cancel()
        waveformTask = nil
        resources.releaseAll()
        isPlaying = false
        isScrubbing = false
        isLoadingWaveform = false
    }

    // MARK: Playback Controls

    func togglePlayPause() {
        guard let player = resources.player, errorMessage == nil else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            // If playback finished at the end, restart cleanly from 0:00.
            if duration > 0, currentTime >= max(0, duration - 0.05) {
                seek(to: 0)
            }
            player.playImmediately(atRate: playbackRate)
            isPlaying = true
        }
    }

    func pause() {
        guard let player = resources.player else { return }
        player.pause()
        isPlaying = false
    }

    func restart() {
        seek(to: 0)
        if !isPlaying, resources.player != nil, errorMessage == nil {
            resources.player?.playImmediately(atRate: playbackRate)
            isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        guard let player = resources.player else { return }
        let upper = duration.isFinite && duration > 0 ? duration : max(0, seconds)
        let clamped = max(0, min(upper, seconds))
        currentTime = clamped
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func seek(by delta: Double) {
        seek(to: currentTime + delta)
    }

    func beginScrubbing() {
        isScrubbing = true
    }

    func updateScrubbing(progress fraction: Double) {
        guard duration.isFinite, duration > 0 else { return }
        let clamped = max(0, min(1, fraction))
        currentTime = clamped * duration
    }

    func endScrubbing(progress fraction: Double) {
        isScrubbing = false
        guard duration.isFinite, duration > 0 else { return }
        let clamped = max(0, min(1, fraction))
        seek(to: clamped * duration)
    }

    func setVolume(_ newVolume: Float) {
        let clamped = max(0, min(1, newVolume))
        volume = clamped
        if clamped > 0.001 {
            lastNonZeroVolume = clamped
            isMuted = false
        } else {
            isMuted = true
        }
        resources.player?.volume = clamped
        resources.player?.isMuted = isMuted
    }

    func adjustVolume(by delta: Float) {
        let base = isMuted ? 0 : volume
        setVolume(base + delta)
    }

    func toggleMute() {
        if isMuted || volume <= 0.001 {
            isMuted = false
            volume = max(0.2, lastNonZeroVolume)
        } else {
            lastNonZeroVolume = volume
            isMuted = true
        }
        resources.player?.isMuted = isMuted
        resources.player?.volume = volume
    }

    func setPlaybackRate(_ rate: Float) {
        let clamped = max(0.5, min(2.0, rate))
        playbackRate = clamped
        if isPlaying {
            resources.player?.rate = clamped
        }
    }

    func stepPlaybackRate(delta: Int) {
        let rates = AudioPreviewFormatter.supportedPlaybackRates
        let currentIndex = rates.enumerated().min(by: {
            abs($0.element - playbackRate) < abs($1.element - playbackRate)
        })?.offset ?? 2
        let nextIndex = max(0, min(rates.count - 1, currentIndex + delta))
        setPlaybackRate(rates[nextIndex])
    }

    func toggleLoop() {
        isLooping.toggle()
    }

    // MARK: Loading

    private func load(url: URL, preserveSettings: Bool) {
        loadGeneration &+= 1
        let generation = loadGeneration

        loadTask?.cancel()
        waveformTask?.cancel()
        resources.releaseAll()

        self.url = url
        self.isLoading = true
        self.isPlaying = false
        self.isScrubbing = false
        self.currentTime = 0
        self.duration = 0
        self.waveform = []
        self.isLoadingWaveform = false
        self.errorMessage = nil
        self.metadata = AudioPreviewMetadata.placeholder(for: url)
        if !preserveSettings {
            self.playbackRate = 1.0
            self.volume = 1.0
            self.isMuted = false
            self.isLooping = false
        }

        loadTask = Task { [weak self] in
            let asset = AVURLAsset(url: url)
            do {
                let isPlayable = try await asset.load(.isPlayable)
                let loadedDuration = try await asset.load(.duration)
                let audioTracks = try await asset.loadTracks(withMediaType: .audio)
                let commonMetadata = try await asset.load(.commonMetadata)

                guard !Task.isCancelled else { return }

                guard isPlayable, !audioTracks.isEmpty else {
                    await MainActor.run { [weak self] in
                        guard let self, self.loadGeneration == generation else { return }
                        self.isLoading = false
                        self.errorMessage = String(localized: "Unable to play this audio file.")
                    }
                    return
                }

                let extractedMeta = await Self.extractMetadata(
                    url: url,
                    track: audioTracks.first,
                    commonMetadata: commonMetadata
                )

                guard !Task.isCancelled else { return }

                let durationSeconds = loadedDuration.isNumeric && loadedDuration.seconds.isFinite
                    ? max(0, loadedDuration.seconds)
                    : 0

                await MainActor.run { [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    self.metadata = extractedMeta
                    self.duration = durationSeconds
                    self.attachPlayer(for: asset, generation: generation)
                    self.startWaveformExtraction(url: url, duration: durationSeconds, generation: generation)
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.loadGeneration == generation else { return }
                    self.isLoading = false
                    self.errorMessage = error.localizedDescription.isEmpty
                        ? String(localized: "Unable to play this audio file.")
                        : error.localizedDescription
                }
            }
        }
    }

    private func attachPlayer(for asset: AVURLAsset, generation: UInt64) {
        let item = AVPlayerItem(asset: asset)
        item.audioTimePitchAlgorithm = .timeDomain

        let player = AVPlayer(playerItem: item)
        player.volume = volume
        player.isMuted = isMuted
        player.actionAtItemEnd = .pause
        resources.player = player

        resources.statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            let status = observedItem.status
            let itemError = observedItem.error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                switch status {
                case .readyToPlay:
                    self.isLoading = false
                    self.errorMessage = nil
                    let d = observedItem.duration.seconds
                    if d.isFinite && d > 0 {
                        self.duration = d
                    }
                case .failed:
                    self.isLoading = false
                    self.isPlaying = false
                    self.errorMessage = itemError ?? String(localized: "Unable to play this audio file.")
                case .unknown:
                    break
                @unknown default:
                    break
                }
            }
        }

        resources.timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
            let playing = observedPlayer.timeControlStatus == .playing
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                if !self.isScrubbing {
                    self.isPlaying = playing
                }
            }
        }

        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        resources.timeObserver = player.addPeriodicTimeObserver(
            forInterval: interval,
            queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.loadGeneration == generation, !self.isScrubbing else { return }
                let secs = time.seconds
                if secs.isFinite && secs >= 0 {
                    self.currentTime = self.duration > 0 ? min(secs, self.duration) : secs
                }
            }
        }

        resources.endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                if self.isLooping {
                    self.seek(to: 0)
                    self.resources.player?.playImmediately(atRate: self.playbackRate)
                    self.isPlaying = true
                } else {
                    self.isPlaying = false
                    if self.duration > 0 {
                        self.currentTime = self.duration
                    }
                }
            }
        }
    }

    private func startWaveformExtraction(url: URL, duration: Double, generation: UInt64) {
        guard duration.isFinite, duration > 0 else { return }
        isLoadingWaveform = true
        waveformTask = Task.detached(priority: .utility) { [weak self] in
            let peaks = await AudioWaveformExtractor.extract(from: url, duration: duration)
            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == generation else { return }
                self.isLoadingWaveform = false
                if let peaks {
                    self.waveform = peaks
                }
            }
        }
    }

    nonisolated private static func extractMetadata(
        url: URL,
        track: AVAssetTrack?,
        commonMetadata: [AVMetadataItem]
    ) async -> AudioPreviewMetadata {
        var meta = AudioPreviewMetadata.placeholder(for: url)

        for item in commonMetadata {
            guard let key = item.commonKey else { continue }
            switch key {
            case .commonKeyTitle:
                if meta.title == nil {
                    meta.title = try? await item.load(.stringValue)
                }
            case .commonKeyArtist:
                if meta.artist == nil {
                    meta.artist = try? await item.load(.stringValue)
                }
            case .commonKeyAlbumName:
                if meta.album == nil {
                    meta.album = try? await item.load(.stringValue)
                }
            case .commonKeyArtwork:
                if meta.artwork == nil,
                   let data = try? await item.load(.dataValue) {
                    meta.artwork = downsampledArtwork(from: data, maxPixelSize: 512)
                }
            default:
                break
            }
        }

        if let track {
            if let rate = try? await track.load(.estimatedDataRate), rate > 0 {
                meta.bitRateBps = Double(rate)
            }
            if let descriptions = try? await track.load(.formatDescriptions),
               let firstDesc = descriptions.first,
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(firstDesc)?.pointee {
                if asbd.mSampleRate > 0 {
                    meta.sampleRateHz = asbd.mSampleRate
                }
                if asbd.mChannelsPerFrame > 0 {
                    meta.channelCount = Int(asbd.mChannelsPerFrame)
                }
            }
        }

        // Fallback to Core Audio stream description when AVAssetTrack omits details.
        if meta.sampleRateHz == nil || meta.channelCount == nil {
            var audioFile: AudioFileID?
            if AudioFileOpenURL(url as CFURL, .readPermission, 0, &audioFile) == noErr,
               let audioFile {
                defer { AudioFileClose(audioFile) }
                var streamDesc = AudioStreamBasicDescription()
                var propSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                if AudioFileGetProperty(audioFile, kAudioFilePropertyDataFormat, &propSize, &streamDesc) == noErr {
                    if meta.sampleRateHz == nil && streamDesc.mSampleRate > 0 {
                        meta.sampleRateHz = streamDesc.mSampleRate
                    }
                    if meta.channelCount == nil && streamDesc.mChannelsPerFrame > 0 {
                        meta.channelCount = Int(streamDesc.mChannelsPerFrame)
                    }
                }
            }
        }

        return meta
    }

    /// Downsamples embedded cover art off-main so huge album images never bloat memory.
    nonisolated private static func downsampledArtwork(from data: Data, maxPixelSize: Int) -> NSImage? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, options as CFDictionary) else {
            return nil
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }
}

// MARK: - Audio Preview View

struct AudioPreviewView: View {
    @ObservedObject var controller: AudioPreviewController
    let url: URL
    let relativePath: String?
    let palette: WincChromePalette
    let onCopyBanner: (String) -> Void
    let onReload: () -> Void
    let onOpenWithSystemApp: () -> Void

    var body: some View {
        ZStack {
            palette.surfaceBg.ignoresSafeArea()

            if let error = controller.errorMessage {
                errorStateView(message: error)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 24) {
                        headerCard
                        waveformSection
                        transportControls
                        secondaryControls
                        shortcutHintRow
                    }
                    .padding(.horizontal, 32)
                    .padding(.vertical, 28)
                    .frame(maxWidth: 680)
                    .frame(maxWidth: .infinity)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .contextMenu {
            audioContextMenu
        }
    }

    // MARK: Header (Artwork + Metadata)

    private var headerCard: some View {
        HStack(spacing: 20) {
            artworkView

            VStack(alignment: .leading, spacing: 6) {
                Text(controller.metadata.displayTitle(fallbackURL: url))
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(palette.text)
                    .lineLimit(2)
                    .textSelection(.enabled)

                Text(controller.metadata.subtitle(fallbackURL: url))
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                metadataPills
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(18)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.frameBg.opacity(palette.isDark ? 0.65 : 0.72))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private var artworkView: some View {
        Group {
            if let artwork = controller.metadata.artwork {
                Image(nsImage: artwork)
                    .resizable()
                    .scaledToFill()
                    .contextMenu {
                        Button {
                            _ = AdeckImageClipboard.copyImage(artwork)
                        } label: {
                            Label(String(localized: "Copy Image"), systemImage: "doc.on.doc")
                        }
                    }
            } else {
                ZStack {
                    LinearGradient(
                        colors: [
                            palette.accent.opacity(palette.isDark ? 0.36 : 0.24),
                            palette.accent.opacity(palette.isDark ? 0.14 : 0.08),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    Image(systemName: controller.isPlaying ? "waveform" : "music.note")
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(palette.accent)
                }
            }
        }
        .frame(width: 84, height: 84)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private var metadataPills: some View {
        let items = metadataItems
        return HStack(spacing: 6) {
            ForEach(items, id: \.self) { label in
                Text(label)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        Capsule().fill(palette.pillBg)
                    )
                    .overlay(
                        Capsule().stroke(palette.border, lineWidth: 0.5)
                    )
            }
        }
    }

    private var metadataItems: [String] {
        var result: [String] = [controller.metadata.formatLabel]
        if let sr = controller.metadata.sampleRateHz {
            let formatted = AudioPreviewFormatter.formatSampleRate(sr)
            if !formatted.isEmpty { result.append(formatted) }
        }
        if let ch = controller.metadata.channelCount {
            let formatted = AudioPreviewFormatter.formatChannels(ch)
            if !formatted.isEmpty { result.append(formatted) }
        }
        if let br = controller.metadata.bitRateBps, br > 0 {
            let formatted = AudioPreviewFormatter.formatBitRate(br)
            if !formatted.isEmpty { result.append(formatted) }
        }
        let size = AudioPreviewFormatter.formatFileSize(controller.metadata.fileSizeBytes)
        if !size.isEmpty {
            result.append(size)
        }
        return result
    }

    // MARK: Waveform + Time Scrubber

    private var waveformSection: some View {
        VStack(spacing: 10) {
            AudioWaveformScrubber(
                peaks: controller.waveform,
                progress: controller.progress,
                duration: controller.duration,
                isLoading: controller.isLoading,
                isLoadingWaveform: controller.isLoadingWaveform,
                palette: palette,
                onBeginScrub: { controller.beginScrubbing() },
                onScrub: { controller.updateScrubbing(progress: $0) },
                onEndScrub: { controller.endScrubbing(progress: $0) }
            )
            .frame(height: 84)

            HStack {
                Text(AudioPreviewFormatter.formatTime(controller.currentTime))
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(palette.textMuted)

                Spacer()

                Button {
                    controller.showRemainingTime.toggle()
                } label: {
                    let rightText: String = {
                        if controller.showRemainingTime && controller.duration > 0 {
                            let remaining = max(0, controller.duration - controller.currentTime)
                            return "-\(AudioPreviewFormatter.formatTime(remaining))"
                        }
                        return AudioPreviewFormatter.formatTime(controller.duration)
                    }()
                    Text(rightText)
                        .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(palette.textMuted)
                }
                .buttonStyle(.plain)
                .help(String(localized: "Toggle Remaining Time"))
            }
        }
    }

    // MARK: Transport Controls

    private var transportControls: some View {
        HStack(spacing: 22) {
            AudioControlButton(
                systemName: "gobackward.10",
                size: 17,
                active: false,
                palette: palette,
                help: String(localized: "Skip Backward 10s (← / ⇧←)")
            ) {
                controller.seek(by: -10)
            }
            .disabled(!controller.canControlPlayback)

            Button {
                controller.togglePlayPause()
            } label: {
                ZStack {
                    Circle()
                        .fill(palette.accent)
                        .frame(width: 48, height: 48)
                        .shadow(color: palette.accent.opacity(0.28), radius: 8, x: 0, y: 3)

                    if controller.isLoading {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .offset(x: controller.isPlaying ? 0 : 1.5)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(!controller.canControlPlayback)
            .help(controller.isPlaying
                ? String(localized: "Pause (Space)")
                : String(localized: "Play (Space)"))

            AudioControlButton(
                systemName: "goforward.10",
                size: 17,
                active: false,
                palette: palette,
                help: String(localized: "Skip Forward 10s (→ / ⇧→)")
            ) {
                controller.seek(by: 10)
            }
            .disabled(!controller.canControlPlayback)
        }
    }

    // MARK: Speed, Loop & Volume Bar

    private var secondaryControls: some View {
        HStack(spacing: 14) {
            // Loop toggle.
            AudioControlButton(
                systemName: "repeat",
                size: 13,
                active: controller.isLooping,
                palette: palette,
                help: String(localized: "Loop Playback")
            ) {
                controller.toggleLoop()
            }

            // Playback speed selector.
            Menu {
                ForEach(AudioPreviewFormatter.supportedPlaybackRates, id: \.self) { rate in
                    Button {
                        controller.setPlaybackRate(rate)
                    } label: {
                        HStack {
                            Text(AudioPreviewFormatter.formatRate(rate))
                            if abs(controller.playbackRate - rate) < 0.01 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text(AudioPreviewFormatter.formatRate(controller.playbackRate))
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(abs(controller.playbackRate - 1.0) > 0.01 ? palette.accent : palette.textMuted)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(palette.pillBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(palette.border, lineWidth: 0.75)
                    )
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(String(localized: "Playback Speed ([ / ])"))

            Spacer()

            // Volume mute button + slider.
            HStack(spacing: 8) {
                AudioControlButton(
                    systemName: volumeIconName,
                    size: 13,
                    active: controller.isMuted,
                    palette: palette,
                    help: controller.isMuted
                        ? String(localized: "Unmute (M)")
                        : String(localized: "Mute (M)")
                ) {
                    controller.toggleMute()
                }

                Slider(
                    value: Binding(
                        get: { Double(controller.isMuted ? 0 : controller.volume) },
                        set: { controller.setVolume(Float($0)) }
                    ),
                    in: 0...1
                )
                .controlSize(.small)
                .tint(palette.accent)
                .frame(width: 110)
                .help(String(localized: "Volume (↑ / ↓)"))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.frameBg.opacity(palette.isDark ? 0.5 : 0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(palette.border, lineWidth: 1)
        )
    }

    private var volumeIconName: String {
        if controller.isMuted || controller.volume <= 0.001 {
            return "speaker.slash.fill"
        }
        if controller.volume < 0.35 {
            return "speaker.wave.1.fill"
        }
        if controller.volume < 0.7 {
            return "speaker.wave.2.fill"
        }
        return "speaker.wave.3.fill"
    }

    private var shortcutHintRow: some View {
        Text(String(localized: "Space Play/Pause · ←/→ Seek · ↑/↓ Volume · M Mute · [/] Speed · 0 Restart"))
            .font(.system(size: 11))
            .foregroundStyle(palette.textDim)
            .multilineTextAlignment(.center)
    }

    // MARK: Error State

    private func errorStateView(message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.badge.exclamationmark")
                .font(.system(size: 32))
                .foregroundStyle(palette.textMuted)
            Text(message)
                .font(.system(size: 13))
                .foregroundStyle(palette.text)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            HStack(spacing: 10) {
                Button(String(localized: "Reload from Disk")) {
                    onReload()
                }
                .buttonStyle(.bordered)

                Button(String(localized: "Open with System App")) {
                    onOpenWithSystemApp()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Context Menu

    @ViewBuilder
    private var audioContextMenu: some View {
        if controller.canControlPlayback {
            Button {
                controller.togglePlayPause()
            } label: {
                Label(
                    controller.isPlaying
                        ? String(localized: "Pause")
                        : String(localized: "Play"),
                    systemImage: controller.isPlaying ? "pause.fill" : "play.fill"
                )
            }

            Button {
                controller.restart()
            } label: {
                Label(String(localized: "Restart from Beginning"), systemImage: "backward.end")
            }

            Button {
                controller.seek(by: -10)
            } label: {
                Label(String(localized: "Skip Backward 10s"), systemImage: "gobackward.10")
            }

            Button {
                controller.seek(by: 10)
            } label: {
                Label(String(localized: "Skip Forward 10s"), systemImage: "goforward.10")
            }

            Button {
                controller.toggleLoop()
            } label: {
                Label(
                    controller.isLooping
                        ? String(localized: "Disable Loop")
                        : String(localized: "Loop Playback"),
                    systemImage: "repeat"
                )
            }

            Menu(String(localized: "Playback Speed")) {
                ForEach(AudioPreviewFormatter.supportedPlaybackRates, id: \.self) { rate in
                    Button {
                        controller.setPlaybackRate(rate)
                    } label: {
                        HStack {
                            Text(AudioPreviewFormatter.formatRate(rate))
                            if abs(controller.playbackRate - rate) < 0.01 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }

            Button {
                controller.toggleMute()
            } label: {
                Label(
                    controller.isMuted ? String(localized: "Unmute") : String(localized: "Mute"),
                    systemImage: controller.isMuted ? "speaker.wave.2.fill" : "speaker.slash.fill"
                )
            }

            Divider()
        }

        Button {
            copyToPasteboard(url.path(percentEncoded: false))
        } label: {
            Label(String(localized: "Copy Path"), systemImage: "doc.on.doc")
        }

        let absPath = url.path(percentEncoded: false)
        if let relativePath, !relativePath.isEmpty, relativePath != absPath {
            Button {
                copyToPasteboard(relativePath)
            } label: {
                Label(String(localized: "Copy Relative Path"), systemImage: "doc.on.doc")
            }
        }

        Button {
            let summary = controller.metadata.copyableSummary(url: url, duration: controller.duration)
            copyToPasteboard(summary)
        } label: {
            Label(String(localized: "Copy Audio Info"), systemImage: "info.circle")
        }

        Divider()

        Button {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } label: {
            Label(String(localized: "Reveal in Finder"), systemImage: "folder")
        }

        Button(action: onOpenWithSystemApp) {
            Label(String(localized: "Open with System App"), systemImage: "arrow.up.forward.app")
        }

        Divider()

        Button(action: onReload) {
            Label(String(localized: "Reload from Disk"), systemImage: "arrow.clockwise")
        }
    }

    private func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        onCopyBanner(String(localized: "Copied"))
    }
}

// MARK: - Interactive Waveform Scrubber

private struct AudioWaveformScrubber: View {
    let peaks: [Float]
    let progress: Double
    let duration: Double
    let isLoading: Bool
    let isLoadingWaveform: Bool
    let palette: WincChromePalette
    let onBeginScrub: () -> Void
    let onScrub: (Double) -> Void
    let onEndScrub: (Double) -> Void

    @State private var hoverFraction: Double?
    @State private var isDragging = false

    private static let placeholderBarCount = 72

    private var displayedPeaks: [Float] {
        if !peaks.isEmpty {
            return peaks
        }
        // Subtle calm placeholder wave while waveform decodes or when unavailable.
        return (0..<Self.placeholderBarCount).map { idx in
            let phase = Double(idx) / Double(Self.placeholderBarCount) * Double.pi * 6.0
            return Float(0.18 + 0.10 * abs(sin(phase)))
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let height = max(proxy.size.height, 1)
            let bars = displayedPeaks
            let activeColor = palette.accent
            let unplayedColor = palette.textDim.opacity(palette.isDark ? 0.42 : 0.34)
            let hoverColor = palette.accent.opacity(0.45)

            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    let count = bars.count
                    guard count > 0 else { return }

                    let totalWidth = size.width
                    let midY = size.height / 2
                    let maxBarHeight = max(8, size.height - 16)
                    let gap: CGFloat = count > 90 ? 2.0 : 2.5
                    let barWidth = max(1.5, (totalWidth - CGFloat(count - 1) * gap) / CGFloat(count))
                    let step = barWidth + gap
                    let playedX = CGFloat(progress) * totalWidth
                    let hoverX = hoverFraction.map { CGFloat($0) * totalWidth }

                    for index in 0..<count {
                        let x = CGFloat(index) * step
                        let centerX = x + barWidth / 2
                        let barHeight = max(4, CGFloat(bars[index]) * maxBarHeight)
                        let rect = CGRect(
                            x: x,
                            y: midY - barHeight / 2,
                            width: barWidth,
                            height: barHeight
                        )
                        let path = Path(roundedRect: rect, cornerRadius: barWidth / 2)

                        let color: Color
                        if centerX <= playedX {
                            color = activeColor
                        } else if let hoverX, centerX <= hoverX {
                            color = hoverColor
                        } else {
                            color = unplayedColor
                        }
                        context.fill(path, with: .color(color))
                    }

                    // Playhead indicator line.
                    if duration > 0 {
                        let needleX = max(1, min(totalWidth - 1, playedX))
                        let needleRect = CGRect(
                            x: needleX - 1,
                            y: 4,
                            width: 2,
                            height: max(8, size.height - 8)
                        )
                        context.fill(
                            Path(roundedRect: needleRect, cornerRadius: 1),
                            with: .color(activeColor)
                        )
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(palette.frameBg.opacity(palette.isDark ? 0.55 : 0.62))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(palette.border, lineWidth: 1)
                )

                // Floating hover time pill.
                if let hoverFraction, duration > 0 {
                    let hoverSeconds = hoverFraction * duration
                    let pillX = max(28, min(width - 28, CGFloat(hoverFraction) * width))
                    Text(AudioPreviewFormatter.formatTime(hoverSeconds))
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(palette.text)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(palette.popupBg)
                        )
                        .overlay(
                            Capsule().stroke(palette.border, lineWidth: 0.75)
                        )
                        .position(x: pillX, y: 12)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    let frac = max(0, min(1, Double((location.x - 10) / max(1, width - 20))))
                    hoverFraction = frac
                case .ended:
                    hoverFraction = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0 else { return }
                        if !isDragging {
                            isDragging = true
                            onBeginScrub()
                        }
                        let frac = max(0, min(1, Double((value.location.x - 10) / max(1, width - 20))))
                        hoverFraction = frac
                        onScrub(frac)
                    }
                    .onEnded { value in
                        guard duration > 0 else { return }
                        let frac = max(0, min(1, Double((value.location.x - 10) / max(1, width - 20))))
                        isDragging = false
                        onEndScrub(frac)
                    }
            )
            .accessibilityLabel(String(localized: "Audio Timeline"))
            .accessibilityValue(AudioPreviewFormatter.formatTime(progress * duration))
            .frame(width: width, height: height)
        }
    }
}

// MARK: - Subtle Icon Button

private struct AudioControlButton: View {
    let systemName: String
    let size: CGFloat
    let active: Bool
    let palette: WincChromePalette
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size, weight: .medium))
                .foregroundStyle(active ? palette.accent : (isHovered ? palette.text : palette.textMuted))
                .frame(width: 30, height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(active ? palette.pillBg : (isHovered ? palette.hoverBg : Color.clear))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
    }
}
