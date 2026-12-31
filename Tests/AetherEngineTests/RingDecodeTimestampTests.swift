import CoreMedia
import Foundation
import Testing
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import AetherEngine

/// Live playback runs from the DVR ring. A packet that came back with DTS equal to PTS released every
/// H.264 caption group at once, in decode order, so B-frame channels showed scrambled CEA-608 text.
@Suite("DVR ring keeps decode timestamps")
struct RingDecodeTimestampTests {

    private final class CaptionDecoder: VideoDecodingPipeline, @unchecked Sendable {
        private var reorder = HardwareVideoDecoder.H264A53ReorderBuffer()
        private(set) var shown: [Double] = []
        private(set) var ticks: [[Int64]] = []
        var onFrame: DecodedFrameHandler?
        var onFirstHDR10PlusDetected: (@Sendable () -> Void)?
        var onA53Captions: (@Sendable ([CCDataParser.CCTriplet], Double) -> Void)?
        var onDecodedFormat: (@Sendable (DecodedVideoFormat) -> Void)?
        var skipUntilPTS: CMTime?
        var feedEpoch: UInt64 { 0 }
        func open(stream: UnsafeMutablePointer<AVStream>, onFrame: @escaping DecodedFrameHandler) throws {}
        func decode(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64?) {
            let pts = packet.pointee.pts, dts = packet.pointee.dts
            ticks.append([pts, dts])
            shown += reorder.insert(pts: Double(pts), triplets: [], dts: Double(dts)).map(\.pts)
        }
        func flush() {}
        func close() {}
        func finish() { shown += reorder.drainAll().map(\.pts) }
    }

    private func replay(_ packets: [(pts: Double, dts: Double?)]) throws -> CaptionDecoder {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("ring-dts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let ring = try PacketRingBuffer(windowSeconds: 60, scratch: scratch)
        defer { ring.close() }
        for (index, packet) in packets.enumerated() {
            try ring.append(pts: packet.pts, dts: packet.dts, isKeyframe: index == 0, isVideo: true,
                            bytes: Data([UInt8(index)]))
        }
        let decoder = CaptionDecoder()
        for seq in packets.indices {
            _ = SoftwarePlaybackHost.feedRingPacket(
                try #require(ring.packet(atSeq: seq)),
                videoDecoder: decoder, audioDecoder: nil, audioOutput: nil,
                videoStreamIndex: 0, audioStreamIndex: 1,
                videoTimeBaseSeconds: 1, audioTimeBaseSeconds: 1,
                audioTapSink: nil, audioEpoch: 0, noteDecodeGeneration: {})
        }
        return decoder
    }

    @Test("captions from a B-pyramid stream come out of the ring in presentation order")
    func captionsFollowPresentationOrder() throws {
        let decodeOrder: [Double] = [1, 5, 3, 2, 4, 9, 7, 6, 8, 13, 11, 10, 12, 14]
        let decoder = try replay(decodeOrder.enumerated().map { (pts: $1 + 10, dts: Double($0) + 8) })
        decoder.finish()
        #expect(decoder.shown == decodeOrder.sorted().map { $0 + 10 })
        #expect(decoder.ticks.map { $0[1] } == decodeOrder.indices.map { Int64($0) + 8 })
    }

    @Test("a packet without a decode timestamp falls back to its presentation timestamp")
    func missingDecodeTimestamp() throws {
        #expect(try replay([(pts: 3, dts: nil)]).ticks == [[3, 3]])
    }
}
