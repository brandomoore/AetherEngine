import AVFoundation
import AetherLibavcodec
import os

/// Read only the muxer's sealed, selected audio. Opening a fragment can fault in disk
/// pages; it must not block the deadline that hands sound back to AVPlayer.
final class RemuxGainSamples: StreamingGainSamples, @unchecked Sendable {
    let itemOutput: AVPlayerItemOutput? = nil
    private let worker = DispatchQueue(label: "AetherEngine.remux-gain", qos: .userInitiated)
    private let cursor: Cursor
    private struct Delivery {
        var epoch = 0
        var reading = false
        var packets = ArraySlice<StreamingGainPacket>()
        var failure: Error?
    }
    private let delivery = OSAllocatedUnfairLock(initialState: Delivery())

    init(session: HLSVideoEngine, axis: AtomicPresentationAxisMap, planOrigin: Double, vodItem: AVPlayerItem?,
         sampleRate: Int, layout: AudioChannelLayoutTag) {
        cursor = Cursor(session: session, axis: axis, planOrigin: planOrigin, vodItem: vodItem, rate: sampleRate, layout: layout)
    }

    func reset() {
        delivery.withLock { $0 = Delivery(epoch: $0.epoch &+ 1) }
    }

    func next(at itemSeconds: Double) throws -> StreamingGainPacket? {
        try delivery.withLock { state in
            if let error = state.failure { throw error }
            if let packet = state.packets.popFirst() { return packet }
            guard !state.reading else { return nil }
            state.reading = true
            let epoch = state.epoch
            worker.async { [weak self] in
                guard let self, delivery.withLock({ $0.epoch == epoch }) else { return }
                let result = Result { try cursor.read(at: itemSeconds, epoch: epoch) }
                delivery.withLock { state in
                    guard state.epoch == epoch else { return }
                    state.reading = false
                    switch result {
                    case .success(let packets): state.packets = packets[...]
                    case .failure(let error): state.failure = error
                    }
                }
            }
            return nil
        }
    }

    private final class Cursor {
        let session: HLSVideoEngine
        let axis: AtomicPresentationAxisMap
        let planOrigin: Double
        let vodItem: AVPlayerItem?
        let rate: Int
        let layout: AudioChannelLayoutTag
        var generation: Int?
        var demux: Demuxer?
        var decoder: AudioDecoder?
        var nextPlanTime: Double?
        var initData: Data?
        var carried: Double = 0
        var placed: (carried: Double, shift: Double)?

        init(session: HLSVideoEngine, axis: AtomicPresentationAxisMap, planOrigin: Double, vodItem: AVPlayerItem?,
             rate: Int, layout: AudioChannelLayoutTag) {
            self.session = session
            self.axis = axis
            self.planOrigin = planOrigin
            self.vodItem = vodItem
            self.rate = rate
            self.layout = layout
        }

