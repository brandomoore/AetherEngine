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
        case onDemand(AVPlayerItem, planOrigin: Double, axis: AtomicPresentationAxisMap)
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
        var partial: (identity: String, consumed: Int, inspected: Int)?
        var rejectedAnchor: (identity: String, bytes: Int, start: Double)?

        init(session: HLSVideoEngine, timeline: Timeline, rate: Int, layout: AudioChannelLayoutTag) {
            self.session = session
            self.timeline = timeline
            self.rate = rate
            self.layout = layout
        }

        private func resetRun() {
            demux = nil; decoder = nil; nextPlanTime = nil; initData = nil; placed = nil; partial = nil
            rejectedAnchor = nil
        }

        private func open(_ source: HLSVideoEngine.ScrubThumbnailSource, from start: Int) throws
            -> (reader: Demuxer, end: Int)? {
            guard source.byteCount > start,
                  let bytes = try? Data(contentsOf: source.segmentURL, options: .alwaysMapped) else { return nil }
            var end = bytes.count
            if source.growing {
                // A staging write can end inside either box. Only hand FFmpeg complete
                // moof/mdat pairs; default_base_moof makes each new range self-contained.
                var cursor = start
                end = start
                while let box = FragmentedMP4RandomAccess.boxHeader(
                    bytes, at: cursor, available: Int64(bytes.count - cursor)
                ), box.size > 0, box.size <= Int64(bytes.count - cursor) {
                    cursor += Int(box.size)
                    if box.type == "mdat" { end = cursor }
                }
            }
            guard end > start else {
                partial?.inspected = bytes.count
                return nil
            }
            let opened = Demuxer()
            try opened.open(reader: DataIOReader(parts: [source.initData, bytes[start..<end]]), formatHint: "mp4")
            return (opened, end)
        }

        func read(at time: Double, epoch: Int) throws -> [StreamingGainPacket] {
            if generation != epoch {
                resetRun()
                generation = epoch
            }
            if demux == nil {
                var anchor: (source: HLSVideoEngine.ScrubThumbnailSource, reader: Demuxer, end: Int)?
                var mappedShift: Double?
                let target: Double
                switch timeline {
                case .live(let offset):
                    target = nextPlanTime ?? max(0, time + offset)
                    itemOffset = -offset
                case .onDemand(let item, let origin, let axis):
                    if placed == nil {
                        // AVPlayer reports the intersection of the buffered tracks. A late
                        // first audio packet must not move the picture or look like a seek.
                        guard let start = item.loadedTimeRanges.map(\.timeRangeValue).first(where: {
                            $0.start.seconds <= time + 1 / Double(rate) && $0.end.seconds > time
                        })?.start.seconds else { return [] }
                        // The item can round the loaded start down by a media tick. Look
                        // inside the same tolerance pictureStart validates, but measure
                        // placement against the original, unmodified range.
                        let lookup = max(0, start + HLSVideoEngine.axisRepublishEpsilonSeconds)
                        guard let first = session.gainSegmentSource(atSeconds: lookup) else {
                            // AVPlayer can retain a run long after its opening file rolls out
                            // of the cache. Use the measured epoch at the playhead, not the
                            // producer's latest shift or a transient seek landing.
                            guard !session.hasPlacementAwaitingMeasurement,
                                  let shift = axis.get().shiftSeconds(atItemSeconds: time), shift.isFinite else { return [] }
                            target = max(0, time + shift - origin)
                            mappedShift = shift
                            break
                        }
                        guard let offset = first.carriedOffset else { return [] }
                        // A seek can temporarily report its target as the loaded start. Don't
                        // probe the same bytes again until the range or the fragment changes.
                        if let rejectedAnchor, rejectedAnchor.identity == first.identity,
                           rejectedAnchor.bytes == first.byteCount, rejectedAnchor.start == start { return [] }
                        guard let opened = try open(first, from: 0) else { return [] }
                        guard let video = opened.reader.stream(at: opened.reader.videoStreamIndex) else { throw Failure.timestamp }
                        let pts = SourceTimestampBounds.cmTime(ticks: video.pointee.start_time, timeBase: video.pointee.time_base)
                        guard pts.isNumeric else {
                            if first.growing { return [] }
                            throw Failure.timestamp
                        }
                        let audio = opened.reader.stream(at: opened.reader.audioStreamIndex)
                        let lead = audio.map {
                            MP4SegmentMuxer.heldStartOffsetSeconds(
                                videoStartPts: video.pointee.start_time, videoTimeBase: video.pointee.time_base,
                                audioStartPts: $0.pointee.start_time, audioTimeBase: $0.pointee.time_base)
                        } ?? 0
                        guard let pictureStart = RemuxGainSamples.pictureStart(
                            advertised: first.startSeconds, loaded: start, audioLeadIn: lead
                        ) else {
                            rejectedAnchor = (first.identity, first.byteCount, start)
                            return []
                        }
                        rejectedAnchor = nil
                        placed = (offset, pts.seconds + offset - pictureStart)
                        anchor = (first, opened.reader, opened.end)
                    }
                    guard let placed else { return [] }
                    target = nextPlanTime ?? max(0, time + placed.shift - origin)
                    itemOffset = placed.carried - placed.shift
                }
                guard let source = session.gainSegmentSource(atSeconds: target) else { return [] }
                if let mappedShift {
                    guard let carried = source.carriedOffset, carried.isFinite else { return [] }
                    placed = (carried, mappedShift)
                    itemOffset = carried - mappedShift
                }
                if let placed, source.carriedOffset != placed.carried {
                    resetRun()
                    return []
                }
                if let partial {
                    guard partial.identity == source.identity, source.byteCount >= partial.consumed else {
                        resetRun()
                        return []
                    }
                    if source.growing, source.byteCount <= partial.inspected { return [] }
                }
                if let anchor, anchor.source.segmentIndex == source.segmentIndex,
                   anchor.source.identity != source.identity {
                    resetRun()
                    return []
                }
                let next = source.startSeconds + source.durationSeconds + 0.000001
                let opened: Demuxer, end: Int
                if let anchor, anchor.source.identity == source.identity {
                    (opened, end) = (anchor.reader, anchor.end)
                } else {
                    let start = partial?.consumed ?? 0
                    if !source.growing, start == source.byteCount {
                        partial = nil
                        nextPlanTime = next
                        return []
                    }
                    guard let range = try open(source, from: start) else { return [] }
                    (opened, end) = range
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
                if source.growing || end < source.byteCount {
                    partial = (source.identity, end, end)
                    nextPlanTime = source.startSeconds
                } else {
                    partial = nil
                    nextPlanTime = next
                }
            }
            guard let demux, let decoder else { return [] }
            if let partial, let nextPlanTime,
               session.gainSegmentSource(atSeconds: nextPlanTime)?.identity != partial.identity {
                resetRun()
                return []
            }
            return try RemuxGainSamples.decode(demux, decoder, index: demux.audioStreamIndex, rate: rate, layout: layout,
                offset: itemOffset, time: time, ended: { self.demux = nil })
        }
    }

    enum Failure: String, Error { case audioStream, format, timestamp }

    static func pictureStart(advertised: Double, loaded: Double, audioLeadIn: Double) -> Double? {
        let epsilon = HLSVideoEngine.axisRepublishEpsilonSeconds
        if abs(loaded - advertised) < epsilon { return loaded }
        let picture = loaded - audioLeadIn
        return abs(picture - advertised) < epsilon ? picture : nil
    }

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
