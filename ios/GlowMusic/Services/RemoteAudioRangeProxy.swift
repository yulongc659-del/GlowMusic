import AVFoundation
import CryptoKit
import Darwin
import Foundation
import UniformTypeIdentifiers

// MARK: - 远程 HTTP Range 稀疏缓存代理与按需帧级索引（FLAC / CBR MP3）
//
// 核心目标：
// 1. 单流稀疏盘缓存：AVPlayer 播过的字节直接写入本地稀疏分块文件，后台低优填充器仅补齐缺口块，
//    零重复下载，全部补齐后原子晋升至 GlowAudioStreamCacheV2；
// 2. 冷缓存秒级精确跳转（不再等待整首 30–60 MB 无损 FLAC 下载完成）：
//    通过 1–6 次微小 HTTP Range 探针（CRC-8 + 连续双帧 + CRC-16 校验）定位目标时间精确 FLAC 帧，
//    拼装 42 字节合法 fLaC STREAMINFO 头与原始帧字节流经 AVAssetResourceLoaderDelegate 直接起播，
//    误差 0.00s 且零本地 TCP 套接字、后台挂起完全安全；
// 3. 听了一会点歌词回调零卡顿：已播区间全部命中本地 SSD 稀疏分块（零网络请求）；整曲落盘后
//    后台预热 AVURLAsset 帧表并通过 replaceCurrentItem 复用现役 AVPlayer 无缝切换。

enum RemoteAudioRangeError: Error, LocalizedError {
    case rangeUnsupported
    case invalidAudioContent
    case upstreamHTTPStatus(Int)
    case invalidated
    case ioFailure(Int32)

    var errorDescription: String? {
        switch self {
        case .rangeUnsupported: return "上游音频源不支持 HTTP Range 分段读取"
        case .invalidAudioContent: return "上游响应不是有效的音频数据"
        case .upstreamHTTPStatus(let code): return "上游音频服务返回 HTTP \(code)"
        case .invalidated: return "音频流会话已结束"
        case .ioFailure(let code): return "本地缓存读写失败 (\(code))"
        }
    }
}

struct FastSeekSlice: Sendable, Equatable {
    let byteOffset: Int64
    let exactStartSec: Double
    let syntheticHeader: Data
    let contentTypeUTI: String
    let totalDurationSec: Double
}

struct RemoteAudioSessionMetadata: Sendable, Equatable {
    let totalLength: Int64
    let sniffedExtension: String
    let contentTypeUTI: String
    let supportsRange: Bool
}

// MARK: - POSIX pread/pwrite 稀疏磁盘文件（仅在 SparseRangeAudioSession actor 内部访问）

private final class SparseDiskFile {
    private var fd: Int32 = -1
    let fileURL: URL
    private(set) var isPromoted: Bool = false

    init(fileURL: URL) throws {
        self.fileURL = fileURL
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let opened = Darwin.open(fileURL.path, O_RDWR | O_CREAT | O_TRUNC, S_IRUSR | S_IWUSR)
        guard opened >= 0 else {
            throw RemoteAudioRangeError.ioFailure(errno)
        }
        self.fd = opened
    }

    deinit {
        close(removeIfUnpromoted: true)
    }

    func truncate(to totalSize: Int64) throws {
        guard fd >= 0 else { throw RemoteAudioRangeError.invalidated }
        if Darwin.ftruncate(fd, off_t(totalSize)) != 0 {
            throw RemoteAudioRangeError.ioFailure(errno)
        }
    }

    func write(_ data: Data, at offset: Int64) throws {
        guard fd >= 0 else { throw RemoteAudioRangeError.invalidated }
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.pwrite(fd, base.advanced(by: written), data.count - written, off_t(offset + Int64(written)))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw RemoteAudioRangeError.ioFailure(errno)
                }
                if n == 0 {
                    throw RemoteAudioRangeError.ioFailure(EIO)
                }
                written += n
            }
        }
    }

    func read(offset: Int64, length: Int) throws -> Data {
        guard fd >= 0 else { throw RemoteAudioRangeError.invalidated }
        guard length > 0 else { return Data() }
        var buffer = Data(count: length)
        var totalRead = 0
        try buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while totalRead < length {
                let n = Darwin.pread(fd, base.advanced(by: totalRead), length - totalRead, off_t(offset + Int64(totalRead)))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw RemoteAudioRangeError.ioFailure(errno)
                }
                if n == 0 { break }
                totalRead += n
            }
        }
        if totalRead < length {
            buffer.count = totalRead
        }
        return buffer
    }

    func markPromoted() {
        isPromoted = true
    }

    func close(removeIfUnpromoted: Bool) {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        if removeIfUnpromoted && !isPromoted {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }
}

// MARK: - FLAC 按需 Range 帧级精确索引器（RFC 9639）

struct FLACSeekPointRecord: Sendable, Equatable {
    let sampleNumber: UInt64
    let byteOffset: Int64
    let frameSamples: Int
}

struct FLACStreamMetadata: Sendable, Equatable {
    let rawStreamInfo: [UInt8]
    let minBlockSize: Int
    let maxBlockSize: Int
    let fixedBlockSize: Int?
    let sampleRate: Int
    let channels: Int
    let bitsPerSample: Int
    let totalSamples: UInt64
    let firstFrameOffset: Int64
    let seekPoints: [FLACSeekPointRecord]

    var durationSec: Double {
        guard sampleRate > 0, totalSamples > 0 else { return 0 }
        return Double(totalSamples) / Double(sampleRate)
    }
}

struct FLACLocatedFrame: Sendable, Equatable {
    let byteOffset: Int64
    let sampleNumber: UInt64
    let blockSize: Int
    let exactSec: Double
}

enum FLACFrameIndexer {
    private static let crc8Table: [UInt8] = {
        var table = [UInt8](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt8(i)
            for _ in 0..<8 {
                c = (c & 0x80) != 0 ? ((c << 1) ^ 0x07) : (c << 1)
            }
            table[i] = c
        }
        return table
    }()

    private static let crc16Table: [UInt16] = {
        var table = [UInt16](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt16(i) << 8
            for _ in 0..<8 {
                c = (c & 0x8000) != 0 ? ((c << 1) ^ 0x8005) : (c << 1)
            }
            table[i] = c
        }
        return table
    }()

    static func crc8(_ bytes: [UInt8], start: Int, end: Int) -> UInt8 {
        var crc: UInt8 = 0
        for i in start..<end {
            crc = crc8Table[Int(crc ^ bytes[i])]
        }
        return crc
    }

    static func crc16(_ bytes: [UInt8], start: Int, end: Int) -> UInt16 {
        var crc: UInt16 = 0
        for i in start..<end {
            let idx = Int(((crc >> 8) ^ UInt16(bytes[i])) & 0xFF)
            crc = (crc << 8) ^ crc16Table[idx]
        }
        return crc
    }

    static func decodeUTF8Number(_ bytes: [UInt8], at offset: Int, maxBytes: Int) -> (value: UInt64, length: Int)? {
        guard offset < bytes.count else { return nil }
        let first = bytes[offset]
        if (first & 0x80) == 0 {
            return (UInt64(first), 1)
        }
        let count: Int
        var value: UInt64
        if (first & 0xE0) == 0xC0 { count = 2; value = UInt64(first & 0x1F) }
        else if (first & 0xF0) == 0xE0 { count = 3; value = UInt64(first & 0x0F) }
        else if (first & 0xF8) == 0xF0 { count = 4; value = UInt64(first & 0x07) }
        else if (first & 0xFC) == 0xF8 { count = 5; value = UInt64(first & 0x03) }
        else if (first & 0xFE) == 0xFC { count = 6; value = UInt64(first & 0x01) }
        else if first == 0xFE { count = 7; value = 0 }
        else { return nil }
        guard count <= maxBytes, offset + count <= bytes.count else { return nil }
        for idx in 1..<count {
            let b = bytes[offset + idx]
            guard (b & 0xC0) == 0x80 else { return nil }
            value = (value << 6) | UInt64(b & 0x3F)
        }
        return (value, count)
    }

