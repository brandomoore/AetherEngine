import Foundation
import Testing
import AetherLibavcodec
@testable import AetherEngine

/// Seeking a Blu-ray title by its clips' EP maps (`CLPIParser`, `DiscSeekTable`) instead of searching
/// by timestamp, which cannot tell apart clips that run their clocks over the same range.
@Suite("Blu-ray EP-map seek", .offCooperativePool)
struct BluRayEPMapSeekTests {

    // MARK: - Fixtures

    private static func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
    private static func be32(_ v: Int) -> [UInt8] {
        [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
    }

    /// A CLPI whose EP map holds `streams`, each a PID and its entries. Entries are encoded one coarse
    /// entry per fine entry, so `pts45k` must be a multiple of 256 (the map's own precision).
    static func clpi(_ streams: [(pid: Int, entries: [CLPIEntryPoint])]) -> [UInt8] {
        let cpiOffset = 40
        var tables: [[UInt8]] = []
        for stream in streams {
            var coarse: [UInt8] = []
            var fine: [UInt8] = []
            for (i, entry) in stream.entries.enumerated() {
                let ptsCoarse = Int(entry.pts45k >> 19) << 1
                coarse += be32((i << 14) | ptsCoarse)
                coarse += be32(Int(entry.spn) & ~0x1FFFF)
                let ptsFine = Int(entry.pts45k >> 8) & 0x7FF
                fine += be32((ptsFine << 17) | (Int(entry.spn) & 0x1FFFF))
            }
            tables.append(be32(4 + coarse.count) + coarse + fine)
        }
        // The EP map: reserved, stream count, 12 bytes per stream, then the stream tables.
        var epMap: [UInt8] = [0, UInt8(streams.count)]
        var start = 2 + 12 * streams.count
        for (stream, table) in zip(streams, tables) {
            let packed = (UInt64(stream.entries.count) << 34) | (UInt64(stream.entries.count) << 16)
                | (UInt64(start) >> 16)
            epMap += be16(stream.pid)
            epMap += be32(Int(packed >> 32)) + be32(Int(packed & 0xFFFF_FFFF))
            epMap += be16(start & 0xFFFF)
            start += table.count
        }
        epMap += tables.flatMap { $0 }
        let cpi = be32(2 + epMap.count) + [0x00, 0x01] + epMap
        var out: [UInt8] = Array("HDMV0200".utf8)
        out += be32(0); out += be32(0); out += be32(cpiOffset); out += be32(0); out += be32(0)
        out += [UInt8](repeating: 0, count: cpiOffset - out.count)
        return out + cpi
    }

    static func mpls(_ clips: [(id: String, inT: Int, outT: Int)]) -> [UInt8] {
        var items: [UInt8] = []
        for clip in clips {
            var body: [UInt8] = []
            body += Array(clip.id.utf8); body += Array("M2TS".utf8); body += be16(0); body.append(0)
            body += be32(clip.inT); body += be32(clip.outT); body += [UInt8](repeating: 0, count: 8)
            items += be16(body.count); items += body
        }
        var playlist: [UInt8] = []
        playlist += be32(0); playlist += be16(0); playlist += be16(clips.count); playlist += be16(0)
        playlist += items
        var out: [UInt8] = Array("MPLS0200".utf8)
        out += be32(40); out += be32(0)
        out += [UInt8](repeating: 0, count: 40 - out.count)
        return out + playlist
    }

    /// The tiny 8 s transport stream as an `.m2ts`: every 188-byte packet behind a 4-byte header, so the
    /// source packet number of packet `n` is `n`.
    static var tinyM2TS: [UInt8] {
        let ts = [UInt8](TinyTransportStreamFixture.data)
        return stride(from: 0, to: ts.count, by: 188).flatMap { [0, 0, 0, 0] + ts[$0..<$0 + 188] }
    }

    /// The stream's video keyframes: one per second from 1.4 s, at these packets (read off the fixture).
    static let keyframes: [(seconds: Double, packet: UInt32)] = [
        (1.4, 3), (2.4, 10), (3.4, 14), (4.4, 18), (5.4, 22), (6.4, 26), (7.4, 30), (8.4, 34),
    ]

    /// The EP map for those keyframes, at the map's 256-tick precision.
    static var tinyEntries: [CLPIEntryPoint] {
        keyframes.map { CLPIEntryPoint(pts45k: UInt64($0.seconds * 45000) / 256 * 256, spn: $0.packet) }
    }

    // MARK: - CLPI

    @Test("the EP map's coarse and fine entries combine into each keyframe's time and packet")
    func parsesEntryPoints() {
        let entries = [CLPIEntryPoint(pts45k: 63_232, spn: 3),
                       CLPIEntryPoint(pts45k: 900_096, spn: 131_075),  // past the fine field's 17 bits
                       CLPIEntryPoint(pts45k: 27_000_064, spn: 2_000_000)]
        #expect(CLPIParser.entryPoints(Self.clpi([(pid: 0x1011, entries: entries)])) == entries)
    }

    @Test("the primary video PID's map wins over another stream's")
    func primaryVideoMapWins() {
        let base = [CLPIEntryPoint(pts45k: 45_056, spn: 10)]
        let enhancement = [CLPIEntryPoint(pts45k: 45_056, spn: 99)]
        #expect(CLPIParser.entryPoints(Self.clpi([(pid: 0x1015, entries: enhancement),
                                                   (pid: 0x1011, entries: base)])) == base)
    }

    @Test("a file that is not a readable CLPI has no entry points")
    func malformedCLPI() {
        let good = Self.clpi([(pid: 0x1011, entries: Self.tinyEntries)])
        #expect(CLPIParser.entryPoints([]).isEmpty)
        #expect(CLPIParser.entryPoints(Array("MPLS0200".utf8) + good.dropFirst(8)).isEmpty)
        #expect(CLPIParser.entryPoints(Array(good.prefix(good.count - 5))).isEmpty)
        #expect(CLPIParser.entryPoints(Self.clpi([])).isEmpty)
    }

    // MARK: - The table

    /// Two clips that both run their clock from 11.6 s, 6149.6 s and 388 s long: the shape of a real
    /// two-clip UHD title a timestamp seek could not land in.
    static let overlappingClips = DiscSeekTable(clips: [
        .init(concatByteStart: 0, cumulativeBeforeSec: 0, inTimeSec: 11.6,
              entries: (0..<6150).map { CLPIEntryPoint(pts45k: UInt64((11.6 + Double($0)) * 45000), spn: UInt32($0 * 1000)) }),
        .init(concatByteStart: 50_000_000_000, cumulativeBeforeSec: 6149.6, inTimeSec: 11.6,
              entries: (0..<388).map { CLPIEntryPoint(pts45k: UInt64((11.6 + Double($0)) * 45000), spn: UInt32($0 * 1000)) }),
    ])

    @Test("folded title time picks the clip, and the clip's own clock picks the keyframe")
    func keyframeLookupAcrossOverlappingClips() throws {
        let table = Self.overlappingClips
        let inFirst = try #require(table.keyframe(forSourceSeconds: 11.6 + 3000.5, base0Sec: 11.6))
        #expect(inFirst.clip == 0)
        #expect(abs(inFirst.keyframeSec - (11.6 + 3000)) < 0.001)
        #expect(inFirst.offset == 3000 * 1000 * 192)

        let inSecond = try #require(table.keyframe(forSourceSeconds: 11.6 + 6149.6 + 100.2, base0Sec: 11.6))
        #expect(inSecond.clip == 1)
        #expect(abs(inSecond.keyframeSec - (11.6 + 100)) < 0.001)
        #expect(inSecond.offset == 50_000_000_000 + 100 * 1000 * 192)
    }

    @Test("before clip 0's base is read, its in_time stands in for it")
    func inTimeStandsInForAnUnreadBase() throws {
        let hit = try #require(Self.overlappingClips.keyframe(forSourceSeconds: 11.6 + 42.5, base0Sec: .nan))
        #expect(hit.clip == 0)
        #expect(abs(hit.keyframeSec - (11.6 + 42)) < 0.001)
    }

    @Test("a target before the first keyframe lands on the first one")
    func targetBeforeFirstKeyframe() throws {
        let hit = try #require(Self.overlappingClips.keyframe(forSourceSeconds: 0, base0Sec: 11.6))
        #expect(hit.clip == 0)
        #expect(hit.offset == 0)
    }

    @Test("a table is built only when every clip has a map, and reads a repeated clip once")
    func buildingTheTable() {
        let title = DiscTitle(id: 0, durationTicks: 2 * 360_000, bdClipIDs: ["00001", "00002", "00001"],
                              bdClipCumulativeBeforeTicks: [0, 360_000, 720_000],
                              bdClipInTimes: [63_000, 63_000, 63_000])
        let resolved: [(item: Int, clip: String, byteStart: Int64)] = [(0, "00001", 0), (1, "00002", 6912), (2, "00001", 13824)]
        let map = Self.clpi([(pid: 0x1011, entries: Self.tinyEntries)])
        var reads: [String] = []
        func build(_ title: DiscTitle, _ resolved: [(item: Int, clip: String, byteStart: Int64)],
                   _ read: @escaping (String) -> [UInt8]?) -> DiscSeekTable? {
            DiscReader.buildSeekTable(title: title, plan: .uncut(title), resolved: resolved,
                                      entriesOf: DiscReader.clipEntryPoints(readCLPI: read))
        }
        let table = build(title, resolved) { clip in
            reads.append(clip)
            return map
        }
        #expect(table?.clips.map(\.concatByteStart) == [0, 6912, 13824])
        #expect(table?.clips.map(\.cumulativeBeforeSec) == [0, 8, 16])
        #expect(reads == ["00001", "00002"])

        let partial = build(title, resolved) { $0 == "00002" ? nil : map }
        #expect(partial == nil)
        let noInTimes = DiscTitle(id: 0, durationTicks: 1, bdClipIDs: ["00001"])
        #expect(build(noInTimes, [(0, "00001", 0)]) { _ in map } == nil)
    }

    // MARK: - Through the demuxer

    static func image() -> Data {
        UDFFixture.make(mplsBytes: mpls([(id: "00001", inT: 63_000, outT: 63_000 + 8 * 45_000)]),
                        m2tsBytes: tinyM2TS,
                        clpiBytes: clpi([(pid: 0x1011, entries: tinyEntries)]))
    }

    @Test("recognizing an image reads its clips' CLPI into the title's seek table")
    func recognitionBuildsTheTable() throws {
        let info = try #require(try DiscReader.wrap(DataIOReader(data: Self.image())))
        let table = try #require(info.seekTable)
        #expect(table.clips.count == 1)
        #expect(table.clips[0].entries == Self.tinyEntries)
        #expect(table.clips[0].inTimeSec == 1.4)
    }

    @Test("an image without CLIPINF has no table, and seeks as before")
    func noCLIPINFNoTable() throws {
        let image = UDFFixture.make(mplsBytes: Self.mpls([(id: "00001", inT: 63_000, outT: 423_000)]),
                                    m2tsBytes: Self.tinyM2TS)
        #expect(try DiscReader.wrap(DataIOReader(data: image))?.seekTable == nil)
    }

    static func folder(withCLPI: Bool) -> BluRayFolderTests.MemoryFolder {
        var files: [(String, Data)] = [
            ("BDMV/index.bdmv", Data([0x49, 0x4E, 0x44, 0x58])),
            ("BDMV/PLAYLIST/00800.mpls", Data(mpls([(id: "00001", inT: 63_000, outT: 63_000 + 8 * 45_000)]))),
            ("BDMV/STREAM/00001.m2ts", Data(tinyM2TS)),
        ]
        if withCLPI { files.append(("BDMV/CLIPINF/00001.clpi", Data(clpi([(pid: 0x1011, entries: tinyEntries)])))) }
        return BluRayFolderTests.MemoryFolder(files)
    }

    @Test("a Blu-ray folder reads its clips' CLPI into the seek table too")
    func folderBuildsTheTable() throws {
        let info = try #require(DiscReader.wrapBluRayFolder(Self.folder(withCLPI: true), selectTitleID: nil))
        let table = try #require(info.seekTable)
        #expect(table.clips.map(\.entries) == [Self.tinyEntries])
        #expect(DiscReader.wrapBluRayFolder(Self.folder(withCLPI: false), selectTitleID: nil)?.seekTable == nil)
    }

    @Test("a seek goes to the keyframe's byte, and the first picture read is that keyframe", arguments: [
        (target: 5.0, keyframe: 4.4), (target: 2.4, keyframe: 2.4), (target: 8.9, keyframe: 8.4), (target: 1.0, keyframe: 1.4),
    ])
    func seekLandsOnTheKeyframe(target: Double, keyframe: Double) throws {
        let capture = EngineLogCapture()
        defer { capture.end() }
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: Self.image()))
        defer { demuxer.close() }
        let video = demuxer.videoStreamIndex
        #expect(demuxer.seekBounded(to: target, timeout: 5))
        var first: Double?
        while first == nil, let packet = try demuxer.readPacket() {
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            defer { trackedPacketFree(&owned) }
            guard packet.pointee.stream_index == video, packet.pointee.pts != Int64.min else { continue }
            first = Double(packet.pointee.pts) / 90000
        }
        let landed = try #require(first)
        #expect(abs(landed - keyframe) < 0.01)
        #expect(!capture.matching(String(format: "EP map seek: source=%.3fs", target)).isEmpty)
    }

    /// Two short packet windows on a long timeline, not a long media fixture. PCR and PES timestamps
    /// move together; payloads, keyframes and their transport packet numbers stay unchanged.
    static func shiftedTinyM2TS(startSeconds: Double) -> [UInt8] {
        var ts = [UInt8](TinyTransportStreamFixture.data)
        let delta = Int64(((startSeconds - 1.4) * 90_000).rounded())
        func shiftStamp(at i: Int) {
            let old = Int64(ts[i] & 0x0E) << 29 | Int64(ts[i + 1]) << 22
                | Int64(ts[i + 2] & 0xFE) << 14 | Int64(ts[i + 3]) << 7 | Int64(ts[i + 4] >> 1)
            let new = old + delta
            ts[i] = (ts[i] & 0xF1) | UInt8((new >> 29) & 0x0E)
            ts[i + 1] = UInt8((new >> 22) & 0xFF)
            ts[i + 2] = UInt8((new >> 14) & 0xFE) | 1
            ts[i + 3] = UInt8((new >> 7) & 0xFF)
            ts[i + 4] = UInt8((new << 1) & 0xFE) | 1
        }
        for base in stride(from: 0, to: ts.count, by: 188) {
            let adaptation = (ts[base + 3] >> 4) & 3
            var payload = base + 4
            if adaptation & 2 != 0 {
                let length = Int(ts[payload])
                if length >= 7, ts[payload + 1] & 0x10 != 0 {
                    let p = payload + 2
                    let old = Int64(ts[p]) << 25 | Int64(ts[p + 1]) << 17
                        | Int64(ts[p + 2]) << 9 | Int64(ts[p + 3]) << 1 | Int64(ts[p + 4] >> 7)
                    let new = old + delta
                    ts[p] = UInt8((new >> 25) & 0xFF)
                    ts[p + 1] = UInt8((new >> 17) & 0xFF)
                    ts[p + 2] = UInt8((new >> 9) & 0xFF)
                    ts[p + 3] = UInt8((new >> 1) & 0xFF)
                    ts[p + 4] = (ts[p + 4] & 0x7F) | UInt8((new & 1) << 7)
                }
                payload += length + 1
            }
            guard adaptation & 1 != 0, ts[base + 1] & 0x40 != 0, payload + 14 <= base + 188,
                  ts[payload] == 0, ts[payload + 1] == 0, ts[payload + 2] == 1,
                  ts[payload + 3] & 0xF0 == 0xE0 else { continue }
            if ts[payload + 7] & 0x80 != 0 { shiftStamp(at: payload + 9) }
            if ts[payload + 7] & 0x40 != 0 { shiftStamp(at: payload + 14) }
        }
        return stride(from: 0, to: ts.count, by: 188).flatMap { [0, 0, 0, 0] + ts[$0..<$0 + 188] }
    }

    static func preparationImage(nullPacketCount: Int = 0) -> Data {
        let head = shiftedTinyM2TS(startSeconds: 600)
        let resume = shiftedTinyM2TS(startSeconds: 1196)
        let nullPacket: [UInt8] = [0, 0, 0, 0, 0x47, 0x1F, 0xFF, 0x10]
            + [UInt8](repeating: 0xFF, count: 184)
        let padding = (0..<nullPacketCount).flatMap { _ in nullPacket }
        let starts = [(600.0, UInt32(0)), (1196.0, UInt32((head.count + padding.count) / 192))]
        let entries = starts.flatMap { start, packetBase in
            keyframes.map {
                CLPIEntryPoint(pts45k: UInt64(((start + $0.seconds - 1.4) * 45_000).rounded()) / 256 * 256,
                               spn: packetBase + $0.packet)
            }
        }
        return UDFFixture.make(
            mplsBytes: mpls([(id: "00001", inT: 600 * 45_000, outT: 1204 * 45_000)]),
            m2tsBytes: head + padding + resume, clpiBytes: clpi([(pid: 0x1011, entries: entries)]))
    }

    @Test("Disc preparation warms the physical duration tail and preserves the head presentation origin")
    func preparationWarmsDurationTail() throws {
        // Null transport packets separate tiny head/tail windows beyond the shallow analysis cap.
        let image = Self.preparationImage(nullPacketCount: 16_384)
        let reader = ProbeRecordingReader(data: image, discImageProbeEnabled: true)
        let limits = ProbeLimits(maxInputBytes: 8 * 1024 * 1024, maxPackets: 256, timeBudget: 3600)
        let report = try AetherEngine.prepareSource(
            source: .custom(reader), presentationTime: 0, duration: 1, preroll: 0, limits: limits)
        #expect(report.outcome == .complete)
        #expect(abs(try #require(report.sourceOrigin) - 600) < 0.001)
        #expect(report.requestedSourceRange == 600...601)
        #expect(reader.reads.contains { $0.offset >= Int64(image.count - 512 * 1024) && $0.returned > 0 })
        #expect(report.inputBytesRead == reader.bytesRead)
        #expect(report.inputBytesRead <= limits.maxInputBytes)
        #expect(reader.closeCount == 0)
    }

    @Test("A disc duration-tail pass shares the whole preparation input budget")
    func preparationDurationTailInputBudget() throws {
        let image = Self.preparationImage(nullPacketCount: 16_384)
        let baseline = ProbeRecordingReader(data: image, discImageProbeEnabled: true)
        let baselineReport = try AetherEngine.prepareSource(
            source: .custom(baseline), presentationTime: 0, duration: 1, preroll: 0,
            limits: .init(maxInputBytes: 8 * 1024 * 1024, maxPackets: 256, timeBudget: 3600))
        #expect(baselineReport.outcome == .complete)
        let reads = baseline.reads
        let tailIndex = try #require(reads.firstIndex {
            $0.offset >= Int64(image.count - 512 * 1024) && $0.returned > 0
        })
        let beforeTail = reads[..<tailIndex].reduce(Int64(0)) { $0 + Int64(max(0, $1.returned)) }
        let reader = ProbeRecordingReader(data: image, discImageProbeEnabled: true)
        let limits = ProbeLimits(maxInputBytes: beforeTail + 1, maxPackets: 256, timeBudget: 3600)
        let report = try AetherEngine.prepareSource(
            source: .custom(reader), presentationTime: 0, duration: 1, preroll: 0, limits: limits)
        #expect(report.outcome == .budgetExhausted(.inputLimit))
        #expect(reader.reads.contains { $0.offset >= Int64(image.count - 512 * 1024) && $0.returned > 0 })
        #expect(report.inputBytesRead == limits.maxInputBytes)
        #expect(report.inputBytesRead == reader.bytesRead)
        #expect(reader.closeCount == 0)
    }

    @Test("Cancellation during a disc duration-tail read still wins and preserves caller ownership")
    func preparationDurationTailCancellation() throws {
        let image = Self.preparationImage(nullPacketCount: 16_384)
        let token = ProbeCancellation()
        let readerBox = ProbeTestBox<ProbeRecordingReader?>(nil)
        let reader = ProbeRecordingReader(
            data: image, discImageProbeEnabled: true, afterRead: {
                if let read = readerBox.value?.reads.last,
                   read.offset >= Int64(image.count - 512 * 1024), read.returned > 0 {
                    token.cancel()
                }
            })
        readerBox.update { $0 = reader }
        defer { readerBox.update { $0 = nil } }
        #expect(throws: CancellationError.self) {
            try AetherEngine.prepareSource(
                source: .custom(reader), presentationTime: 0, duration: 1, preroll: 0,
                limits: .init(maxInputBytes: 8 * 1024 * 1024, timeBudget: 3600), cancellation: token)
        }
        #expect(token.isCancelled)
        #expect(reader.closeCount == 0)
    }

    @Test("Preparation seeks on presentation time and reads physical ISO extents",
          arguments: [0.0, 600.0])
    func preparesHeadAndResume(presentationTime: Double) throws {
        let reader = ProbeRecordingReader(data: Self.preparationImage(), discImageProbeEnabled: true)
        let report = try AetherEngine.prepareSource(
            source: .custom(reader), presentationTime: presentationTime, duration: 2, preroll: 2,
            discTitleID: 0,
            limits: .init(maxInputBytes: 4 * 1024 * 1024, maxPackets: 256, timeBudget: 3600))
        #expect(report.outcome == .complete)
        #expect(abs(try #require(report.sourceOrigin) - 600) < 0.001)
        #expect(report.selectedDiscTitleID == 0)
        let sourceRange = try #require(report.requestedSourceRange)
        #expect(abs(sourceRange.lowerBound - (600 + max(0, presentationTime - 2))) < 0.001)
        #expect(abs(sourceRange.upperBound - (602 + presentationTime)) < 0.001)
        let video = try #require(report.video)
        let landed = try #require(video.randomAccessSourceTime)
        #expect(landed <= sourceRange.lowerBound + 0.001)
        #expect(landed >= sourceRange.lowerBound - 1.01)
        #expect(try #require(video.observedSourceRange).upperBound >= sourceRange.upperBound)
        #expect(report.audio == nil)
        #expect(report.inputBytesRead == reader.bytesRead)
        #expect(reader.closeCount == 0)
        #expect(reader.cancelCount == 0)
        if presentationTime > 0 {
            // The second packet window lives in the second fragmented physical extent.
            #expect(reader.reads.contains { $0.offset >= 320 * 2048 && $0.returned > 0 })
            #expect(landed > 1196, "seeking absolute 600 would have warmed the head again")
        }
    }

    @Test("Preparation refuses an invalid title instead of warming a silently substituted title")
    func preparationRejectsTitleFallback() throws {
        let reader = ProbeRecordingReader(data: Self.image(), discImageProbeEnabled: true)
        #expect(throws: SourcePreparationError.invalidDiscTitle) {
            try AetherEngine.prepareSource(source: .custom(reader), presentationTime: 0,
                                            discTitleID: 999, limits: .init(timeBudget: 3600))
        }
        #expect(reader.closeCount == 0)
    }

    // DMX-R206: the stream-timestamp entry point used to skip the EP map.
    @Test("the stream-timestamp seek goes by the EP map too", .timeLimit(.minutes(3)))
    func streamTimestampSeekUsesTheEPMap() throws {
        let capture = EngineLogCapture()
        defer { capture.end() }
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: Self.image()))
        defer { demuxer.close() }
        let video = demuxer.videoStreamIndex
        #expect(demuxer.seek(to: Int64(5.0 * 90000), streamIndex: video))
        var first: Double?
        while first == nil, let packet = try demuxer.readPacket() {
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            defer { trackedPacketFree(&owned) }
            guard packet.pointee.stream_index == video, packet.pointee.pts != Int64.min else { continue }
            first = Double(packet.pointee.pts) / 90000
        }
        #expect(abs(try #require(first) - 4.4) < 0.01)
        #expect(!capture.matching("EP map seek: source=5.000s").isEmpty)
    }
}
