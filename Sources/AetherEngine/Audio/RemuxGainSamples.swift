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

    init(session: HLSVideoEngine, axis: AtomicPresentationAxisMap, sampleRate: Int, layout: AudioChannelLayoutTag) {
        cursor = Cursor(session: session, axis: axis, rate: sampleRate, layout: layout)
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
        let rate: Int
        let layout: AudioChannelLayoutTag
        var generation: Int?
        var demux: Demuxer?
        var decoder: AudioDecoder?
        var nextPlanTime: Double?
        var initData: Data?
        var carried: Double = 0

        init(session: HLSVideoEngine, axis: AtomicPresentationAxisMap, rate: Int, layout: AudioChannelLayoutTag) {
            self.session = session
            self.axis = axis
            self.rate = rate
            self.layout = layout
        }

        func read(at time: Double, epoch: Int) throws -> [StreamingGainPacket] {
            if generation != epoch {
                demux = nil; decoder = nil; nextPlanTime = nil; initData = nil
                generation = epoch
            }
            let mapping = axis.get()
            guard let sourceNow = mapping.sourceSeconds(forItemSeconds: time) else { return [] }
            if demux == nil {
                let target = nextPlanTime ?? max(0, sourceNow - session.firstKeyframeSeconds)
                guard let source = session.scrubThumbnailSource(atSeconds: target),
                      source.startSeconds + source.durationSeconds > target,
                      let offset = source.carriedOffset, let reader = source.makeReader() else { return [] }
                let opened = Demuxer()
                try opened.open(reader: reader, formatHint: "mp4")
                let index = opened.audioStreamIndex
                guard index >= 0, let stream = opened.stream(at: index),
                      opened.audioTrackInfos().count == 1 else { throw Failure.unrepresentable }
                opened.discardAllStreamsExcept([index])
                if initData != source.initData || decoder == nil {
                    let fresh = AudioDecoder()
                    fresh.nativeGainLayout = layout
                    try fresh.open(stream: stream)
                    guard fresh.sampleRate == rate,
                          fresh.channels == (layout & 0xffff) else { throw Failure.unrepresentable }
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
                    guard raw.isFinite, let start = mapping.itemSeconds(forSourceSeconds: raw + carried),
                          let format = pcm.formatDescription,
                          let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                          asbd.mSampleRate == Double(rate),
                          asbd.mChannelsPerFrame == (layout & 0xffff) else {
                        throw Failure.unrepresentable
                    }
                    guard start + Double(pcm.numSamples) / Double(rate) > time else { continue }
                    let shifted = AudioOutput.retimed(pcm, by: CMTime(seconds: start - raw, preferredTimescale: Int32(rate)))
                    guard abs(shifted.presentationTimeStamp.seconds - start) < 1 / Double(rate) else {
                        throw Failure.unrepresentable
                    }
                    packets.append(StreamingGainPacket(start: start, count: pcm.numSamples, restarted: false) {
                        skip, level, gain, renderer in
                        var trimmed: CMSampleBuffer?
                        if skip > 0 {
                            guard CMSampleBufferCopySampleBufferForRange(allocator: kCFAllocatorDefault,
                                sampleBuffer: shifted, sampleRange: CFRange(location: skip, length: shifted.numSamples - skip),
                                sampleBufferOut: &trimmed) == noErr else { return false }
                        }
                        guard let boosted = gain.copyForOutput(trimmed ?? shifted, amplitude: level) else { return false }
                        renderer.enqueue(boosted)
                        return true
                    })
                    frames += pcm.numSamples
                }
                if frames >= rate / 6 { break }
            }
            return packets
        }
        enum Failure: Error { case unrepresentable }
    }
}