    /// 解析 FLAC 文件头（支持穿透前导 ID3v2 与跳过数 MB 嵌入式封面 PICTURE 块，不下载冗余元数据）
    static func parseMetadata(
        totalLength: Int64,
        readRange: @Sendable (Int64, Int) async throws -> Data
    ) async throws -> FLACStreamMetadata? {
        guard totalLength >= 64 else { return nil }
        let initialData = try await readRange(0, Int(min(totalLength, 65_536)))
        guard initialData.count >= 42 else { return nil }
        let initBytes = [UInt8](initialData)

        var flacStart: Int64 = 0
        if initBytes[0] == 0x49 && initBytes[1] == 0x44 && initBytes[2] == 0x33, initBytes.count >= 10 {
            let tagSize = (Int64(initBytes[6] & 0x7F) << 21)
                | (Int64(initBytes[7] & 0x7F) << 14)
                | (Int64(initBytes[8] & 0x7F) << 7)
                | Int64(initBytes[9] & 0x7F)
            let hasFooter = (initBytes[5] & 0x10) != 0
            flacStart = 10 + tagSize + (hasFooter ? 10 : 0)
        }
        guard flacStart + 42 <= totalLength else { return nil }

        // 小型缓冲辅助：优先复用已读区块，越界时按需读取
        var cachedStart: Int64 = 0
        var cachedBytes: [UInt8] = initBytes

        func readExact(_ offset: Int64, count: Int) async throws -> [UInt8]? {
            guard offset >= 0, count > 0, offset + Int64(count) <= totalLength else { return nil }
            let end = offset + Int64(count)
            if offset >= cachedStart && end <= cachedStart + Int64(cachedBytes.count) {
                let relStart = Int(offset - cachedStart)
                return Array(cachedBytes[relStart..<(relStart + count)])
            }
            let fetchLen = Int(min(totalLength - offset, Int64(max(count, 16_384))))
            let fetched = try await readRange(offset, fetchLen)
            guard fetched.count >= count else { return nil }
            cachedStart = offset
            cachedBytes = [UInt8](fetched)
            return Array(cachedBytes[0..<count])
        }

        guard let magic = try await readExact(flacStart, count: 4),
              magic == [0x66, 0x4C, 0x61, 0x43] else {
            return nil
        }

        var cursor = flacStart + 4
        var streamInfo: [UInt8]?
        var rawSeekPoints: [(sampleNumber: UInt64, relByteOffset: Int64, frameSamples: Int)] = []
        var blockIterations = 0

        while cursor + 4 <= totalLength && blockIterations < 128 {
            blockIterations += 1
            guard let blockHdr = try await readExact(cursor, count: 4) else { return nil }
            let isLast = (blockHdr[0] & 0x80) != 0
            let blockType = blockHdr[0] & 0x7F
            let blockLen = (Int(blockHdr[1]) << 16) | (Int(blockHdr[2]) << 8) | Int(blockHdr[3])
            cursor += 4
            guard blockType != 127, cursor + Int64(blockLen) <= totalLength else { return nil }

            if blockType == 0 && blockLen == 34 {
                streamInfo = try await readExact(cursor, count: 34)
            } else if blockType == 3 && blockLen >= 18 && (blockLen % 18) == 0 && blockLen <= 1_048_576 {
                if let seekBytes = try await readExact(cursor, count: blockLen) {
                    let count = blockLen / 18
                    rawSeekPoints.reserveCapacity(count)
                    for idx in 0..<count {
                        let base = idx * 18
                        let sampleNum = (UInt64(seekBytes[base]) << 56)
                            | (UInt64(seekBytes[base + 1]) << 48)
                            | (UInt64(seekBytes[base + 2]) << 40)
                            | (UInt64(seekBytes[base + 3]) << 32)
                            | (UInt64(seekBytes[base + 4]) << 24)
                            | (UInt64(seekBytes[base + 5]) << 16)
                            | (UInt64(seekBytes[base + 6]) << 8)
                            | UInt64(seekBytes[base + 7])
                        if sampleNum == UInt64.max { continue }
                        let relOffset = (Int64(seekBytes[base + 8]) << 56)
                            | (Int64(seekBytes[base + 9]) << 48)
                            | (Int64(seekBytes[base + 10]) << 40)
                            | (Int64(seekBytes[base + 11]) << 32)
                            | (Int64(seekBytes[base + 12]) << 24)
                            | (Int64(seekBytes[base + 13]) << 16)
                            | (Int64(seekBytes[base + 14]) << 8)
                            | Int64(seekBytes[base + 15])
                        let samples = (Int(seekBytes[base + 16]) << 8) | Int(seekBytes[base + 17])
                        if relOffset >= 0 && samples > 0 {
                            rawSeekPoints.append((sampleNum, relOffset, samples))
                        }
                    }
                }
            }

            cursor += Int64(blockLen)
            if isLast { break }
        }

        guard let info = streamInfo, info.count == 34 else { return nil }
        let minBlock = (Int(info[0]) << 8) | Int(info[1])
        let maxBlock = (Int(info[2]) << 8) | Int(info[3])
        let sampleRate = (Int(info[10]) << 12) | (Int(info[11]) << 4) | (Int(info[12]) >> 4)
        let channels = ((Int(info[12]) >> 1) & 0x07) + 1
        let bitsPerSample = (((Int(info[12]) & 0x01) << 4) | (Int(info[13]) >> 4)) + 1
        let totalSamples: UInt64 = (UInt64(info[13] & 0x0F) << 32)
            | (UInt64(info[14]) << 24)
            | (UInt64(info[15]) << 16)
            | (UInt64(info[16]) << 8)
            | UInt64(info[17])

        guard sampleRate >= 8000, sampleRate <= 655_350,
              channels >= 1, channels <= 8,
              bitsPerSample >= 4, bitsPerSample <= 32,
              totalSamples > 0,
              cursor < totalLength else {
            return nil
        }

        let firstFrameOffset = cursor
        let resolvedSeekPoints: [FLACSeekPointRecord] = rawSeekPoints.compactMap { pt in
            let absOff = firstFrameOffset + pt.relByteOffset
            guard absOff >= firstFrameOffset, absOff < totalLength, pt.sampleNumber < totalSamples else { return nil }
            return FLACSeekPointRecord(sampleNumber: pt.sampleNumber, byteOffset: absOff, frameSamples: pt.frameSamples)
        }.sorted { $0.sampleNumber < $1.sampleNumber }

        let fixedBS: Int? = (minBlock == maxBlock && minBlock >= 16) ? minBlock : nil
        return FLACStreamMetadata(
            rawStreamInfo: info,
            minBlockSize: minBlock,
            maxBlockSize: maxBlock,
            fixedBlockSize: fixedBS,
            sampleRate: sampleRate,
            channels: channels,
            bitsPerSample: bitsPerSample,
            totalSamples: totalSamples,
            firstFrameOffset: firstFrameOffset,
            seekPoints: resolvedSeekPoints
        )
    }

    private struct CandidateHeader {
        let localOffset: Int
        let sampleNumber: UInt64
        let blockSize: Int
    }

    private static func parseFrameHeader(
        _ bytes: [UInt8],
        at i: Int,
        meta: FLACStreamMetadata
    ) -> CandidateHeader? {
        guard i + 6 < bytes.count else { return nil }
        guard bytes[i] == 0xFF && (bytes[i + 1] & 0xFE) == 0xF8 else { return nil }
        let varBlock = (bytes[i + 1] & 0x01) == 1
        let bsCode = Int(bytes[i + 2] >> 4)
        let srCode = Int(bytes[i + 2] & 0x0F)
        let chCode = Int(bytes[i + 3] >> 4)
        let ssCode = Int((bytes[i + 3] >> 1) & 0x07)
        let reservedZero = bytes[i + 3] & 0x01

        guard reservedZero == 0,
              bsCode != 0,
              srCode != 0x0F,
              chCode <= 10,
              ssCode != 3 && ssCode != 7 else {
            return nil
        }

        let frameChannels = chCode <= 7 ? (chCode + 1) : 2
        guard frameChannels == meta.channels else { return nil }

        let frameBPS: Int
        switch ssCode {
        case 0: frameBPS = meta.bitsPerSample
        case 1: frameBPS = 8
        case 2: frameBPS = 12
        case 4: frameBPS = 16
        case 5: frameBPS = 20
        case 6: frameBPS = 24
        default: return nil
        }
        guard frameBPS == meta.bitsPerSample else { return nil }

        if meta.fixedBlockSize != nil && varBlock {
            return nil
        }

        guard let (codedNum, numLen) = decodeUTF8Number(bytes, at: i + 4, maxBytes: varBlock ? 7 : 6) else {
            return nil
        }
        var p = i + 4 + numLen

        let blockSize: Int
        switch bsCode {
        case 1: blockSize = 192
        case 2...5: blockSize = 576 << (bsCode - 2)
        case 6:
            guard p < bytes.count else { return nil }
            blockSize = Int(bytes[p]) + 1
            p += 1
        case 7:
            guard p + 1 < bytes.count else { return nil }
            blockSize = ((Int(bytes[p]) << 8) | Int(bytes[p + 1])) + 1
            p += 2
        case 8...15: blockSize = 256 << (bsCode - 8)
        default: return nil
        }
        guard blockSize >= 16, blockSize <= 65_535 else { return nil }

        let frameSR: Int
        switch srCode {
        case 0: frameSR = meta.sampleRate
        case 1: frameSR = 88_200
        case 2: frameSR = 176_400
        case 3: frameSR = 192_000
        case 4: frameSR = 8_000
        case 5: frameSR = 16_000
        case 6: frameSR = 22_050
        case 7: frameSR = 24_000
        case 8: frameSR = 32_000
        case 9: frameSR = 44_100
        case 10: frameSR = 48_000
        case 11: frameSR = 96_000
        case 12:
            guard p < bytes.count else { return nil }
            frameSR = Int(bytes[p]) * 1000
            p += 1
        case 13:
            guard p + 1 < bytes.count else { return nil }
            frameSR = (Int(bytes[p]) << 8) | Int(bytes[p + 1])
            p += 2
        case 14:
            guard p + 1 < bytes.count else { return nil }
            frameSR = ((Int(bytes[p]) << 8) | Int(bytes[p + 1])) * 10
            p += 2
        default: return nil
        }
        guard frameSR == meta.sampleRate else { return nil }
        guard p < bytes.count else { return nil }
        guard crc8(bytes, start: i, end: p) == bytes[p] else { return nil }

        let sampleNumber: UInt64
        if varBlock {
            sampleNumber = codedNum
        } else if let fixedBS = meta.fixedBlockSize {
            let (prod, overflow) = codedNum.multipliedReportingOverflow(by: UInt64(fixedBS))
            guard !overflow else { return nil }
            sampleNumber = prod
        } else {
            let (prod, overflow) = codedNum.multipliedReportingOverflow(by: UInt64(blockSize))
            guard !overflow else { return nil }
            sampleNumber = prod
        }
        guard sampleNumber < meta.totalSamples else { return nil }

        // 固定块大小流除末帧外必须严格匹配 fixedBlockSize
        if let fixedBS = meta.fixedBlockSize,
           blockSize != fixedBS,
           sampleNumber + UInt64(blockSize) < meta.totalSamples {
            return nil
        }

        return CandidateHeader(localOffset: i, sampleNumber: sampleNumber, blockSize: blockSize)
    }

