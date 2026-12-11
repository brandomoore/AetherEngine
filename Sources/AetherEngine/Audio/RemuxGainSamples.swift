import AVFoundation
import AetherLibavcodec
import os

/// A serial decoding worker keeps disk and network reads off the renderer's handoff deadline.
final class RemuxGainSamples: StreamingGainSamples, @unchecked Sendable {
    let itemOutput: AVPlayerItemOutput? = nil
    private let worker = DispatchQueue(label: "AetherEngine.remux-gain", qos: .userInitiated)
    private let read: (Double, Int) throws -> [StreamingGainPacket]
    private struct Delivery {
        var epoch = 0
        var reading = false
        var packets = ArraySlice<StreamingGainPacket>()
        var failure: Error?
    }
    private let delivery = OSAllocatedUnfairLock(initialState: Delivery())

    enum Timeline {
        case onDemand(AVPlayerItem, planOrigin: Double)
        case live(itemOffset: Double)
    }

    init(session: HLSVideoEngine, timeline: Timeline, sampleRate: Int, layout: AudioChannelLayoutTag) {
        read = Cursor(session: session, timeline: timeline, rate: sampleRate, layout: layout).read
    }

    init(read: @escaping (Double, Int) throws -> [StreamingGainPacket]) {
        self.read = read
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
                let result = Result { try read(itemSeconds, epoch) }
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
        let timeline: Timeline
        let rate: Int
        let layout: AudioChannelLayoutTag
        var generation: Int?
        var demux: Demuxer?
        var decoder: AudioDecoder?
        var nextPlanTime: Double?
        var initData: Data?
        var itemOffset: Double = 0
        var placed: (carried: Double, shift: Double)?

        init(session: HLSVideoEngine, timeline: Timeline, rate: Int, layout: AudioChannelLayoutTag) {
            self.session = session
            self.timeline = timeline
            self.rate = rate
            self.layout = layout
        }

        func read(at time: Double, epoch: Int) throws -> [StreamingGainPacket] {
            if generation != epoch {
                demux = nil; decoder = nil; nextPlanTime = nil; initData = nil; placed = nil
                generation = epoch
            }
            if demux == nil {
                var anchor: (identity: String, reader: Demuxer)?
                let target: Double
                switch timeline {
                case .live(let offset):
                    target = nextPlanTime ?? max(0, time + offset)
                    itemOffset = -offset
                case .onDemand(let item, let origin):
                    if placed == nil {
                        // AVPlayer can discard the old buffered run on a seek. Its
                        // new run places the opening picture at the loaded range start.
                        guard let start = item.loadedTimeRanges.map(\.timeRangeValue).first(where: {
                            $0.start.seconds <= time + 1 / Double(rate) && $0.end.seconds > time
                        })?.start.seconds,
                              let first = session.scrubThumbnailSource(atSeconds: max(0, start + 0.000001)),
                              abs(first.startSeconds - start) < HLSVideoEngine.axisRepublishEpsilonSeconds,
                              let offset = first.carriedOffset, let reader = first.makeReader() else { return [] }
                        let opened = Demuxer()
                        try opened.open(reader: reader, formatHint: "mp4")
                        guard let video = opened.stream(at: opened.videoStreamIndex) else { throw Failure.timestamp }
                        let pts = SourceTimestampBounds.cmTime(ticks: video.pointee.start_time, timeBase: video.pointee.time_base)
                        guard pts.isNumeric else { throw Failure.timestamp }
                        placed = (offset, pts.seconds + offset - start)
                        anchor = (first.identity, opened)
                    }
                    guard let placed else { return [] }
                    target = nextPlanTime ?? max(0, time + placed.shift - origin)
                    itemOffset = placed.carried - placed.shift
                }
                guard let source = session.scrubThumbnailSource(atSeconds: target) else { return [] }
                if let placed, source.carriedOffset != placed.carried {
                    // This fragment was recut under another normalization. Wait
                    // for the new run instead of stamping it with the old shift.
                    self.placed = nil; nextPlanTime = nil; decoder = nil
                    return []
                }
                let opened: Demuxer
                if let anchor, anchor.identity == source.identity {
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
                nextPlanTime = source.startSeconds + source.durationSeconds + 0.000001
            }
            guard let demux, let decoder else { return [] }
            return try RemuxGainSamples.decode(demux, decoder, index: demux.audioStreamIndex, rate: rate, layout: layout,
                offset: itemOffset, time: time, ended: { self.demux = nil })
        }
    }

    enum Failure: String, Error { case audioStream, format, timestamp }

    static func decode(_ demux: Demuxer, _ decoder: AudioDecoder, index: Int32, rate: Int, layout: AudioChannelLayoutTag,
                       offset: Double, time: Double, ended: () -> Void) throws -> [StreamingGainPacket] {
        var packets: [StreamingGainPacket] = []
        var frames = 0
        // Bound even the scan of expired packets at a seek into a long GOP.
        for _ in 0..<64 {
            guard let packet = try demux.readPacket() else { ended(); break }
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            defer { trackedPacketFree(&owned) }
            guard packet.pointee.stream_index == index else { continue }
            for pcm in decoder.decode(packet: packet) {
                let start = pcm.presentationTimeStamp.seconds + offset
                guard let tick = SourceTimestampBounds.roundedTicks(start * Double(rate)) else { throw Failure.timestamp }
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
}
