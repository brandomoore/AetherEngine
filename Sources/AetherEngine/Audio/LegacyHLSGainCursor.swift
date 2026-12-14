import AVFoundation

/// Reads the selected soundtrack alongside the native clock. Only the gain
/// worker owns this cursor; no demuxing, decoding or network I/O on the UI actor.
final class LegacyHLSGainCursor {
    let media: LegacyHLSGainMedia
    let item: AVPlayerItem
    let rate: Int
    let layout: AudioChannelLayoutTag
    var audioName: String?
    var language: String?
    let origin: Double
    var epoch: Int?
    var nextTime: Double?
    var demux: Demuxer?
    var decoder: AudioDecoder?
    var index: Int32 = -1
    var selected: LegacyHLSGainMedia.Payload?
    var offset = 0.0
    var axis: (playlist: URL, discontinuity: Int, offset: Double)?
    private var retryAfter: ContinuousClock.Instant?

    init(media: LegacyHLSGainMedia, item: AVPlayerItem, rate: Int, layout: AudioChannelLayoutTag,
         origin: Double = 0) {
        self.media = media
        self.item = item
        self.rate = rate
        self.layout = layout
        self.origin = origin
        media.beginReading()
    }

    deinit { media.endReading() }

    @MainActor static func output(media: LegacyHLSGainMedia, player: AVPlayer, item: AVPlayerItem,
        rate: Int, layout: AudioChannelLayoutTag, amplitude: Float, origin: Double = 0,
        changed: @escaping @MainActor () -> Void, failed: @escaping @MainActor (String) -> Void) -> StreamingVideoGain {
        let cursor = LegacyHLSGainCursor(media: media, item: item, rate: rate, layout: layout, origin: origin)
        media.followRenditions(of: item)
        return StreamingVideoGain(player: player, item: item, source: RemuxGainSamples(read: cursor.read),
            sampleRate: Double(rate), amplitude: amplitude, changed: changed, failed: failed) {
            if let group = try await item.asset.loadMediaSelectionGroup(for: .audible),
               let option = item.currentMediaSelection.selectedMediaOption(in: group) {
                cursor.audioName = await RemoteHLSMediaSelection.playlistName(of: option) ?? option.displayName
                cursor.language = option.extendedLanguageTag ?? option.locale?.language.languageCode?.identifier
            }
        }
    }

    private func open(_ source: LegacyHLSGainMedia.Payload) throws -> Demuxer {
        let reader = DataIOReader(parts: [source.initialization, source.bytes].compactMap { $0 })
        let opened = Demuxer()
        try opened.open(reader: reader, formatHint: source.initialization == nil ? nil : "mp4",
                        ignoreFragmentEditList: source.initialization != nil)
        return opened
    }

    func read(at time: Double, epoch: Int) throws -> [StreamingGainPacket] {
        if self.epoch != epoch {
            self.epoch = epoch; nextTime = nil; demux = nil; decoder = nil; selected = nil; axis = nil
            retryAfter = nil
        }
        if let retryAfter, ContinuousClock.now < retryAfter { return [] }
        do {
            return try next(at: time)
        } catch is URLError {
            if retryAfter == nil {
                EngineLog.emit("[VideoGain] Fragment unavailable; retaining native audio until recovery", category: .engine)
            }
            retryAfter = .now + .seconds(1)
            return []
        }
    }