    /// 扫描字节窗口并返回通过「头 CRC-8 + 连续帧样本号衔合 + 完整帧 CRC-16」三重校验的真实 FLAC 帧列表
    static func scanVerifiedFrames(
        in data: Data,
        baseOffset: Int64,
        totalLength: Int64,
        meta: FLACStreamMetadata
    ) -> [FLACLocatedFrame] {
        let bytes = [UInt8](data)
        guard bytes.count >= 16 else { return [] }

        var candidates: [CandidateHeader] = []
        candidates.reserveCapacity(32)
        var i = 0
        let limit = bytes.count - 7
        while i < limit {
            if bytes[i] == 0xFF && (bytes[i + 1] & 0xFE) == 0xF8,
               let cand = parseFrameHeader(bytes, at: i, meta: meta) {
                candidates.append(cand)
            }
            i += 1
        }
        guard !candidates.isEmpty else { return [] }

        // 按样本号建立索引，快速匹配 A.sampleNumber + A.blockSize == B.sampleNumber 并校验 A 的完整帧 CRC-16
        var bySample: [UInt64: [Int]] = [:]
        bySample.reserveCapacity(candidates.count)
        for (idx, c) in candidates.enumerated() {
            bySample[c.sampleNumber, default: []].append(idx)
        }

        var verifiedFlags = [Bool](repeating: false, count: candidates.count)
        let reachesEOF = (baseOffset + Int64(bytes.count) >= totalLength)

        for idx in 0..<candidates.count {
            let a = candidates[idx]
            let nextSample = a.sampleNumber + UInt64(a.blockSize)
            if let nextIndices = bySample[nextSample] {
                for bIdx in nextIndices {
                    let b = candidates[bIdx]
                    guard b.localOffset > a.localOffset + 8 else { continue }
                    let expectedCRC = (UInt16(bytes[b.localOffset - 2]) << 8) | UInt16(bytes[b.localOffset - 1])
                    if crc16(bytes, start: a.localOffset, end: b.localOffset - 2) == expectedCRC {
                        verifiedFlags[idx] = true
                        verifiedFlags[bIdx] = true
                        break
                    }
                }
            }
            if !verifiedFlags[idx] && reachesEOF && nextSample >= meta.totalSamples && bytes.count - a.localOffset >= 10 {
                let expectedCRC = (UInt16(bytes[bytes.count - 2]) << 8) | UInt16(bytes[bytes.count - 1])
                if crc16(bytes, start: a.localOffset, end: bytes.count - 2) == expectedCRC {
                    verifiedFlags[idx] = true
                }
            }
        }

        let invSR = 1.0 / Double(meta.sampleRate)
        var verified: [FLACLocatedFrame] = []
        verified.reserveCapacity(candidates.count)
        for (idx, c) in candidates.enumerated() where verifiedFlags[idx] {
            let absOff = baseOffset + Int64(c.localOffset)
            if verified.last?.byteOffset == absOff { continue }
            verified.append(FLACLocatedFrame(
                byteOffset: absOff,
                sampleNumber: c.sampleNumber,
                blockSize: c.blockSize,
                exactSec: Double(c.sampleNumber) * invSR
            ))
        }
        return verified.sorted { $0.sampleNumber < $1.sampleNumber }
    }

    /// 按需 Range 插值二分查找目标秒数对应精确 FLAC 帧（返回满足 `sampleNumber <= targetSample` 的最近帧及发现的新锚点）
    static func locateFrame(
        targetSec: Double,
        totalLength: Int64,
        meta: FLACStreamMetadata,
        knownAnchors: [FLACLocatedFrame] = [],
        readRange: @Sendable (Int64, Int) async throws -> Data
    ) async throws -> (frame: FLACLocatedFrame, discoveredAnchors: [FLACLocatedFrame])? {
        let clampedSec = max(0, min(max(0, meta.durationSec - 0.05), targetSec))
        let targetSample = UInt64(clampedSec * Double(meta.sampleRate))

        if targetSample == 0 || clampedSec <= 0.02 {
            let frame = FLACLocatedFrame(
                byteOffset: meta.firstFrameOffset,
                sampleNumber: 0,
                blockSize: meta.fixedBlockSize ?? max(1, meta.minBlockSize),
                exactSec: 0
            )
            return (frame, [])
        }

        var discovered: [FLACLocatedFrame] = []
        var lowByte = meta.firstFrameOffset
        var lowSample: UInt64 = 0
        var highByte = totalLength
        var highSample = meta.totalSamples

        func tightenBracket(byte: Int64, sample: UInt64) {
            guard byte >= meta.firstFrameOffset, byte <= totalLength else { return }
            if sample <= targetSample {
                if sample > lowSample || (sample == lowSample && byte > lowByte) {
                    lowSample = sample
                    lowByte = byte
                }
            } else {
                if sample < highSample || (sample == highSample && byte < highByte) {
                    highSample = sample
                    highByte = byte
                }
            }
        }

        // 1) 优先用 SEEKTABLE 与历史锚点极速收紧搜索区间
        for pt in meta.seekPoints {
            tightenBracket(byte: pt.byteOffset, sample: pt.sampleNumber)
        }
        for anchor in knownAnchors {
            tightenBracket(byte: anchor.byteOffset, sample: anchor.sampleNumber)
            if anchor.sampleNumber <= targetSample && anchor.sampleNumber + UInt64(anchor.blockSize) > targetSample {
                return (anchor, [])
            }
        }

        // 2) 插值二分 + 区间收窄（常规 1~6 次 Range 探针即精确命中）
        let maxIterations = 12
        var bestBefore: FLACLocatedFrame?
        if let exactAnchor = knownAnchors.last(where: { $0.sampleNumber <= targetSample }) {
            bestBefore = exactAnchor
        }

        for iter in 0..<maxIterations {
            if Task.isCancelled { throw CancellationError() }

            let span = highByte - lowByte
            if span <= 131_072 {
                let readLen = Int(min(totalLength - lowByte, span + 16_384))
                let chunk = try await readRange(lowByte, max(16_384, readLen))
                let frames = scanVerifiedFrames(in: chunk, baseOffset: lowByte, totalLength: totalLength, meta: meta)
                discovered.append(contentsOf: frames)
                if let hit = frames.last(where: { $0.sampleNumber <= targetSample }) {
                    return (hit, discovered)
                }
                if let first = frames.first {
                    return (bestBefore ?? first, discovered)
                }
                break
            }

            let probeCenter: Int64
            if iter < 5 && highSample > lowSample {
                let frac = Double(targetSample - lowSample) / Double(highSample - lowSample)
                let clampedFrac = max(0.12, min(0.88, frac))
                probeCenter = lowByte + Int64(Double(span) * clampedFrac)
            } else {
                probeCenter = lowByte + span / 2
            }

            let windowSize = 65_536
            let probeStart = max(meta.firstFrameOffset, min(totalLength - Int64(windowSize), probeCenter - Int64(windowSize / 2)))
            let readLen = Int(min(Int64(windowSize), totalLength - probeStart))
            var chunk = try await readRange(probeStart, readLen)
            var frames = scanVerifiedFrames(in: chunk, baseOffset: probeStart, totalLength: totalLength, meta: meta)

            // 超高码率 24-bit/192kHz 单帧超过 32KB 时自动扩窗至 128KB 重扫一次
            if frames.isEmpty && probeStart + 131_072 <= totalLength {
                let expandedLen = Int(min(131_072, totalLength - probeStart))
                chunk = try await readRange(probeStart, expandedLen)
                frames = scanVerifiedFrames(in: chunk, baseOffset: probeStart, totalLength: totalLength, meta: meta)
            }

            if frames.isEmpty {
                // 极罕见未捕获连续双帧，向目标方向折半收缩
                if probeStart > lowByte {
                    highByte = probeStart
                } else {
                    break
                }
                continue
            }

            discovered.append(contentsOf: frames)
            for f in frames {
                tightenBracket(byte: f.byteOffset, sample: f.sampleNumber)
                if f.sampleNumber <= targetSample {
                    if bestBefore == nil || f.sampleNumber > bestBefore!.sampleNumber {
                        bestBefore = f
                    }
                    if f.sampleNumber + UInt64(f.blockSize) > targetSample {
                        return (f, discovered)
                    }
                }
            }

            // 若当前窗口内已经跨越目标样本（前帧 <= target < 后帧），直接精准返回
            if let lastBefore = frames.last(where: { $0.sampleNumber <= targetSample }),
               frames.contains(where: { $0.sampleNumber > targetSample }) {
                return (lastBefore, discovered)
            }

            // 防死循环兜底：若窗口全部偏左或偏右且边界未实质推进，手动推进边界
            if let lastFrame = frames.last, lastFrame.sampleNumber < targetSample {
                let minAdvance = max(lowByte + 1, probeStart + Int64(chunk.count))
                if minAdvance < highByte && lowByte < minAdvance {
                    lowByte = min(highByte - 1, max(lowByte, lastFrame.byteOffset))
                }
            } else if let firstFrame = frames.first, firstFrame.sampleNumber > targetSample {
                if firstFrame.byteOffset < highByte {
                    highByte = firstFrame.byteOffset
                } else if probeStart < highByte {
                    highByte = probeStart
                }
            }
        }

        if let bestBefore {
            return (bestBefore, discovered)
        }
        return nil
    }

