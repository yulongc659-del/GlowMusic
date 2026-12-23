import CommonCrypto
import CryptoKit
import Foundation
import zlib

/// 原生多源歌词加解密、解压与文本规范化工具集：
/// - QQ 音乐 QRC 专属非标准 3DES + zlib 解密
/// - 酷狗音乐 KRC XOR + zlib 解密
/// - 网易云音乐 EAPI (MD5 + AES-128-ECB) 加密
/// - 系统原生繁简转换、HTML/XML 实体解码与 UTF-8/GBK 容错解析
enum NativeLyricsCrypto {
    private static let maxOutputBytes = 2 * 1024 * 1024
    private static let qrcKey: [UInt8] = Array("!@#)(*$%123ZXC!@!@#)(NHL".utf8)
    private static let krcKey: [UInt8] = [
        0x40, 0x47, 0x61, 0x77, 0x5E, 0x32, 0x74, 0x47,
        0x51, 0x36, 0x31, 0x2D, 0xCE, 0xD2, 0x6E, 0x69,
    ]

    // MARK: - 繁简转换与实体解码

    /// 检测文本中是否包含日文假名（平假名 / 片假名），用于繁简转换时自动保护日文汉字不被误改
    static func containsJapaneseKana(_ value: String) -> Bool {
        value.unicodeScalars.contains { s in
            (0x3040...0x309F).contains(s.value) || (0x30A0...0x30FF).contains(s.value)
        }
    }