        func read(at time: Double, epoch: Int) throws -> [StreamingGainPacket] {
            if generation != epoch {
                demux = nil; decoder = nil; nextPlanTime = nil; initData = nil; placed = nil
                generation = epoch
            }
            let mapping = axis.get()
            if demux == nil {
                var anchor: (index: Int, reader: Demuxer)?
                if nextPlanTime == nil, let vodItem {
                    // A cold seek starts a new buffered run. AVPlayer puts its first
                    // picture at the run's item start, not at the old run's origin.
                    guard let range = vodItem.loadedTimeRanges.map(\.timeRangeValue).first(where: {
                        $0.start.seconds <= time + 1 / Double(rate) && $0.end.seconds > time
                    }) else { return [] }
                    let start = range.start.seconds
                    if let first = session.scrubThumbnailSource(atSeconds: max(0, start + 0.000001)),
                       abs(first.startSeconds - start) < 0.001, let offset = first.carriedOffset,
                       let reader = first.makeReader() {
                        let opened = Demuxer()
                        try opened.open(reader: reader, formatHint: "mp4")
                        if let video = opened.stream(at: opened.videoStreamIndex) {
                            let pts = SourceTimestampBounds.cmTime(ticks: video.pointee.start_time, timeBase: video.pointee.time_base)
                            if pts.isNumeric {
                                placed = (offset, pts.seconds + offset - start)
                                anchor = (first.segmentIndex, opened)
                            }
                        }
                    }
                }
                guard let sourceNow = placed.map({ time + $0.shift }) ?? mapping.sourceSeconds(forItemSeconds: time) else { return [] }
                let target = nextPlanTime ?? max(0, sourceNow - planOrigin)
                guard let source = session.scrubThumbnailSource(atSeconds: target),
                      source.startSeconds + source.durationSeconds > target,
                      let offset = source.carriedOffset else { return [] }
                let opened: Demuxer
                if let anchor, anchor.index == source.segmentIndex {
                    opened = anchor.reader
                } else {
                    guard let reader = source.makeReader() else { return [] }
                    opened = Demuxer()
                    try opened.open(reader: reader, formatHint: "mp4")
                }
                let index = opened.audioStreamIndex
                guard index >= 0, let stream = opened.stream(at: index),
                      opened.audioTrackInfos().count == 1 else { throw Failure.audioStream }
                opened.discardAllStreamsExcept([index])
                if initData != source.initData || decoder == nil {
                    let fresh = AudioDecoder()
                    fresh.nativeGainLayout = layout
                    try fresh.open(stream: stream)
                    guard fresh.sampleRate == rate,
                          fresh.channels == (layout & 0xffff) else { throw Failure.format }
                    decoder = fresh
                    initData = source.initData
                }
                demux = opened
                carried = offset
                nextPlanTime = source.startSeconds + source.durationSeconds + 0.000001
            }
            guard let demux, let decoder else { return [] }
            var packets: [StreamingGainPacket] = []
            var frames = 0
            // Bound even the scan of expired packets at a seek into a long GOP.
            for _ in 0..<64 {
                guard let packet = try demux.readPacket() else {
                    self.demux = nil
                    break
                }
                var owned: UnsafeMutablePointer<AVPacket>? = packet
                defer { trackedPacketFree(&owned) }
                guard packet.pointee.stream_index == demux.audioStreamIndex else { continue }
                for pcm in decoder.decode(packet: packet) {
                    let raw = pcm.presentationTimeStamp.seconds
                    let sourcePTS = raw + carried
                    let itemPTS = placed.flatMap { $0.carried == carried ? sourcePTS - $0.shift : nil }
                        ?? mapping.itemSeconds(forSourceSeconds: sourcePTS)
                    guard raw.isFinite, let start = itemPTS,
                          let tick = SourceTimestampBounds.roundedTicks(start * Double(rate)) else { throw Failure.timestamp }
                    guard let format = pcm.formatDescription,
                          let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                          asbd.mSampleRate == Double(rate),
                          asbd.mChannelsPerFrame == (layout & 0xffff) else {
                        throw Failure.format
                    }
                    guard start + Double(pcm.numSamples) / Double(rate) > time else { continue }
                    let pts = CMTime(value: tick, timescale: Int32(rate))
                    packets.append(StreamingGainPacket(start: pts.seconds, count: pcm.numSamples, restarted: false) {
                        skip, level, gain, consume in
                        let input = AudioDelayBuffer.trim(pcm, format: format, bytesPerFrame: Int(asbd.mBytesPerFrame),
                                                          skipping: skip, startPTS: pts)
                        guard let input, let boosted = gain.copyForOutput(input, amplitude: level) else { return false }
                        consume(boosted)
                        return true
                    })
                    frames += pcm.numSamples
                }
                if frames >= rate / 6 { break }
            }
            return packets
        }
        enum Failure: String, Error { case audioStream, format, timestamp }
    }
}