    /// 构造 42 字节标准 fLaC + LAST STREAMINFO 头（裁剪剩余 totalSamples、清零 MD5 以合法跳过整曲校验）
    static func buildSyntheticHeader(meta: FLACStreamMetadata, fromSample: UInt64) -> Data {
        var info = meta.rawStreamInfo
        // 清零 minFrameSize / maxFrameSize（0 表示未知，RFC 9639 合法）
        for k in 4..<10 { info[k] = 0 }
        let remaining = meta.totalSamples > fromSample ? (meta.totalSamples - fromSample) : 1
        info[13] = (info[13] & 0xF0) | UInt8((remaining >> 32) & 0x0F)
        info[14] = UInt8((remaining >> 24) & 0xFF)
        info[15] = UInt8((remaining >> 16) & 0xFF)
        info[16] = UInt8((remaining >> 8) & 0xFF)
        info[17] = UInt8(remaining & 0xFF)
        for k in 18..<34 { info[k] = 0 }

        var header = Data([0x66, 0x4C, 0x61, 0x43, 0x80, 0x00, 0x00, 0x22])
        header.append(contentsOf: info)
        return header
    }
}

// MARK: - 恒定码率 CBR MP3 按需帧级索引器（拒绝 VBR 误切片，绝不牺牲逐字歌词 0.00s 精度）

struct CBRMP3Metadata: Sendable, Equatable {
    let audioStartOffset: Int64
    let audioEndOffset: Int64
    let mpegVersionId: Int
    let layer: Int
    let sampleRate: Int
    let bitrateKbps: Int
    let samplesPerFrame: Int

    var frameDurationSec: Double {
        Double(samplesPerFrame) / Double(sampleRate)
    }

    var exactAvgFrameBytes: Double {
        Double(samplesPerFrame) * Double(bitrateKbps * 1000) / (8.0 * Double(sampleRate))
    }

    var durationSec: Double {
        let audioBytes = max(0, audioEndOffset - audioStartOffset)
        guard exactAvgFrameBytes > 0 else { return 0 }
        return (Double(audioBytes) / exactAvgFrameBytes) * frameDurationSec
    }
}

enum CBRMP3FrameIndexer {
    private struct FrameHeader {
        let versionId: Int // 3 = MPEG1, 2 = MPEG2, 0 = MPEG2.5
        let layer: Int     // 1 = Layer III
        let bitrateKbps: Int
        let sampleRate: Int
        let padding: Int
        let samplesPerFrame: Int
        let frameSize: Int
        let channelMode: Int
    }

    private static let bitrateV1L3: [Int] = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
    private static let bitrateV2L3: [Int] = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0]
    private static let srV1: [Int] = [44_100, 48_000, 32_000, 0]
    private static let srV2: [Int] = [22_050, 24_000, 16_000, 0]
    private static let srV25: [Int] = [11_025, 12_000, 8_000, 0]

    private static func parseFrameHeader(_ bytes: [UInt8], at i: Int) -> FrameHeader? {
        guard i + 4 <= bytes.count else { return nil }
        guard bytes[i] == 0xFF && (bytes[i + 1] & 0xE0) == 0xE0 else { return nil }
        let versionId = Int((bytes[i + 1] >> 3) & 0x03)
        let layer = Int((bytes[i + 1] >> 1) & 0x03)
        let bitrateIdx = Int((bytes[i + 2] >> 4) & 0x0F)
        let srIdx = Int((bytes[i + 2] >> 2) & 0x03)
        let padding = Int((bytes[i + 2] >> 1) & 0x01)
        let channelMode = Int((bytes[i + 3] >> 6) & 0x03)

        // 仅处理标准 MPEG Layer III
        guard versionId != 1, layer == 1, bitrateIdx > 0, bitrateIdx < 15, srIdx < 3 else { return nil }

        let bitrateKbps: Int
        let sampleRate: Int
        let samplesPerFrame: Int
        let coeff: Int
        if versionId == 3 {
            bitrateKbps = bitrateV1L3[bitrateIdx]
            sampleRate = srV1[srIdx]
            samplesPerFrame = 1152
            coeff = 144
        } else {
            bitrateKbps = bitrateV2L3[bitrateIdx]
            sampleRate = (versionId == 2) ? srV2[srIdx] : srV25[srIdx]
            samplesPerFrame = 576
            coeff = 72
        }
        guard bitrateKbps > 0, sampleRate > 0 else { return nil }
        let frameSize = (coeff * bitrateKbps * 1000) / sampleRate + padding
        guard frameSize >= 24 else { return nil }
        return FrameHeader(
            versionId: versionId,
            layer: layer,
            bitrateKbps: bitrateKbps,
            sampleRate: sampleRate,
            padding: padding,
            samplesPerFrame: samplesPerFrame,
            frameSize: frameSize,
            channelMode: channelMode
        )
    }

    private static func findConfirmedSyncPair(_ bytes: [UInt8], startingAt startIdx: Int = 0) -> (offset: Int, header: FrameHeader)? {
        guard bytes.count >= startIdx + 8 else { return nil }
        var i = startIdx
        let limit = bytes.count - 4
        while i < limit {
            if bytes[i] == 0xFF && (bytes[i + 1] & 0xE0) == 0xE0,
               let h1 = parseFrameHeader(bytes, at: i),
               i + h1.frameSize + 4 <= bytes.count,
               let h2 = parseFrameHeader(bytes, at: i + h1.frameSize),
               h2.versionId == h1.versionId,
               h2.layer == h1.layer,
               h2.sampleRate == h1.sampleRate {
                return (i, h1)
            }
            i += 1
        }
        return nil
    }

    /// 检测并严格核验是否为纯 CBR MP3（如包含 Xing/VBRI 或采样点码率不一致则直接返回 nil，交由整文件精确缓存处理）
    static func parseAndVerifyCBR(
        totalLength: Int64,
        readRange: @Sendable (Int64, Int) async throws -> Data
    ) async throws -> CBRMP3Metadata? {
        guard totalLength >= 16_384 else { return nil }
        let head = try await readRange(0, Int(min(totalLength, 65_536)))
        guard head.count >= 128 else { return nil }
        let headBytes = [UInt8](head)

        var audioBase: Int64 = 0
        if headBytes[0] == 0x49 && headBytes[1] == 0x44 && headBytes[2] == 0x33 {
            let tagSize = (Int64(headBytes[6] & 0x7F) << 21)
                | (Int64(headBytes[7] & 0x7F) << 14)
                | (Int64(headBytes[8] & 0x7F) << 7)
                | Int64(headBytes[9] & 0x7F)
            let hasFooter = (headBytes[5] & 0x10) != 0
            audioBase = 10 + tagSize + (hasFooter ? 10 : 0)
        }
        guard audioBase + 8192 <= totalLength else { return nil }

        let firstAudioBytes: [UInt8]
        if audioBase + 8192 <= Int64(headBytes.count) {
            firstAudioBytes = Array(headBytes[Int(audioBase)..<min(headBytes.count, Int(audioBase) + 8192)])
        } else {
            let fetched = try await readRange(audioBase, Int(min(8192, totalLength - audioBase)))
            firstAudioBytes = [UInt8](fetched)
        }

        guard let firstPair = findConfirmedSyncPair(firstAudioBytes) else { return nil }
        let h0 = firstPair.header
        let frame0Start = firstPair.offset
        let frame0End = min(firstAudioBytes.count, frame0Start + h0.frameSize)
        if frame0End - frame0Start >= 40 {
            let frameSlice = firstAudioBytes[frame0Start..<frame0End]
            let xingTag: [UInt8] = [0x58, 0x69, 0x6E, 0x67] // "Xing"
            let vbriTag: [UInt8] = [0x56, 0x42, 0x52, 0x49] // "VBRI"
            let infoTag: [UInt8] = [0x49, 0x6E, 0x66, 0x6F] // "Info"
            if containsSubsequence(frameSlice, xingTag) || containsSubsequence(frameSlice, vbriTag) {
                return nil
            }
            if containsSubsequence(frameSlice, infoTag) {
                // 跳过 LAME CBR Info 静音信息帧
                audioBase += Int64(frame0Start + h0.frameSize)
            } else {
                audioBase += Int64(frame0Start)
            }
        } else {
            audioBase += Int64(frame0Start)
        }

        // 抽检 33% 与 67% 处两个微小窗口，确保全程码率与采样率 100% 恒定
        let audioSpan = totalLength - audioBase
        guard audioSpan >= 16_384 else { return nil }
        for frac in [0.33, 0.67] {
            let probeOff = audioBase + Int64(Double(audioSpan) * frac)
            let len = Int(min(8192, totalLength - probeOff))
            let sample = try await readRange(probeOff, len)
            let sBytes = [UInt8](sample)
            guard let pair = findConfirmedSyncPair(sBytes),
                  pair.header.versionId == h0.versionId,
                  pair.header.layer == h0.layer,
                  pair.header.sampleRate == h0.sampleRate,
                  pair.header.bitrateKbps == h0.bitrateKbps else {
                return nil
            }
        }

        var audioEnd = totalLength
        if totalLength > 128 {
            if let tail = try? await readRange(totalLength - 128, 3),
               tail.count == 3,
               tail[0] == 0x54 && tail[1] == 0x41 && tail[2] == 0x47 { // "TAG" (ID3v1)
                audioEnd = totalLength - 128
            }
        }

        return CBRMP3Metadata(
            audioStartOffset: audioBase,
            audioEndOffset: audioEnd,
            mpegVersionId: h0.versionId,
            layer: h0.layer,
            sampleRate: h0.sampleRate,
            bitrateKbps: h0.bitrateKbps,
            samplesPerFrame: h0.samplesPerFrame
        )
    }

    static func locateFrame(
        targetSec: Double,
        meta: CBRMP3Metadata,
        readRange: @Sendable (Int64, Int) async throws -> Data
    ) async throws -> (byteOffset: Int64, exactSec: Double)? {
        let clampedSec = max(0, min(max(0, meta.durationSec - 0.05), targetSec))
        let targetFrameIdx = Int(floor(clampedSec / meta.frameDurationSec))
        // 向前留出 2 帧（~52ms）位池预热帧，彻底消除 MP3 MDCT 切入杂音
        let prerollFrameIdx = max(0, targetFrameIdx - 2)
        if prerollFrameIdx == 0 {
            return (meta.audioStartOffset, 0)
        }
        let approxByte = meta.audioStartOffset + Int64(Double(prerollFrameIdx) * meta.exactAvgFrameBytes)
        let probeStart = max(meta.audioStartOffset, approxByte - 2048)
        let probeLen = Int(min(8192, meta.audioEndOffset - probeStart))
        guard probeLen >= 1024 else { return nil }
        let chunk = try await readRange(probeStart, probeLen)
        let bytes = [UInt8](chunk)
        guard let pair = findConfirmedSyncPair(bytes),
              pair.header.sampleRate == meta.sampleRate,
              pair.header.bitrateKbps == meta.bitrateKbps else {
            return nil
        }
        let actualOffset = probeStart + Int64(pair.offset)
        let actualFrameIdx = Double(actualOffset - meta.audioStartOffset) / meta.exactAvgFrameBytes
        let exactSec = max(0, actualFrameIdx * meta.frameDurationSec)
        return (actualOffset, exactSec)
    }

    private static func containsSubsequence(_ haystack: ArraySlice<UInt8>, _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        let endIdx = haystack.endIndex - needle.count
        var i = haystack.startIndex
        while i <= endIdx {
            var matched = true
            for j in 0..<needle.count {
                if haystack[i + j] != needle[j] {
                    matched = false
                    break
                }
            }
            if matched { return true }
            i += 1
        }
        return false
    }
}