    /// 使用系统 ICU Traditional-Simplified 转换表将繁体中文规范化为简体中文
    static func toSimplifiedChinese(_ value: String) -> String {
        guard !value.isEmpty else { return "" }
        guard value.unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) }) else {
            return value
        }
        return value.applyingTransform(StringTransform(rawValue: "Traditional-Simplified"), reverse: false) ?? value
    }

    /// 使用系统 ICU Simplified-Traditional 转换表按上下文语义将简体中文转为繁体中文
    static func toTraditionalChinese(_ value: String) -> String {
        guard !value.isEmpty else { return "" }
        guard value.unicodeScalars.contains(where: { (0x3400...0x9FFF).contains($0.value) || (0xF900...0xFAFF).contains($0.value) }) else {
            return value
        }
        return value.applyingTransform(StringTransform(rawValue: "Simplified-Traditional"), reverse: false) ?? value
    }

    /// 通用繁简转换入口（自动避开含日文假名的日文原文）
    static func convertChineseScript(_ value: String, mode: ChineseScriptMode, protectJapanese: Bool = true) -> String {
        guard mode != .original, !value.isEmpty else { return value }
        if protectJapanese && containsJapaneseKana(value) {
            return value
        }
        switch mode {
        case .original: return value
        case .simplified: return toSimplifiedChinese(value)
        case .traditional: return toTraditionalChinese(value)
        }
    }

    @inline(__always)
    private static func isCJKHanScalar(_ scalar: UnicodeScalar) -> Bool {
        (0x3400...0x9FFF).contains(scalar.value) || (0xF900...0xFAFF).contains(scalar.value)
    }

    /// 剥离 TTML/LRC/QRC/KRC/YRC 标签与时间戳，提取纯文本用于繁简识别（同时解码酷狗 KRC 内嵌的 `[language:...]` 译文）
    private static func extractPlainLyricSample(_ raw: String, isTtml: Bool) -> String {
        guard !raw.isEmpty else { return "" }
        var extraKrcTranslations: [String] = []
        if !isTtml, let langRange = raw.range(of: #"\[language:([A-Za-z0-9+/=\s]+)\]"#, options: .regularExpression) {
            let tag = String(raw[langRange])
            let b64 = tag
                .replacingOccurrences(of: "[language:", with: "")
                .replacingOccurrences(of: "]", with: "")
                .replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
            if let decoded = Data(base64Encoded: b64),
               let obj = try? JSONSerialization.jsonObject(with: decoded) as? [String: Any],
               let axes = obj["content"] as? [[String: Any]] {
                for axis in axes where (axis["type"] as? Int) == 1 {
                    if let rows = axis["lyricContent"] as? [[String]] {
                        let joined = rows.prefix(40).map { $0.joined() }.joined(separator: " ")
                        if !joined.isEmpty { extraKrcTranslations.append(joined) }
                    }
                }
            }
        }
        var text = raw
        if isTtml || text.contains("<tt") || text.contains("</p>") {
            text = text.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
            text = decodeEntities(text)
        } else {
            text = text.replacingOccurrences(of: #"\[[^\]]*\]"#, with: " ", options: .regularExpression)
            text = text.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
            text = text.replacingOccurrences(of: #"\(\d+,\d+(?:,\d+)?\)"#, with: "", options: .regularExpression)
        }
        if !extraKrcTranslations.isEmpty {
            text += "\n" + extraKrcTranslations.joined(separator: "\n")
        }
        return text
    }

    /// 自动检测默认歌词（含中文翻译，日文原词自动跳过仅检翻译）与曲目标题的繁简形态
    static func detectDefaultChineseScript(
        lyricContent: String,
        format: LyricFormat,
        translationLrc: String?,
        fallbackMetadata: String = ""
    ) -> DetectedChineseScript {
        var chunks: [String] = []
        let mainPlain = extractPlainLyricSample(lyricContent, isTtml: format == .ttml)
        if !mainPlain.isEmpty && !containsJapaneseKana(mainPlain) {
            chunks.append(mainPlain)
        }
        if let trans = translationLrc, !trans.isEmpty {
            let transPlain = extractPlainLyricSample(trans, isTtml: false)
            if !transPlain.isEmpty && !containsJapaneseKana(transPlain) {
                chunks.append(transPlain)
            }
        }

        let joinedLyrics = chunks.joined(separator: "\n")
        let source: String
        if joinedLyrics.unicodeScalars.contains(where: isCJKHanScalar) {
            source = joinedLyrics
        } else if !fallbackMetadata.isEmpty,
                  !containsJapaneseKana(fallbackMetadata),
                  fallbackMetadata.unicodeScalars.contains(where: isCJKHanScalar) {
            source = fallbackMetadata
        } else {
            return .none
        }

        // 取前 ~800 个非空白字符作语义样本（保留词组上下文同时保证亚毫秒级开销）
        var sample = ""
        sample.reserveCapacity(820)
        var nonSpaceCount = 0
        for ch in source {
            if ch.isNewline {
                if !sample.isEmpty && sample.last != " " {
                    sample.append(" ")
                }
                continue
            }
            sample.append(ch)
            if !ch.isWhitespace {
                nonSpaceCount += 1
                if nonSpaceCount >= 800 { break }
            }
        }

        let simplified = toSimplifiedChinese(sample)
        let traditional = toTraditionalChinese(sample)
        let origChars = Array(sample)
        let simpChars = Array(simplified)
        let tradChars = Array(traditional)

        var tradMarkers = 0
        var simpMarkers = 0
        let countSimp = min(origChars.count, simpChars.count)
        for i in 0..<countSimp {
            let ch = origChars[i]
            guard ch.unicodeScalars.contains(where: isCJKHanScalar) else { continue }
            if ch != simpChars[i] {
                tradMarkers += 1
            }
        }
        let countTrad = min(origChars.count, tradChars.count)
        for i in 0..<countTrad {
            let ch = origChars[i]
            guard ch.unicodeScalars.contains(where: isCJKHanScalar) else { continue }
            if ch != tradChars[i] {
                simpMarkers += 1
            }
        }

        if tradMarkers > simpMarkers {
            return .traditional
        }
        return .simplified
    }

    /// 仅转换 TTML XML 标签之外的纯文本节点（保留全部 XML 标签、属性与时间戳，供 WebGL2 兼容后端使用）
    static func convertTtmlTextNodes(_ xml: String, mode: ChineseScriptMode) -> String {
        guard mode != .original, !xml.isEmpty else { return xml }
        // 若整首 TTML 正文包含日文假名，跳过转换原文，避免破坏日文汉字
        let plain = xml.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        if containsJapaneseKana(plain) {
            return xml
        }
        guard let regex = try? NSRegularExpression(pattern: #">([^<]+)<"#, options: []) else {
            return xml
        }
        let ns = xml as NSString
        let matches = regex.matches(in: xml, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return xml }
        var out = ""
        out.reserveCapacity(xml.count)
        var last = 0
        for m in matches {
            let r = m.range(at: 1)
            if r.location > last {
                out += ns.substring(with: NSRange(location: last, length: r.location - last))
            }
            let text = ns.substring(with: r)
            out += convertChineseScript(text, mode: mode, protectJapanese: true)
            last = r.location + r.length
        }
        if last < ns.length {
            out += ns.substring(from: last)
        }
        return out
    }

    static func decodeEntities(_ value: String) -> String {
        guard value.contains("&") else { return value }
        let named: [String: String] = [
            "amp": "&",
            "lt": "<",
            "gt": ">",
            "quot": "\"",
            "apos": "'",
            "nbsp": " ",
        ]
        guard let regex = try? NSRegularExpression(
            pattern: #"&(#x[0-9a-f]+|#\d+|amp|lt|gt|quot|apos|nbsp);"#,
            options: [.caseInsensitive]
        ) else {
            return value
        }
        let ns = value as NSString
        let matches = regex.matches(in: value, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return value }

        var result = ""
        var lastIdx = 0
        for m in matches {
            if m.range.location > lastIdx {
                result += ns.substring(with: NSRange(location: lastIdx, length: m.range.location - lastIdx))
            }
            let key = ns.substring(with: m.range(at: 1)).lowercased()
            if let mapped = named[key] {
                result += mapped
            } else if key.hasPrefix("#x"), let point = UInt32(key.dropFirst(2), radix: 16),
                      let scalar = UnicodeScalar(point) {
                result.unicodeScalars.append(scalar)
            } else if key.hasPrefix("#"), let point = UInt32(key.dropFirst(1), radix: 10),
                      let scalar = UnicodeScalar(point) {
                result.unicodeScalars.append(scalar)
            } else {
                result += ns.substring(with: m.range)
            }
            lastIdx = m.range.location + m.range.length
        }
        if lastIdx < ns.length {
            result += ns.substring(from: lastIdx)
        }
        return result
    }

    static func escapeXml(_ str: String) -> String {
        str.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func cleanSongText(_ value: String) -> String {
        let stripped = value.replacingOccurrences(of: #"<[^>]*>"#, with: "", options: .regularExpression)
        return decodeEntities(stripped).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 优先按 UTF-8 解析文本，失败时回退 GB18030/GBK（适配 QQ 音乐老接口）
    static func decodeTextUTF8OrGBK(_ data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8.hasPrefix("\u{FEFF}") ? String(utf8.dropFirst()) : utf8
        }
        let gbkEnc = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        if let gbk = String(data: data, encoding: String.Encoding(rawValue: gbkEnc)) {
            return gbk.hasPrefix("\u{FEFF}") ? String(gbk.dropFirst()) : gbk
        }
        return nil
    }

    // MARK: - zlib 解压（完整支持 zlib header 与尾部块对齐零填充）

    static func inflateZlib(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        var stream = z_stream()
        let initStatus = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { return nil }
        defer { inflateEnd(&stream) }

        let chunkSize = 16384
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let status: Int32 = data.withUnsafeBytes { rawPtr in
            guard let base = rawPtr.bindMemory(to: Bytef.self).baseAddress else { return Z_DATA_ERROR }
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: base)
            stream.avail_in = uInt(data.count)

            while true {
                let ret: Int32 = buffer.withUnsafeMutableBufferPointer { bufPtr in
                    stream.next_out = bufPtr.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return zlib.inflate(&stream, Z_NO_FLUSH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    if output.count + produced > maxOutputBytes {
                        return Z_BUF_ERROR
                    }
                    output.append(buffer, count: produced)
                }
                if ret == Z_STREAM_END {
                    return Z_STREAM_END
                }
                if ret != Z_OK {
                    return ret
                }
                if stream.avail_in == 0 && produced == 0 {
                    return Z_DATA_ERROR
                }
            }
        }
        return (status == Z_STREAM_END || (status == Z_OK && !output.isEmpty)) ? output : nil
    }

    // MARK: - 酷狗 KRC 解密

    static func decodeKrc(base64 encoded: String) -> String? {
        let cleaned = encoded.replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
        guard cleaned.count <= maxOutputBytes * 2,
              let raw = Data(base64Encoded: cleaned),
              raw.count > 4 else {
            return nil
        }
        // 校验 "krc1" 魔数头部
        let header = [UInt8](raw.prefix(4))
        guard header == [0x6B, 0x72, 0x63, 0x31] else { return nil }

        var payload = [UInt8](raw.dropFirst(4))
        for i in 0..<payload.count {
            payload[i] ^= krcKey[i % krcKey.count]
        }
        guard let inflated = inflateZlib(Data(payload)) else { return nil }
        return String(data: inflated, encoding: .utf8)
    }

    // MARK: - 网易云 EAPI (MD5 + AES-128-ECB)

    static func md5Hex(_ value: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(value.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func aesEcbEncryptHex(_ plaintext: String, key: String = "e82ckenh8dichen8") -> String? {
        let plainData = Data(plaintext.utf8)
        let keyData = Data(key.utf8)
        let bufferSize = plainData.count + kCCBlockSizeAES128
        var outBytes = [UInt8](repeating: 0, count: bufferSize)
        var outLen: size_t = 0

        let status = keyData.withUnsafeBytes { keyPtr in
            plainData.withUnsafeBytes { plainPtr in
                CCCrypt(
                    CCOperation(kCCEncrypt),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionPKCS7Padding | kCCOptionECBMode),
                    keyPtr.baseAddress,
                    keyData.count,
                    nil,
                    plainPtr.baseAddress,
                    plainData.count,
                    &outBytes,
                    bufferSize,
                    &outLen
                )
            }
        }
        guard status == kCCSuccess else { return nil }
        return outBytes.prefix(outLen).map { String(format: "%02X", $0) }.joined()
    }

    static func buildEapiParams(endpointPath: String, params: [String: Any]) -> String? {
        let apiPath = endpointPath.hasPrefix("/eapi/")
            ? "/api/" + endpointPath.dropFirst("/eapi/".count)
            : endpointPath
        let headerDict: [String: Any] = [
            "os": "pc",
            "appver": "3.0.18",
            "requestId": "\(Int64(Date().timeIntervalSince1970 * 1000))_0",
        ]
        guard let headerData = try? JSONSerialization.data(withJSONObject: headerDict),
              let headerStr = String(data: headerData, encoding: .utf8) else {
            return nil
        }
        var full = params
        full["e_r"] = false
        full["header"] = headerStr
        guard let bodyData = try? JSONSerialization.data(withJSONObject: full),
              let bodyStr = String(data: bodyData, encoding: .utf8) else {
            return nil
        }
        let checksum = md5Hex("nobody\(apiPath)use\(bodyStr)md5forencrypt")
        let message = "\(apiPath)-36cd479b6b5-\(bodyStr)-36cd479b6b5-\(checksum)"
        return aesEcbEncryptHex(message)
    }

    // MARK: - QQ 音乐 QRC 专属非标准 3DES 解密（1:1 移植 server/providers/qqQrc.mjs）

    private static let initialPermutation: [Int] = [
        58, 50, 42, 34, 26, 18, 10, 2, 60, 52, 44, 36, 28, 20, 12, 4,
        62, 54, 46, 38, 30, 22, 14, 6, 64, 56, 48, 40, 32, 24, 16, 8,
        57, 49, 41, 33, 25, 17, 9, 1, 59, 51, 43, 35, 27, 19, 11, 3,
        61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7,
    ]

    private static let desShifts: [Int] = [
        1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1,
    ]

    private static let permC: [Int] = [
        56, 48, 40, 32, 24, 16, 8, 0, 57, 49, 41, 33, 25, 17,
        9, 1, 58, 50, 42, 34, 26, 18, 10, 2, 59, 51, 43, 35,
    ]

    private static let permD: [Int] = [
        62, 54, 46, 38, 30, 22, 14, 6, 61, 53, 45, 37, 29, 21,
        13, 5, 60, 52, 44, 36, 28, 20, 12, 4, 27, 19, 11, 3,
    ]

    private static let keyCompression: [Int] = [
        13, 16, 10, 23, 0, 4, 2, 27, 14, 5, 20, 9, 22, 18, 11, 3,
        25, 7, 15, 6, 26, 19, 12, 1, 40, 51, 30, 36, 46, 54, 29, 39,
        50, 44, 32, 47, 43, 48, 38, 55, 33, 52, 45, 41, 49, 35, 28, 31,
    ]

    // QQ QRC 保留了 2 处历史非标准 S-Box 偏差，必须逐项一致
    private static let sbox: [[UInt32]] = [
        [14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7, 0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8, 4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0, 15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13],
        [15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10, 3, 13, 4, 7, 15, 2, 8, 15, 12, 0, 1, 10, 6, 9, 11, 5, 0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15, 13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9],
        [10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8, 13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1, 13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7, 1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12],
        [7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15, 13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9, 10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4, 3, 15, 0, 6, 10, 10, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14],
        [2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9, 14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6, 4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14, 11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3],
        [12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11, 10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8, 9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6, 4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13],
        [4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1, 13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6, 1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2, 6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12],
        [13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7, 1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2, 7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8, 2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11],
    ]

    private static let qrcSchedules: [[[UInt8]]] = [
        createKeySchedule(key: qrcKey, offset: 16, encrypt: false),
        createKeySchedule(key: qrcKey, offset: 8, encrypt: true),
        createKeySchedule(key: qrcKey, offset: 0, encrypt: false),
    ]

    @inline(__always)
    private static func bitFromBytes(_ bytes: [UInt8], offset: Int, bit: Int, target: Int) -> UInt32 {
        let index = offset + (bit / 32) * 4 + 3 - ((bit % 32) / 8)
        let b = UInt32(bytes[index])
        return ((b >> UInt32(7 - (bit % 8))) & 1) << UInt32(target)
    }

    @inline(__always)
    private static func bitFromInt(_ value: UInt32, bit: Int, target: Int) -> UInt32 {
        ((value >> UInt32(31 - bit)) & 1) << UInt32(target)
    }

    @inline(__always)
    private static func highBit(_ value: UInt32, shift: Int, target: Int) -> UInt32 {
        ((value &<< UInt32(shift)) & 0x8000_0000) >> UInt32(target)
    }

    @inline(__always)
    private static func sboxBit(_ value: UInt32) -> Int {
        Int((value & 0x20) | ((value & 0x1F) >> 1) | ((value & 1) << 4))
    }

    private static func createKeySchedule(key: [UInt8], offset: Int, encrypt: Bool) -> [[UInt8]] {
        var c: UInt32 = 0
        var d: UInt32 = 0
        for index in 0..<28 {
            let target = 31 - index
            c |= bitFromBytes(key, offset: offset, bit: permC[index], target: target)
            d |= bitFromBytes(key, offset: offset, bit: permD[index], target: target)
        }
        var schedule = Array(repeating: [UInt8](repeating: 0, count: 6), count: 16)
        for round in 0..<16 {
            let shift = desShifts[round]
            c = ((c &<< UInt32(shift)) | (c >> UInt32(28 - shift))) & 0xFFFF_FFF0
            d = ((d &<< UInt32(shift)) | (d >> UInt32(28 - shift))) & 0xFFFF_FFF0
            let targetRound = encrypt ? round : 15 - round
            var roundKey = [UInt8](repeating: 0, count: 6)
            for index in 0..<24 {
                roundKey[index / 8] |= UInt8(bitFromInt(c, bit: keyCompression[index], target: 7 - (index % 8)))
            }
            for index in 24..<48 {
                roundKey[index / 8] |= UInt8(bitFromInt(d, bit: keyCompression[index] - 27, target: 7 - (index % 8)))
            }
            schedule[targetRound] = roundKey
        }
        return schedule
    }

    private static func initialPermute(_ input: [UInt8]) -> (UInt32, UInt32) {
        var s0: UInt32 = 0
        var s1: UInt32 = 0
        for index in 0..<64 {
            let target = 31 - (index % 32)
            let v = bitFromBytes(input, offset: 0, bit: initialPermutation[index] - 1, target: target)
            if index < 32 { s0 |= v } else { s1 |= v }
        }
        return (s0, s1)
    }

    private static func inversePermute(_ s0: UInt32, _ s1: UInt32) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 8)
        out[3] = UInt8(bitFromInt(s1, bit: 7, target: 7) | bitFromInt(s0, bit: 7, target: 6) | bitFromInt(s1, bit: 15, target: 5) | bitFromInt(s0, bit: 15, target: 4) | bitFromInt(s1, bit: 23, target: 3) | bitFromInt(s0, bit: 23, target: 2) | bitFromInt(s1, bit: 31, target: 1) | bitFromInt(s0, bit: 31, target: 0))
        out[2] = UInt8(bitFromInt(s1, bit: 6, target: 7) | bitFromInt(s0, bit: 6, target: 6) | bitFromInt(s1, bit: 14, target: 5) | bitFromInt(s0, bit: 14, target: 4) | bitFromInt(s1, bit: 22, target: 3) | bitFromInt(s0, bit: 22, target: 2) | bitFromInt(s1, bit: 30, target: 1) | bitFromInt(s0, bit: 30, target: 0))
        out[1] = UInt8(bitFromInt(s1, bit: 5, target: 7) | bitFromInt(s0, bit: 5, target: 6) | bitFromInt(s1, bit: 13, target: 5) | bitFromInt(s0, bit: 13, target: 4) | bitFromInt(s1, bit: 21, target: 3) | bitFromInt(s0, bit: 21, target: 2) | bitFromInt(s1, bit: 29, target: 1) | bitFromInt(s0, bit: 29, target: 0))
        out[0] = UInt8(bitFromInt(s1, bit: 4, target: 7) | bitFromInt(s0, bit: 4, target: 6) | bitFromInt(s1, bit: 12, target: 5) | bitFromInt(s0, bit: 12, target: 4) | bitFromInt(s1, bit: 20, target: 3) | bitFromInt(s0, bit: 20, target: 2) | bitFromInt(s1, bit: 28, target: 1) | bitFromInt(s0, bit: 28, target: 0))
        out[7] = UInt8(bitFromInt(s1, bit: 3, target: 7) | bitFromInt(s0, bit: 3, target: 6) | bitFromInt(s1, bit: 11, target: 5) | bitFromInt(s0, bit: 11, target: 4) | bitFromInt(s1, bit: 19, target: 3) | bitFromInt(s0, bit: 19, target: 2) | bitFromInt(s1, bit: 27, target: 1) | bitFromInt(s0, bit: 27, target: 0))
        out[6] = UInt8(bitFromInt(s1, bit: 2, target: 7) | bitFromInt(s0, bit: 2, target: 6) | bitFromInt(s1, bit: 10, target: 5) | bitFromInt(s0, bit: 10, target: 4) | bitFromInt(s1, bit: 18, target: 3) | bitFromInt(s0, bit: 18, target: 2) | bitFromInt(s1, bit: 26, target: 1) | bitFromInt(s0, bit: 26, target: 0))
        out[5] = UInt8(bitFromInt(s1, bit: 1, target: 7) | bitFromInt(s0, bit: 1, target: 6) | bitFromInt(s1, bit: 9, target: 5) | bitFromInt(s0, bit: 9, target: 4) | bitFromInt(s1, bit: 17, target: 3) | bitFromInt(s0, bit: 17, target: 2) | bitFromInt(s1, bit: 25, target: 1) | bitFromInt(s0, bit: 25, target: 0))
        out[4] = UInt8(bitFromInt(s1, bit: 0, target: 7) | bitFromInt(s0, bit: 0, target: 6) | bitFromInt(s1, bit: 8, target: 5) | bitFromInt(s0, bit: 8, target: 4) | bitFromInt(s1, bit: 16, target: 3) | bitFromInt(s0, bit: 16, target: 2) | bitFromInt(s1, bit: 24, target: 1) | bitFromInt(s0, bit: 24, target: 0))
        return out
    }

    private static func feistelLegacy(_ state: UInt32, _ roundKey: [UInt8]) -> UInt32 {
        let t1 = highBit(state, shift: 31, target: 0)
            | ((state & 0xF000_0000) >> 1)
            | highBit(state, shift: 4, target: 5)
            | highBit(state, shift: 3, target: 6)
            | ((state & 0x0F00_0000) >> 3)
            | highBit(state, shift: 8, target: 11)
            | highBit(state, shift: 7, target: 12)
            | ((state & 0x00F0_0000) >> 5)
            | highBit(state, shift: 12, target: 17)
            | highBit(state, shift: 11, target: 18)
            | ((state & 0x000F_0000) >> 7)
            | highBit(state, shift: 16, target: 23)

        let t2 = highBit(state, shift: 15, target: 0)
            | ((state & 0x0000_F000) &<< 15)
            | highBit(state, shift: 20, target: 5)
            | highBit(state, shift: 19, target: 6)
            | ((state & 0x0000_0F00) &<< 13)
            | highBit(state, shift: 24, target: 11)
            | highBit(state, shift: 23, target: 12)
            | ((state & 0x0000_00F0) &<< 11)
            | highBit(state, shift: 28, target: 17)
            | highBit(state, shift: 27, target: 18)
            | ((state & 0x0000_000F) &<< 9)
            | highBit(state, shift: 0, target: 23)

        var exp: [UInt32] = [
            (t1 >> 24) & 255, (t1 >> 16) & 255, (t1 >> 8) & 255,
            (t2 >> 24) & 255, (t2 >> 16) & 255, (t2 >> 8) & 255,
        ]
        for i in 0..<6 {
            exp[i] ^= UInt32(roundKey[i])
        }

        let res: UInt32 = (sbox[0][sboxBit(exp[0] >> 2)] &<< 28)
            | (sbox[1][sboxBit(((exp[0] & 3) &<< 4) | (exp[1] >> 4))] &<< 24)
            | (sbox[2][sboxBit(((exp[1] & 15) &<< 2) | (exp[2] >> 6))] &<< 20)
            | (sbox[3][sboxBit(exp[2] & 63)] &<< 16)
            | (sbox[4][sboxBit(exp[3] >> 2)] &<< 12)
            | (sbox[5][sboxBit(((exp[3] & 3) &<< 4) | (exp[4] >> 4))] &<< 8)
            | (sbox[6][sboxBit(((exp[4] & 15) &<< 2) | (exp[5] >> 6))] &<< 4)
            | sbox[7][sboxBit(exp[5] & 63)]

        return highBit(res, shift: 15, target: 0) | highBit(res, shift: 6, target: 1)
            | highBit(res, shift: 19, target: 2) | highBit(res, shift: 20, target: 3)
            | highBit(res, shift: 28, target: 4) | highBit(res, shift: 11, target: 5)
            | highBit(res, shift: 27, target: 6) | highBit(res, shift: 16, target: 7)
            | highBit(res, shift: 0, target: 8) | highBit(res, shift: 14, target: 9)
            | highBit(res, shift: 22, target: 10) | highBit(res, shift: 25, target: 11)
            | highBit(res, shift: 4, target: 12) | highBit(res, shift: 17, target: 13)
            | highBit(res, shift: 30, target: 14) | highBit(res, shift: 9, target: 15)
            | highBit(res, shift: 1, target: 16) | highBit(res, shift: 7, target: 17)
            | highBit(res, shift: 23, target: 18) | highBit(res, shift: 13, target: 19)
            | highBit(res, shift: 31, target: 20) | highBit(res, shift: 26, target: 21)
            | highBit(res, shift: 2, target: 22) | highBit(res, shift: 8, target: 23)
            | highBit(res, shift: 18, target: 24) | highBit(res, shift: 12, target: 25)
            | highBit(res, shift: 29, target: 26) | highBit(res, shift: 5, target: 27)
            | highBit(res, shift: 21, target: 28) | highBit(res, shift: 10, target: 29)
            | highBit(res, shift: 3, target: 30) | highBit(res, shift: 24, target: 31)
    }

    private static func desCrypt(_ input: [UInt8], _ schedule: [[UInt8]]) -> [UInt8] {
        var (s0, s1) = initialPermute(input)
        for round in 0..<15 {
            let prevRight = s1
            s1 = feistelLegacy(s1, schedule[round]) ^ s0
            s0 = prevRight
        }
        s0 = feistelLegacy(s1, schedule[15]) ^ s0
        return inversePermute(s0, s1)
    }

    static func decodeQqQrc(hex rawHex: String) -> String? {
        let trimmed = rawHex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 16, trimmed.count % 16 == 0, trimmed.count <= maxOutputBytes * 4 else {
            return nil
        }
        let hexChars = Array(trimmed.utf8)
        let byteCount = hexChars.count / 2
        var encrypted = [UInt8](repeating: 0, count: byteCount)
        for i in 0..<byteCount {
            guard let hi = hexVal(hexChars[i * 2]), let lo = hexVal(hexChars[i * 2 + 1]) else {
                return nil
            }
            encrypted[i] = (hi << 4) | lo
        }

        var decrypted = [UInt8](repeating: 0, count: byteCount)
        let schedules = qrcSchedules
        var offset = 0
        while offset < byteCount {
            let block = Array(encrypted[offset..<(offset + 8)])
            let step1 = desCrypt(block, schedules[0])
            let step2 = desCrypt(step1, schedules[1])
            let step3 = desCrypt(step2, schedules[2])
            for k in 0..<8 {
                decrypted[offset + k] = step3[k]
            }
            offset += 8
        }

        guard let inflated = inflateZlib(Data(decrypted)) else { return nil }
        return decodeTextUTF8OrGBK(inflated)
    }

    @inline(__always)
    private static func hexVal(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 65...70: return c - 55
        case 97...102: return c - 87
        default: return nil
        }
    }
}