    private func next(at time: Double) throws -> [StreamingGainPacket] {
        if demux == nil {
            let target = max(time, nextTime ?? time)
            let clock = item.currentTime().seconds
            let date = item.currentDate().flatMap { clock.isFinite ? $0.addingTimeInterval(target - clock) : nil }
            let seekableStart = item.seekableTimeRanges.first.map { $0.timeRangeValue.start.seconds - origin }
            guard let source = try media.payload(at: target - origin, date: date, audioName: audioName,
                                                 seekableStart: seekableStart) else { return [] }
            let opened = try open(source)
            let tracks = opened.audioTrackInfos()
            let named = tracks.filter { audioName != nil && $0.sourceTitle == audioName }
            let matching = tracks.count == 1 ? tracks : named.count == 1 ? named :
                tracks.filter { track in language.map { AetherEngine.languageMatches(track.language, $0) } == true }
            guard matching.count == 1, let track = matching.first,
                  let id = Int32(exactly: track.id), let stream = opened.stream(at: id) else {
                throw RemuxGainSamples.Failure.audioStream
            }
            let slot = date.flatMap { d in source.fragment.date.map { target - d.timeIntervalSince($0) } }
                ?? source.fragment.start + origin
            if axis?.playlist != source.playlist || axis?.discontinuity != source.fragment.discontinuity {
                // Native HLS aligns renditions on the raw presentation timestamp
                // of the opening picture, not the movie edit list's rounded time.
                let runStart = item.loadedTimeRanges.map(\.timeRangeValue).first {
                    $0.start.seconds <= time + 0.001 && $0.end.seconds >= time
                }?.start.seconds ?? slot
                let anchorTime = axis == nil ? max(origin, runStart) : slot
                let anchorDate = date?.addingTimeInterval(anchorTime - target)
                var anchor = try media.payload(at: anchorTime - origin + 0.000001, date: anchorDate,
                                               audioName: nil, picture: true, seekableStart: seekableStart)
                if anchor == nil, !item.tracks.contains(where: { $0.assetTrack?.mediaType == .video }) {
                    anchor = try media.payload(at: anchorTime - origin + 0.000001, date: anchorDate,
                                               audioName: audioName, seekableStart: seekableStart)
                }
                guard let anchor else { return [] }
                let first = anchor.fragment.id == source.fragment.id ? opened : try open(anchor)
                guard let ref = first.stream(at: first.videoStreamIndex >= 0 ? first.videoStreamIndex : first.audioStreamIndex) else {
                    throw RemuxGainSamples.Failure.timestamp
                }
                let raw = SourceTimestampBounds.cmTime(ticks: ref.pointee.start_time, timeBase: ref.pointee.time_base)
                let packed = PackedAudioID3.transportStreamTimestamp90k(in: anchor.bytes)
                guard raw.isNumeric || packed != nil else { throw RemuxGainSamples.Failure.timestamp }
                let anchorSlot = anchorDate.flatMap { d in anchor.fragment.date.map { anchorTime - d.timeIntervalSince($0) } }
                    ?? anchor.fragment.start + origin
                axis = (source.playlist, source.fragment.discontinuity, anchorSlot - (packed.map { Double($0) / 90_000 } ?? raw.seconds))
            }
            guard let axis else { return [] }
            if decoder == nil || selected?.initialization != source.initialization
                || selected?.playlist != source.playlist || selected?.fragment.discontinuity != source.fragment.discontinuity {
                let fresh = AudioDecoder()
                fresh.nativeGainLayout = layout
                try fresh.open(stream: stream)
                guard fresh.sampleRate == rate, fresh.channels == layout & 0xffff else { throw RemuxGainSamples.Failure.format }
                decoder = fresh
            }
            opened.discardAllStreamsExcept([id])
            retryAfter = nil
            index = id; demux = opened; offset = axis.offset; selected = source
            if let packed = PackedAudioID3.transportStreamTimestamp90k(in: source.bytes) {
                let raw = SourceTimestampBounds.cmTime(ticks: stream.pointee.start_time, timeBase: stream.pointee.time_base)
                offset += Double(packed) / 90_000 - (raw.isNumeric ? raw.seconds : 0)
            }
            nextTime = slot + source.fragment.duration + 0.000001
        }
        guard let demux, let decoder else { return [] }
        return try RemuxGainSamples.decode(demux, decoder, index: index, rate: rate, layout: layout, offset: offset,
            time: time, ended: { self.demux = nil })
    }
}