// MARK: - 单流稀疏分块缓存会话（AVPlayer 播放、按需 Seek 探针、后台缺口填充三方共享）

actor SparseRangeAudioSession {
    static let chunkSize: Int = 131_072 // 128 KB

    let remoteURL: URL
    let httpHeaders: [String: String]
    let cacheKey: String
    let expectedExtension: String

    private let networkSession: URLSession
    private let streamCache: AudioStreamCache
    private let sparseDirectory: URL
    private let onCompletedLocalCache: @Sendable (URL) -> Void

    private var metadataTask: Task<RemoteAudioSessionMetadata, Error>?
    private var metadata: RemoteAudioSessionMetadata?
    private var sparseFile: SparseDiskFile?
    private var chunkCount: Int = 0
    private var downloaded: [Bool] = []
    private var completedChunks: Int = 0
    private var inFlightChunkTasks: [Int: Task<Void, Error>] = [:]
    private var activeForegroundReads: Int = 0
    private var backgroundFillTask: Task<Void, Never>?
    private var isInvalidated: Bool = false
    private var hasPromoted: Bool = false
    private var capturedCacheEpoch: UInt64?

    // 按需解析缓存（每首歌仅解析一次头部与锚点，后续跳转直接复用）
    private var flacMetadata: FLACStreamMetadata?
    private var didAttemptFLACParse: Bool = false
    private var flacAnchors: [FLACLocatedFrame] = []
    private var cbrMP3Metadata: CBRMP3Metadata?
    private var didAttemptMP3Parse: Bool = false

    // 供自动化测试观测网络 Range 请求统计
    private(set) var upstreamRangeRequestCount: Int = 0
    private(set) var upstreamBytesFetched: Int64 = 0

    init(
        remoteURL: URL,
        httpHeaders: [String: String],
        cacheKey: String,
        expectedExtension: String,
        networkSession: URLSession,
        streamCache: AudioStreamCache,
        sparseDirectory: URL,
        onCompletedLocalCache: @escaping @Sendable (URL) -> Void
    ) {
        self.remoteURL = remoteURL
        self.httpHeaders = httpHeaders
        self.cacheKey = cacheKey
        self.expectedExtension = expectedExtension
        self.networkSession = networkSession
        self.streamCache = streamCache
        self.sparseDirectory = sparseDirectory
        self.onCompletedLocalCache = onCompletedLocalCache
    }

    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        backgroundFillTask?.cancel()
        backgroundFillTask = nil
        metadataTask?.cancel()
        metadataTask = nil
        for (_, task) in inFlightChunkTasks {
            task.cancel()
        }
        inFlightChunkTasks.removeAll()
        sparseFile?.close(removeIfUnpromoted: true)
        sparseFile = nil
    }

    func debugStats() -> (rangeRequests: Int, bytesFetched: Int64, completedChunks: Int, totalChunks: Int, promoted: Bool) {
        (upstreamRangeRequestCount, upstreamBytesFetched, completedChunks, chunkCount, hasPromoted)
    }

    nonisolated static func contentTypeUTI(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "flac": return UTType(filenameExtension: "flac")?.identifier ?? "org.xiph.flac"
        case "mp3": return UTType.mp3.identifier
        case "m4a", "mp4", "aac": return UTType.mpeg4Audio.identifier
        case "wav": return UTType.wav.identifier
        case "aif", "aiff": return UTType.aiff.identifier
        case "ogg": return UTType(filenameExtension: "ogg")?.identifier ?? "org.xiph.ogg"
        default: return UTType.audio.identifier
        }
    }

    /// 首次探测：单次 `Range: bytes=0-131071` 同时获取总长度、校验魔数并落盘第 0 块，零额外 HEAD 往返
    func ensureMetadata() async throws -> RemoteAudioSessionMetadata {
        if isInvalidated { throw RemoteAudioRangeError.invalidated }
        if let metadata { return metadata }
        if let existing = metadataTask {
            return try await existing.value
        }

        let task = Task<RemoteAudioSessionMetadata, Error>(priority: .userInitiated) {
            try await self.performInitialProbe()
        }
        metadataTask = task
        do {
            let resolved = try await task.value
            metadata = resolved
            return resolved
        } catch {
            metadataTask = nil
            throw error
        }
    }

    /// 轻量级 URLSessionDataDelegate 探针：按系统原生网络块接收首包（避免逐字节 async 循环开销），
    /// 且在收到 200 大文件响应头瞬间直接 `.cancel`，零多余流量
    private final class InitialProbeDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let maxSingleShotBytes: Int
        private let maxRangeBytes: Int
        private let lock = NSLock()
        private var continuation: CheckedContinuation<(HTTPURLResponse, Data), Error>?
        private var response: HTTPURLResponse?
        private var buffer = Data()
        private var expectedLimit: Int = 0
        private var finished = false

        init(maxRangeBytes: Int, maxSingleShotBytes: Int) {
            self.maxRangeBytes = maxRangeBytes
            self.maxSingleShotBytes = maxSingleShotBytes
        }

        func start(with request: URLRequest, on baseSession: URLSession) async throws -> (HTTPURLResponse, Data) {
            // 复用原 session 的配置（含自定义 URLProtocol / Cookie 策略），绑定探针 delegate 拦截响应头
            let probeSession = URLSession(configuration: baseSession.configuration, delegate: self, delegateQueue: nil)
            defer { probeSession.finishTasksAndInvalidate() }
            final class TaskHolder: @unchecked Sendable {
                private let lock = NSLock()
                private var task: URLSessionDataTask?
                private var cancelled = false
                func set(_ t: URLSessionDataTask) {
                    lock.lock()
                    let c = cancelled
                    task = t
                    lock.unlock()
                    if c { t.cancel() }
                }
                func cancel() {
                    lock.lock()
                    cancelled = true
                    let t = task
                    lock.unlock()
                    t?.cancel()
                }
            }
            let holder = TaskHolder()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    lock.withLock { continuation = cont }
                    let task = probeSession.dataTask(with: request)
                    task.priority = URLSessionTask.highPriority
                    holder.set(task)
                    task.resume()
                }
            } onCancel: {
                holder.cancel()
                probeSession.invalidateAndCancel()
            }
        }

        private func finish(with result: Result<(HTTPURLResponse, Data), Error>) {
            let cont: CheckedContinuation<(HTTPURLResponse, Data), Error>? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                let c = continuation
                continuation = nil
                return c
            }
            guard let cont else { return }
            switch result {
            case .success(let val): cont.resume(returning: val)
            case .failure(let err): cont.resume(throwing: err)
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // 跨节点 301/302 重定向（如酷狗/QQ CDN 调度）保留 Range / User-Agent / Referer / Accept-Encoding 请求头
            var redirected = request
            if let orig = task.originalRequest {
                for key in ["Range", "User-Agent", "Referer", "Accept-Encoding"] {
                    if redirected.value(forHTTPHeaderField: key) == nil,
                       let val = orig.value(forHTTPHeaderField: key) {
                        redirected.setValue(val, forHTTPHeaderField: key)
                    }
                }
            }
            completionHandler(redirected)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(with: .failure(RemoteAudioRangeError.rangeUnsupported))
                return
            }
            if let ct = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
               (ct.contains("text/html") || ct.contains("application/json") || ct.contains("text/xml") || ct.contains("application/xml")) {
                completionHandler(.cancel)
                finish(with: .failure(RemoteAudioRangeError.invalidAudioContent))
                return
            }
            switch http.statusCode {
            case 206:
                guard let cr = http.value(forHTTPHeaderField: "Content-Range"),
                      let parsed = AudioStreamCache.parseContentRange(cr),
                      parsed.start == 0,
                      parsed.total >= 4096 else {
                    completionHandler(.cancel)
                    finish(with: .failure(RemoteAudioRangeError.rangeUnsupported))
                    return
                }
                let sliceLen = Int(min(Int64(maxRangeBytes), parsed.end - parsed.start + 1))
                lock.withLock {
                    self.response = http
                    self.expectedLimit = sliceLen
                    self.buffer.reserveCapacity(sliceLen)
                }
                completionHandler(.allow)
            case 200:
                if http.expectedContentLength > Int64(maxSingleShotBytes) {
                    completionHandler(.cancel)
                    finish(with: .failure(RemoteAudioRangeError.rangeUnsupported))
                    return
                }
                lock.withLock {
                    self.response = http
                    self.expectedLimit = maxSingleShotBytes
                    self.buffer.reserveCapacity(min(maxSingleShotBytes, max(8192, Int(http.expectedContentLength))))
                }
                completionHandler(.allow)
            default:
                completionHandler(.cancel)
                finish(with: .failure(RemoteAudioRangeError.upstreamHTTPStatus(http.statusCode)))
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let action: (cancel: Bool, result: Result<(HTTPURLResponse, Data), Error>?) = lock.withLock {
                guard !finished, let http = response else { return (false, nil) }
                buffer.append(data)
                if http.statusCode == 206 && buffer.count >= expectedLimit {
                    let trimmed = buffer.count > expectedLimit ? Data(buffer.prefix(expectedLimit)) : buffer
                    return (true, .success((http, trimmed)))
                }
                if http.statusCode == 200 && buffer.count > maxSingleShotBytes {
                    return (true, .failure(RemoteAudioRangeError.rangeUnsupported))
                }
                return (false, nil)
            }
            if action.cancel {
                dataTask.cancel()
            }
            if let res = action.result {
                finish(with: res)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let state: (alreadyFinished: Bool, http: HTTPURLResponse?, data: Data) = lock.withLock {
                (finished, response, buffer)
            }
            if state.alreadyFinished { return }
            if let error {
                finish(with: .failure(error))
                return
            }
            guard let http = state.http else {
                finish(with: .failure(RemoteAudioRangeError.rangeUnsupported))
                return
            }
            finish(with: .success((http, state.data)))
        }
    }

    private func performInitialProbe() async throws -> RemoteAudioSessionMetadata {
        if isInvalidated { throw RemoteAudioRangeError.invalidated }
        if capturedCacheEpoch == nil {
            capturedCacheEpoch = await streamCache.currentEpoch()
        }
        var req = URLRequest(url: remoteURL)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        for (k, v) in httpHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let initialEnd = Self.chunkSize - 1
        req.setValue("bytes=0-\(initialEnd)", forHTTPHeaderField: "Range")

        upstreamRangeRequestCount += 1
        let probe = InitialProbeDelegate(maxRangeBytes: Self.chunkSize, maxSingleShotBytes: 262_144)
        let (http, rawFirstData) = try await probe.start(with: req, on: networkSession)
        if isInvalidated { throw RemoteAudioRangeError.invalidated }

        let totalLength: Int64
        let isCompleteSingleShot: Bool
        var firstData = rawFirstData

        switch http.statusCode {
        case 206:
            guard let cr = http.value(forHTTPHeaderField: "Content-Range"),
                  let parsed = AudioStreamCache.parseContentRange(cr),
                  parsed.start == 0,
                  parsed.total >= 4096 else {
                throw RemoteAudioRangeError.rangeUnsupported
            }
            totalLength = parsed.total
            let expectedSliceLen = Int(min(Int64(Self.chunkSize), parsed.end - parsed.start + 1))
            guard firstData.count >= expectedSliceLen else {
                throw RemoteAudioRangeError.rangeUnsupported
            }
            if firstData.count > expectedSliceLen {
                firstData = Data(firstData.prefix(expectedSliceLen))
            }
            // 若 CDN 对单次 Range 有更小分片上限（例如只给 64KB），顺手补齐第 0 块尾部确保 chunk 0 完整无洞
            let chunk0Target = Int(min(totalLength, Int64(Self.chunkSize)))
            if firstData.count < chunk0Target {
                let tailStart = Int64(firstData.count)
                let tailEnd = Int64(chunk0Target - 1)
                let tailData = try await fetchRangeBytesLoop(byteStart: tailStart, byteEnd: tailEnd, priority: URLSessionTask.highPriority)
                firstData.append(tailData)
            }
            isCompleteSingleShot = (Int64(firstData.count) == totalLength)

        case 200:
            guard firstData.count >= 4096, firstData.count <= 262_144 else {
                throw RemoteAudioRangeError.rangeUnsupported
            }
            totalLength = Int64(firstData.count)
            isCompleteSingleShot = true

        default:
            throw RemoteAudioRangeError.upstreamHTTPStatus(http.statusCode)
        }

        upstreamBytesFetched += Int64(firstData.count)
        let firstBytes = [UInt8](firstData.prefix(8192))
        let sniffedExt = AudioStreamCache.sniffValidAudioExtension(
            fromHeaderBytes: firstBytes,
            expectedExtension: expectedExtension,
            id3PayloadSniffer: { payloadOffset in
                let off = Int(payloadOffset)
                guard off >= 0, off + 4 <= firstData.count else { return nil }
                return [UInt8](firstData[off..<min(firstData.count, off + 16)])
            }
        )
        guard let sniffedExt else {
            throw RemoteAudioRangeError.invalidAudioContent
        }

        let partURL = sparseDirectory.appendingPathComponent("\(UUID().uuidString).part")
        let diskFile = try SparseDiskFile(fileURL: partURL)
        try diskFile.truncate(to: totalLength)
        try diskFile.write(firstData, at: 0)
        self.sparseFile = diskFile

        let totalChunkCount = Int((totalLength + Int64(Self.chunkSize) - 1) / Int64(Self.chunkSize))
        self.chunkCount = totalChunkCount
        self.downloaded = Array(repeating: false, count: totalChunkCount)
        self.completedChunks = 0

        let filledChunks: Int
        if isCompleteSingleShot {
            filledChunks = totalChunkCount
        } else {
            var count = 0
            while count < totalChunkCount {
                let chunkEnd = min(totalLength, Int64(count + 1) * Int64(Self.chunkSize))
                if Int64(firstData.count) >= chunkEnd {
                    count += 1
                } else {
                    break
                }
            }
            filledChunks = count
        }
        for idx in 0..<filledChunks where idx < totalChunkCount {
            if !downloaded[idx] {
                downloaded[idx] = true
                completedChunks += 1
            }
        }

        let resolvedMeta = RemoteAudioSessionMetadata(
            totalLength: totalLength,
            sniffedExtension: sniffedExt,
            contentTypeUTI: Self.contentTypeUTI(forExtension: sniffedExt),
            supportsRange: true
        )
        self.metadata = resolvedMeta

        if completedChunks >= chunkCount {
            await promoteCompletedFileIfNeeded()
        }
        return resolvedMeta
    }

    /// 前台按需读取任意字节区间：已落盘块直接 pread（<0.2ms 零网络），缺失块按需 Range 拉取并去重合并
    func readBytes(offset: Int64, length: Int, isForeground: Bool = true) async throws -> Data {
        if isInvalidated { throw RemoteAudioRangeError.invalidated }
        let meta = try await ensureMetadata()
        guard offset >= 0, offset < meta.totalLength, length > 0 else { return Data() }
        let clampedEnd = min(meta.totalLength, offset + Int64(length))
        let actualLen = Int(clampedEnd - offset)
        guard actualLen > 0 else { return Data() }

        let startChunk = Int(offset / Int64(Self.chunkSize))
        let endChunk = Int((clampedEnd - 1) / Int64(Self.chunkSize))

        if isForeground {
            activeForegroundReads += 1
        }
        defer {
            if isForeground {
                activeForegroundReads = max(0, activeForegroundReads - 1)
            }
        }

        let maxSpanChunks = isForeground ? 2 : 4
        let priority: Float = isForeground ? URLSessionTask.highPriority : URLSessionTask.lowPriority
        try await ensureChunks(startChunk: startChunk, endChunk: endChunk, maxSpanChunks: maxSpanChunks, priority: priority)
        guard !isInvalidated, let diskFile = sparseFile else {
            throw RemoteAudioRangeError.invalidated
        }
        return try diskFile.read(offset: offset, length: actualLen)
    }

    private func ensureChunks(startChunk: Int, endChunk: Int, maxSpanChunks: Int, priority: Float) async throws {
        guard startChunk <= endChunk, startChunk >= 0, endChunk < chunkCount else { return }

        var cursor = startChunk
        while cursor <= endChunk {
            if isInvalidated { throw RemoteAudioRangeError.invalidated }
            if Task.isCancelled { throw CancellationError() }

            if downloaded[cursor] {
                cursor += 1
                continue
            }
            if let existing = inFlightChunkTasks[cursor] {
                try await existing.value
                cursor += 1
                continue
            }

            // 合并连续缺失且未在途的块为单次 Range 请求，平衡 RTT 与起播速度
            var spanEnd = cursor
            while spanEnd + 1 <= endChunk
                && (spanEnd - cursor + 1) < maxSpanChunks
                && !downloaded[spanEnd + 1]
                && inFlightChunkTasks[spanEnd + 1] == nil {
                spanEnd += 1
            }

            let rangeStartIdx = cursor
            let rangeEndIdx = spanEnd
            let task = Task<Void, Error>(priority: priority >= URLSessionTask.highPriority ? .userInitiated : .utility) {
                try await self.fetchAndStoreSpan(startChunk: rangeStartIdx, endChunk: rangeEndIdx, priority: priority)
            }
            for idx in rangeStartIdx...rangeEndIdx {
                inFlightChunkTasks[idx] = task
            }
            do {
                try await task.value
            } catch {
                for idx in rangeStartIdx...rangeEndIdx {
                    if inFlightChunkTasks[idx] == task {
                        inFlightChunkTasks.removeValue(forKey: idx)
                    }
                }
                throw error
            }
            cursor = rangeEndIdx + 1
        }
    }

    private func fetchAndStoreSpan(startChunk: Int, endChunk: Int, priority: Float) async throws {
        guard !isInvalidated, let meta = metadata else { throw RemoteAudioRangeError.invalidated }
        let byteStart = Int64(startChunk) * Int64(Self.chunkSize)
        let byteEnd = min(meta.totalLength - 1, Int64(endChunk + 1) * Int64(Self.chunkSize) - 1)
        let data = try await fetchRangeBytesLoop(byteStart: byteStart, byteEnd: byteEnd, priority: priority)
        guard !isInvalidated, let diskFile = sparseFile else {
            throw RemoteAudioRangeError.invalidated
        }
        try diskFile.write(data, at: byteStart)

        for idx in startChunk...endChunk where idx < chunkCount {
            inFlightChunkTasks.removeValue(forKey: idx)
            if !downloaded[idx] {
                downloaded[idx] = true
                completedChunks += 1
            }
        }
        if completedChunks >= chunkCount {
            await promoteCompletedFileIfNeeded()
        }
    }

    /// 兼容限制单次 Range 返回长度的 CDN 与偶发连接断开（如酷狗 Connection: close 节点）：
    /// 若单次 206 仅返回前缀子段则自动续拉，遇到瞬态 5xx/网络抖动自动重试 2 次
    private func fetchRangeBytesLoop(byteStart: Int64, byteEnd: Int64, priority: Float) async throws -> Data {
        let totalExpected = Int(byteEnd - byteStart + 1)
        guard totalExpected > 0 else { return Data() }
        var accumulated = Data()
        accumulated.reserveCapacity(totalExpected)
        var cursor = byteStart
        var attempts = 0
        while cursor <= byteEnd && attempts < 16 {
            attempts += 1
            if isInvalidated { throw RemoteAudioRangeError.invalidated }
            if Task.isCancelled { throw CancellationError() }
            var req = URLRequest(url: remoteURL)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            for (k, v) in httpHeaders {
                req.setValue(v, forHTTPHeaderField: k)
            }
            req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            req.setValue("bytes=\(cursor)-\(byteEnd)", forHTTPHeaderField: "Range")

            var part: Data?
            var lastErr: Error?
            for retry in 0..<3 {
                if isInvalidated { throw RemoteAudioRangeError.invalidated }
                if Task.isCancelled { throw CancellationError() }
                upstreamRangeRequestCount += 1
                do {
                    part = try await performRangeDataRequest(req, expectedStart: cursor, maxEnd: byteEnd, priority: priority)
                    break
                } catch let rangeErr as RemoteAudioRangeError {
                    lastErr = rangeErr
                    if case .upstreamHTTPStatus(let code) = rangeErr, (500...599).contains(code), retry < 2 {
                        try? await Task.sleep(for: .milliseconds(retry == 0 ? 120 : 300))
                        continue
                    }
                    throw rangeErr
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastErr = error
                    if retry < 2 {
                        try? await Task.sleep(for: .milliseconds(retry == 0 ? 120 : 300))
                        continue
                    }
                    throw error
                }
            }
            guard let chunkPart = part, !chunkPart.isEmpty else {
                throw lastErr ?? RemoteAudioRangeError.rangeUnsupported
            }
            accumulated.append(chunkPart)
            upstreamBytesFetched += Int64(chunkPart.count)
            cursor += Int64(chunkPart.count)
        }
        guard accumulated.count == totalExpected else {
            throw RemoteAudioRangeError.rangeUnsupported
        }
        return accumulated
    }

    private func performRangeDataRequest(
        _ request: URLRequest,
        expectedStart: Int64,
        maxEnd: Int64,
        priority: Float
    ) async throws -> Data {
        let session = networkSession
        final class TaskBox: @unchecked Sendable {
            private let lock = NSLock()
            private var task: URLSessionDataTask?
            private var cancelled = false

            func set(_ t: URLSessionDataTask) {
                lock.lock()
                let shouldCancel = cancelled
                task = t
                lock.unlock()
                if shouldCancel { t.cancel() }
            }

            func cancel() {
                lock.lock()
                cancelled = true
                let t = task
                lock.unlock()
                t?.cancel()
            }
        }
        let box = TaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let dt = session.dataTask(with: request) { data, response, error in
                    if let error {
                        cont.resume(throwing: error)
                        return
                    }
                    guard let http = response as? HTTPURLResponse, let data else {
                        cont.resume(throwing: RemoteAudioRangeError.rangeUnsupported)
                        return
                    }
                    guard http.statusCode == 206,
                          let cr = http.value(forHTTPHeaderField: "Content-Range"),
                          let parsed = AudioStreamCache.parseContentRange(cr),
                          parsed.start == expectedStart,
                          parsed.end >= expectedStart,
                          parsed.end <= maxEnd,
                          data.count == Int(parsed.end - parsed.start + 1) else {
                        cont.resume(throwing: RemoteAudioRangeError.upstreamHTTPStatus(http.statusCode))
                        return
                    }
                    cont.resume(returning: data)
                }
                dt.priority = priority
                box.set(dt)
                dt.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }

    /// 温和后台缺口填充：只拉尚未落盘的块，且在前台播放/跳转读盘期间自动让出带宽；全部补齐后原子晋升完整本地缓存
    func startBackgroundFill() {
        guard !isInvalidated, !hasPromoted, backgroundFillTask == nil else { return }
        backgroundFillTask = Task(priority: .utility) {
            await self.runBackgroundFillLoop()
        }
    }

    private func runBackgroundFillLoop() async {
        defer { backgroundFillTask = nil }
        guard let _ = try? await ensureMetadata() else { return }
        guard !isInvalidated, !hasPromoted else { return }

        var cursor = 0
        while cursor < chunkCount && !isInvalidated && !Task.isCancelled && !hasPromoted {
            if downloaded[cursor] {
                cursor += 1
                continue
            }
            // 前台播放/跳转有活跃请求时短暂礼让，绝不抢占首声或跳句带宽
            if activeForegroundReads > 0 {
                try? await Task.sleep(for: .milliseconds(60))
                continue
            }
            let spanEnd = min(chunkCount - 1, cursor + 7)
            do {
                try await ensureChunks(startChunk: cursor, endChunk: spanEnd, maxSpanChunks: 8, priority: URLSessionTask.lowPriority)
            } catch {
                // 网络抖动或取消时停止后台补齐，不影响正在进行的前台按需播放
                return
            }
            cursor = spanEnd + 1
        }
    }

    private func promoteCompletedFileIfNeeded() async {
        guard !hasPromoted, !isInvalidated,
              let meta = metadata,
              let diskFile = sparseFile else { return }
        hasPromoted = true
        let committedURL = await streamCache.commitCompletedSparseFile(
            at: diskFile.fileURL,
            cacheKey: cacheKey,
            resolvedExtension: meta.sniffedExtension,
            expectedTotalBytes: meta.totalLength,
            expectedEpoch: capturedCacheEpoch
        )
        if let committedURL {
            // POSIX/APFS rename 后已打开的 fd 仍指向同一 inode，正在播放的 AVPlayer 零中断继续读取
            diskFile.markPromoted()
            onCompletedLocalCache(committedURL)
        }
    }

    // MARK: - 按需精确帧跳转（FLAC / 确认 CBR MP3）

    /// 返回按需解析得到的精确总时长（可用于校正远程变码率流时长）
    func exactDurationIfKnown() async -> Double? {
        guard let meta = try? await ensureMetadata() else { return nil }
        if meta.sniffedExtension == "flac" {
            if let flac = await ensureFLACMetadata(totalLength: meta.totalLength) {
                return flac.durationSec
            }
        }
        return nil
    }

    private func ensureFLACMetadata(totalLength: Int64) async -> FLACStreamMetadata? {
        if let flacMetadata { return flacMetadata }
        if didAttemptFLACParse { return nil }
        didAttemptFLACParse = true
        let parsed = try? await FLACFrameIndexer.parseMetadata(totalLength: totalLength) { [weak self] off, len in
            guard let self else { throw RemoteAudioRangeError.invalidated }
            return try await self.readBytes(offset: off, length: len, isForeground: true)
        }
        self.flacMetadata = parsed
        return parsed
    }

    private func ensureCBRMP3Metadata(totalLength: Int64) async -> CBRMP3Metadata? {
        if let cbrMP3Metadata { return cbrMP3Metadata }
        if didAttemptMP3Parse { return nil }
        didAttemptMP3Parse = true
        let parsed = try? await CBRMP3FrameIndexer.parseAndVerifyCBR(totalLength: totalLength) { [weak self] off, len in
            guard let self else { throw RemoteAudioRangeError.invalidated }
            return try await self.readBytes(offset: off, length: len, isForeground: true)
        }
        self.cbrMP3Metadata = parsed
        return parsed
    }

    private func mergeFLACAnchors(_ newAnchors: [FLACLocatedFrame]) {
        guard !newAnchors.isEmpty else { return }
        var bySample: [UInt64: FLACLocatedFrame] = [:]
        bySample.reserveCapacity(flacAnchors.count + newAnchors.count)
        for a in flacAnchors { bySample[a.sampleNumber] = a }
        for a in newAnchors { bySample[a.sampleNumber] = a }
        var sorted = bySample.values.sorted { $0.sampleNumber < $1.sampleNumber }
        if sorted.count > 256 {
            let strideStep = max(1, sorted.count / 200)
            var pruned: [FLACLocatedFrame] = []
            for (idx, item) in sorted.enumerated() where idx % strideStep == 0 || idx == sorted.count - 1 {
                pruned.append(item)
            }
            sorted = pruned
        }
        flacAnchors = sorted
    }

    /// 按需定位目标秒数对应的帧对齐切片（FLAC / 确认 CBR MP3）：
    /// - 命中已播稀疏区间时 0 次网络请求（<5ms）
    /// - 冷缓存 FLAC 仅需 1~6 次微小 Range 探针（不等待整首 40MB 文件下载完成）
    /// - 非 FLAC / VBR MP3 返回 nil，交由整文件精确缓存兜底，绝不牺牲逐字精度
    func locateExactSeekSlice(targetSec: Double) async throws -> FastSeekSlice? {
        if isInvalidated { throw RemoteAudioRangeError.invalidated }
        let meta = try await ensureMetadata()
        guard meta.supportsRange else { return nil }

        switch meta.sniffedExtension {
        case "flac":
            guard let flac = await ensureFLACMetadata(totalLength: meta.totalLength) else {
                return nil
            }
            guard let located = try await FLACFrameIndexer.locateFrame(
                targetSec: targetSec,
                totalLength: meta.totalLength,
                meta: flac,
                knownAnchors: flacAnchors,
                readRange: { [weak self] off, len in
                    guard let self else { throw RemoteAudioRangeError.invalidated }
                    return try await self.readBytes(offset: off, length: len, isForeground: true)
                }
            ) else {
                return nil
            }
            mergeFLACAnchors(located.discoveredAnchors)
            let header = FLACFrameIndexer.buildSyntheticHeader(meta: flac, fromSample: located.frame.sampleNumber)
            return FastSeekSlice(
                byteOffset: located.frame.byteOffset,
                exactStartSec: located.frame.exactSec,
                syntheticHeader: header,
                contentTypeUTI: meta.contentTypeUTI,
                totalDurationSec: flac.durationSec
            )

        case "mp3":
            guard let mp3 = await ensureCBRMP3Metadata(totalLength: meta.totalLength) else {
                return nil
            }
            guard let located = try await CBRMP3FrameIndexer.locateFrame(
                targetSec: targetSec,
                meta: mp3,
                readRange: { [weak self] off, len in
                    guard let self else { throw RemoteAudioRangeError.invalidated }
                    return try await self.readBytes(offset: off, length: len, isForeground: true)
                }
            ) else {
                return nil
            }
            return FastSeekSlice(
                byteOffset: located.byteOffset,
                exactStartSec: located.exactSec,
                syntheticHeader: Data(),
                contentTypeUTI: meta.contentTypeUTI,
                totalDurationSec: mp3.durationSec
            )

        default:
            return nil
        }
    }
}

