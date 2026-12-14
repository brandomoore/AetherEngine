import AVFoundation

/// A subtitle wrapper is a one-segment HLS playlist pointing to a progressive
/// movie. AVAssetReader refuses remote URLs; range-read the original container
/// on the audio worker rather than downloading a movie as one HLS fragment.
final class LegacyProgressiveGainCursor {
    private let url: URL
    private let rate: Int
    private let layout: AudioChannelLayoutTag
    private var selectedName: String?
    private var language: String?
    private var epoch: Int?
    private var demux: Demuxer?
    private var decoder: AudioDecoder?
    private var index: Int32 = -1
    private var offset = 0.0
    private var ended = false

    private init(url: URL, rate: Int, layout: AudioChannelLayoutTag) {
        self.url = url
        self.rate = rate
        self.layout = layout
    }

    @MainActor static func output(original: AVURLAsset, player: AVPlayer, item: AVPlayerItem,
        format: AVAudioFormat, layout: AudioChannelLayoutTag, amplitude: Float, changed: @escaping @MainActor () -> Void,
        failed: @escaping @MainActor (String) -> Void) -> StreamingVideoGain {
        let cursor = LegacyProgressiveGainCursor(url: original.url, rate: Int(format.sampleRate), layout: layout)
        return StreamingVideoGain(player: player, item: item, source: RemuxGainSamples(read: cursor.read),
            sampleRate: format.sampleRate, amplitude: amplitude, changed: changed, failed: failed) {
            guard try await !original.load(.hasProtectedContent) else { throw RemuxGainSamples.Failure.audioStream }
            if let group = try await item.asset.loadMediaSelectionGroup(for: .audible),
               let selected = item.currentMediaSelection.selectedMediaOption(in: group) {
                cursor.language = selected.extendedLanguageTag ?? selected.locale?.language.languageCode?.identifier
                if let title = selected.commonMetadata.first(where: { $0.commonKey == .commonKeyTitle }) {
                    cursor.selectedName = try await title.load(.stringValue)
                }
            }
        }
    }

    func read(at time: Double, epoch: Int) throws -> [StreamingGainPacket] {
        if self.epoch != epoch {
            let opened: Demuxer
            if let demux { opened = demux }
            else {
                opened = Demuxer()
                var profile = DemuxerOpenProfile.stillExtraction.withReaderLabel("volume-gain")
                profile.boundedInitialFetch = Int64(profile.avioChunkSize)
                try opened.open(url: url, profile: profile)
            }
            let tracks = opened.audioTrackInfos()
            let named = tracks.filter { selectedName != nil && $0.sourceTitle == selectedName }
            let matches = tracks.count == 1 ? tracks : named.count == 1 ? named :
                tracks.filter { track in language.map { AetherEngine.languageMatches(track.language, $0) } == true }
            guard matches.count == 1, let track = matches.first, let index = Int32(exactly: track.id),
                  let stream = opened.stream(at: index) else { throw RemuxGainSamples.Failure.audioStream }
            opened.discardAllStreamsExcept([index])
            offset = -opened.resolvedSourceStartOrigin
            if self.demux != nil || time > 0.25 {
                guard opened.seekBounded(to: max(0, time - offset), anchorStreamIndex: index,
                                         timeout: 3, atOrBefore: true) else { throw RemuxGainSamples.Failure.timestamp }
            }
            let decoder = AudioDecoder()
            decoder.nativeGainLayout = layout
            try decoder.open(stream: stream)
            guard decoder.sampleRate == rate, decoder.channels == (layout & 0xffff) else {
                throw RemuxGainSamples.Failure.format
            }
            self.demux = opened; self.decoder = decoder; self.index = index
            self.epoch = epoch
            ended = false
        }
        guard !ended, let demux, let decoder else { return [] }
        return try RemuxGainSamples.decode(demux, decoder, index: index, rate: rate, layout: layout,
            offset: offset, time: time, ended: { self.ended = true })
    }
}