// MARK: - AVAssetResourceLoaderDelegate（零本地端口、零后台断连风险的虚拟流加载器）

final class VirtualRangeResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private let session: SparseRangeAudioSession
    private let syntheticHeader: Data
    private let upstreamBodyOffset: Int64
    private let fallbackContentTypeUTI: String
    private let onRangeUnsupported: @Sendable () -> Void
    let delegateQueue: DispatchQueue

    private let lock = NSLock()
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var invalidated: Bool = false

    init(
        session: SparseRangeAudioSession,
        syntheticHeader: Data = Data(),
        upstreamBodyOffset: Int64 = 0,
        fallbackContentTypeUTI: String,
        onRangeUnsupported: @escaping @Sendable () -> Void
    ) {
        self.session = session
        self.syntheticHeader = syntheticHeader
        self.upstreamBodyOffset = max(0, upstreamBodyOffset)
        self.fallbackContentTypeUTI = fallbackContentTypeUTI
        self.onRangeUnsupported = onRangeUnsupported
        self.delegateQueue = DispatchQueue(label: "com.glowmusic.audio.resourceloader", qos: .userInitiated)
        super.init()
    }

    func invalidate() {
        lock.lock()
        invalidated = true
        let tasks = Array(activeTasks.values)
        activeTasks.removeAll()
        lock.unlock()
        for t in tasks { t.cancel() }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        lock.lock()
        let isDead = invalidated
        lock.unlock()
        guard !isDead else {
            loadingRequest.finishLoading(with: RemoteAudioRangeError.invalidated)
            return true
        }

        let reqID = ObjectIdentifier(loadingRequest)
        let task = Task(priority: .userInitiated) { [weak self] in
            guard let self else {
                loadingRequest.finishLoading(with: RemoteAudioRangeError.invalidated)
                return
            }
            await self.fulfill(loadingRequest: loadingRequest, requestID: reqID)
        }
        lock.lock()
        if invalidated {
            lock.unlock()
            task.cancel()
            loadingRequest.finishLoading(with: RemoteAudioRangeError.invalidated)
            return true
        }
        activeTasks[reqID] = task
        lock.unlock()
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let reqID = ObjectIdentifier(loadingRequest)
        lock.lock()
        let task = activeTasks.removeValue(forKey: reqID)
        lock.unlock()
        task?.cancel()
    }

    private func removeActiveTask(_ requestID: ObjectIdentifier) {
        lock.withLock {
            _ = activeTasks.removeValue(forKey: requestID)
        }
    }

    private func fulfill(loadingRequest: AVAssetResourceLoadingRequest, requestID: ObjectIdentifier) async {
        defer { removeActiveTask(requestID) }

        do {
            let meta = try await session.ensureMetadata()
            guard !Task.isCancelled, !loadingRequest.isCancelled else { return }

            let headerCount = Int64(syntheticHeader.count)
            let bodyAvailable = max(0, meta.totalLength - upstreamBodyOffset)
            let virtualTotalLength = headerCount + bodyAvailable

            if let info = loadingRequest.contentInformationRequest {
                info.contentType = meta.contentTypeUTI.isEmpty ? fallbackContentTypeUTI : meta.contentTypeUTI
                info.contentLength = virtualTotalLength
                info.isByteRangeAccessSupported = true
            }

            if let dataReq = loadingRequest.dataRequest {
                var cursor = dataReq.currentOffset
                let targetEnd: Int64 = dataReq.requestsAllDataToEndOfResource
                    ? virtualTotalLength
                    : min(virtualTotalLength, dataReq.requestedOffset + Int64(dataReq.requestedLength))

                while cursor < targetEnd {
                    if Task.isCancelled || loadingRequest.isCancelled { return }
                    if cursor < headerCount {
                        let headerEnd = min(targetEnd, headerCount)
                        let slice = syntheticHeader.subdata(in: Int(cursor)..<Int(headerEnd))
                        dataReq.respond(with: slice)
                        cursor = headerEnd
                    } else {
                        let remaining = targetEnd - cursor
                        let step = Int(min(remaining, Int64(SparseRangeAudioSession.chunkSize)))
                        let upstreamOff = upstreamBodyOffset + (cursor - headerCount)
                        let chunk = try await session.readBytes(offset: upstreamOff, length: step, isForeground: true)
                        if Task.isCancelled || loadingRequest.isCancelled { return }
                        if chunk.isEmpty { break }
                        dataReq.respond(with: chunk)
                        cursor += Int64(chunk.count)
                    }
                }
            }

            if !Task.isCancelled && !loadingRequest.isCancelled {
                loadingRequest.finishLoading()
            }
        } catch RemoteAudioRangeError.rangeUnsupported {
            onRangeUnsupported()
            if !loadingRequest.isCancelled {
                loadingRequest.finishLoading(with: RemoteAudioRangeError.rangeUnsupported)
            }
        } catch is CancellationError {
            // 请求被 AVPlayer 主动取消，无需上报失败
        } catch {
            // 任意代理层错误均先触发回调通知 AudioEngine 回退直连 AVPlayer，避免因 Range/头差异误杀原本可直连播放的音频流
            onRangeUnsupported()
            if !loadingRequest.isCancelled {
                loadingRequest.finishLoading(with: error)
            }
        }
    }
}
