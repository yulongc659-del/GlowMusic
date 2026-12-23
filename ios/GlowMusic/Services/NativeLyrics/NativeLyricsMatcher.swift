import Foundation

// MARK: - Core Data Structures for Native Multi-Source Lyrics

struct LyricSongQuery: Sendable {
    var title: String
    var artist: String
    var album: String
    var duration: Double // seconds
}

struct LyricSearchCandidate: Sendable {
    var id: String
    var title: String
    var artist: String
    var album: String
    var duration: Double // seconds
    var searchIndex: Int
    var qqSongId: String?
    var albumAudioId: String?
    var syncedLyrics: String? // LRCLIB shortcut
    var matchScore: Double = 0
}

struct LyricSearchPlan: Sendable {
    var query: String
    var title: String
    var includesArtist: Bool
}

struct RawLyricPayload: Sendable {
    var format: String // "yrc" | "krc" | "krc-base64" | "lrc" | "text"
    var content: String
    var translation: String = ""
    var translationFormat: String = "lrc"
    var lineContent: String = ""
    var romanization: String = ""
    var language: String = "zh"
}

struct ParsedLyricWord: Sendable {
    var text: String
    var timeMs: Double
    var durationMs: Double
}

struct ParsedLyricLine: Sendable {
    var text: String
    var startTimeSec: Double
    var endTimeSec: Double
    var durationSec: Double
    var syllabus: [ParsedLyricWord]
    var translationText: String?
    var explicitWords: Bool
}

struct ParsedLyricsResult: Sendable {
    var type: String // "Word" | "Line" | "None"
    var data: [ParsedLyricLine]
    var wordTiming: Bool
    var lineTiming: Bool
}

/// 1:1 移植 server/providers/tcrrryMatch.mjs 与 server/providers/fallbackParser.mjs：
/// 负责歌名/艺人规范化、37 标签版本/时长守卫、多格式歌词解析 (QRC/YRC/KRC/LRC)、
/// 标准 Apple TTML 序列化以及 O(L+T) 单调双指针跨源翻译补全。
enum NativeLyricsMatcher {
    private static let minAcceptableScore: Double = 50
    private static let maxTimeMs: Double = 24 * 60 * 60 * 1000
    private static let auxWindowMs: Double = 1200
    private static let bridgeWindowMs: Double = 12000

    // 预编译热路径正则表达式，消除每次匹配/解析逐行动态编译 NSRegularExpression 的 CPU 开销
    private static let reNormalizeEditionBracket = try! NSRegularExpression(pattern: #"[（(\[].*?(?:live|remaster|版|伴奏|纯音乐|翻唱).*?[）)\]]"#, options: [.caseInsensitive])
    private static let reNonAlnum = try! NSRegularExpression(pattern: #"[^\p{L}\p{N}]"#)
    private static let reNonAlnumMark = try! NSRegularExpression(pattern: #"[^\p{L}\p{N}\p{M}]"#)
    private static let reWhitespace = try! NSRegularExpression(pattern: #"\s+"#)
    private static let reParen = try! NSRegularExpression(pattern: #"\s*[（(][^）)]*[）)]\s*"#)
    private static let reSquareBracket = try! NSRegularExpression(pattern: #"\s*[【\[].*?[】\]]\s*"#)
    private static let reFeatSuffix = try! NSRegularExpression(pattern: #"\s*(?:-|/)?\s*(?:feat\.?|ft\.?|with)\s+.+$"#, options: [.caseInsensitive])
    private static let reTagLine = try! NSRegularExpression(pattern: #"^\s*\[([a-zA-Z][\w-]*):([^\]]*)\]\s*$"#)
    private static let reTimestamp = try! NSRegularExpression(pattern: #"^(\d{1,4}):(\d{1,2})(?:[.:](\d{1,9}))?$"#)
    private static let reCompactTimestamp = try! NSRegularExpression(pattern: #"^(\d{1,4}):(\d{3,4})$"#)
    private static let reLeadTimestamp = try! NSRegularExpression(pattern: #"^\[([\d:.]+)\]"#)
    private static let reInlineTimestamp = try! NSRegularExpression(pattern: #"<([\d:.]+)>|\[([\d:.]+)\]"#)
    private static let reWordLine = try! NSRegularExpression(pattern: #"^\s*\[(\d+),(\d+)\](.*)$"#)
    private static let reKrcToken = try! NSRegularExpression(pattern: #"(?:\[\d+,\d+\])?<(\d+),(\d+),\d+>"#)
    private static let reYrcToken = try! NSRegularExpression(pattern: #"(?:\[\d+,\d+\])?\((\d+),(\d+)(?:,\d+)?\)"#)

    @inline(__always)
    private static func replaceRegex(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }

    private static let timingShiftEditionTags: [String] = [
        "live", "现场", "演唱会", "音乐节", "concert", "remix", "伴奏",
        "instrumental", "karaoke", "off vocal", "less vocal", "backing track",
        "cover", "翻唱", "acoustic", "unplugged", "demo", "radio edit",
        "extended", "tv size", "tv-size", "tv ver", "short ver", "movie ver",
        "sped up", "slowed", "加快", "慢速", "dj版", "dj ", "nightcore",
        "1.2x", "0.8x", "片段", "串烧", "铃声", "纯享",
    ]

    private static let creditPrefixes: [String] = [
        "作词", "作詞", "作曲", "编曲", "編曲", "制作人", "製作人", "制作",
        "混音", "母带", "录音", "錄音", "监制", "出品", "统筹", "企划",
        "演唱", "原唱", "和声", "吉他", "贝斯", "弦乐", "鼓", "词", "曲", "编",
        "lyricist", "lyrics by", "composer", "composed by", "arranged by",
        "arranger", "produced by", "producer", "written by", "mixed by", "mastered by",
    ]

    // MARK: - Query & Text Normalization

    static func normalizeTrackQuery(title rawTitle: String, artist rawArtist: String, album rawAlbum: String) -> (title: String, artist: String, album: String) {
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        var artist = rawArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        var album = rawAlbum.trimmingCharacters(in: .whitespacesAndNewlines)

        if let range = artist.range(of: " — ") {
            let left = String(artist[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(artist[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            artist = left
            if album.isEmpty && !right.isEmpty { album = right }
        } else if let range = artist.range(of: " – ") {
            let left = String(artist[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(artist[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            artist = left
            if album.isEmpty && !right.isEmpty { album = right }
        }
        return (title, artist, album)
    }

    static func normalize(_ value: String) -> String {
        let simp = NativeLyricsCrypto.toSimplifiedChinese(value)
            .precomposedStringWithCompatibilityMapping
            .lowercased()
        let strippedBrackets = replaceRegex(reNormalizeEditionBracket, in: simp, with: "")
        return replaceRegex(reNonAlnum, in: strippedBrackets, with: "")
    }

    static func normalizedParserKey(_ value: String) -> String {
        let lower = value.precomposedStringWithCompatibilityMapping.lowercased()
        return replaceRegex(reNonAlnumMark, in: lower, with: "")
    }

    static func titleIdentityKey(_ value: String) -> String {
        let alnum = normalize(value)
        if !alnum.isEmpty { return alnum }
        let lower = value.precomposedStringWithCompatibilityMapping.lowercased()
        return replaceRegex(reWhitespace, in: lower, with: "")
    }

    static func coreTitle(_ value: String) -> String {
        var out = replaceRegex(reParen, in: value, with: " ")
        out = replaceRegex(reSquareBracket, in: out, with: " ")
        out = replaceRegex(reFeatSuffix, in: out, with: " ")
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func containsCjk(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x3040...0x30FF).contains(v) || (0x3400...0x9FFF).contains(v) || (0xAC00...0xD7AF).contains(v)
        }
    }

    static func containsHan(_ value: String) -> Bool {
        value.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
    }

    // MARK: - Edition Tag & Version Guards

    private static func isAsciiAlnum(_ ch: Character) -> Bool {
        guard let v = ch.asciiValue else { return false }
        return (48...57).contains(v) || (65...90).contains(v) || (97...122).contains(v)
    }

    static func containsEditionKeyword(_ haystackLower: String, _ kw: String) -> Bool {
        guard !haystackLower.isEmpty, !kw.isEmpty else { return false }
        let hay = Array(haystackLower)
        let needle = Array(kw)
        guard hay.count >= needle.count else { return false }

        let checkLeft = isAsciiAlnum(needle[0])
        let checkRight = isAsciiAlnum(needle[needle.count - 1])

        var start = 0
        while start <= hay.count - needle.count {
            var matched = true
            for k in 0..<needle.count {
                if hay[start + k] != needle[k] {
                    matched = false
                    break
                }
            }
            if matched {
                let end = start + needle.count
                let leftOk = !checkLeft || start == 0 || !isAsciiAlnum(hay[start - 1])
                if leftOk {
                    var rightOk = false
                    if !checkRight || end == hay.count || !isAsciiAlnum(hay[end]) {
                        rightOk = true
                    } else if kw == "remaster", end + 2 <= hay.count, hay[end] == "e", hay[end + 1] == "d" {
                        rightOk = (end + 2 == hay.count) || !isAsciiAlnum(hay[end + 2])
                    } else if kw.hasSuffix(" ver"), end + 4 <= hay.count,
                              hay[end] == "s", hay[end + 1] == "i", hay[end + 2] == "o", hay[end + 3] == "n" {
                        rightOk = (end + 4 == hay.count) || !isAsciiAlnum(hay[end + 4])
                    }
                    if rightOk { return true }
                }
            }
            start += 1
        }
        return false
    }

    static func hasMismatchedEditionTag(trackTitle: String, trackAlbum: String, candidateMeta: String) -> Bool {
        let refLow = NativeLyricsCrypto.toSimplifiedChinese("\(trackTitle) \(trackAlbum)")
            .precomposedStringWithCompatibilityMapping
            .lowercased()
        let candLow = NativeLyricsCrypto.toSimplifiedChinese(candidateMeta)
            .precomposedStringWithCompatibilityMapping
            .lowercased()
        return timingShiftEditionTags.contains { tag in
            containsEditionKeyword(candLow, tag) && !containsEditionKeyword(refLow, tag)
        }
    }

    static func versionTags(_ value: String) -> Set<String> {
        let norm = NativeLyricsCrypto.toSimplifiedChinese(value)
            .precomposedStringWithCompatibilityMapping
            .lowercased()
        var tags = Set<String>()
        if containsEditionKeyword(norm, "live") || containsEditionKeyword(norm, "concert")
            || norm.range(of: #"现场|演唱会|音乐节|ライヴ|ライブ"#, options: .regularExpression) != nil {
            tags.insert("live")
        }
        if containsEditionKeyword(norm, "instrumental") || containsEditionKeyword(norm, "off vocal")
            || containsEditionKeyword(norm, "less vocal") || containsEditionKeyword(norm, "backing track")
            || norm.range(of: #"伴奏|纯音乐|純音楽|纯伴奏"#, options: .regularExpression) != nil {
            tags.insert("instrumental")
        }
        if containsEditionKeyword(norm, "remix") || norm.range(of: #"混音|リミックス"#, options: .regularExpression) != nil {
            tags.insert("remix")
        }
        if containsEditionKeyword(norm, "acoustic") || containsEditionKeyword(norm, "unplugged")
            || norm.range(of: #"不插电|アコースティック"#, options: .regularExpression) != nil {
            tags.insert("acoustic")
        }
        if containsEditionKeyword(norm, "karaoke") || norm.contains("カラオケ") {
            tags.insert("karaoke")
        }
        if containsEditionKeyword(norm, "cover") || norm.range(of: #"翻唱|翻奏"#, options: .regularExpression) != nil {
            tags.insert("cover")
        }
        if containsEditionKeyword(norm, "tv size") || containsEditionKeyword(norm, "tv-size")
            || containsEditionKeyword(norm, "tv ver") || containsEditionKeyword(norm, "short ver")
            || containsEditionKeyword(norm, "movie ver") || containsEditionKeyword(norm, "radio edit")
            || containsEditionKeyword(norm, "extended") || containsEditionKeyword(norm, "demo") {
            tags.insert("cut")
        }
        if containsEditionKeyword(norm, "dj") || containsEditionKeyword(norm, "dj版")
            || containsEditionKeyword(norm, "sped up") || containsEditionKeyword(norm, "slowed")
            || containsEditionKeyword(norm, "nightcore") || containsEditionKeyword(norm, "1.2x")
            || containsEditionKeyword(norm, "0.8x")
            || norm.range(of: #"加速|加快|降调|慢速|片段|串烧|铃声|纯享"#, options: .regularExpression) != nil {
            tags.insert("alt")
        }
        return tags
    }

    // MARK: - Similarity & Scoring

    private static func editDistance(_ first: String, _ second: String) -> Int {
        let a = Array(first)
        let b = Array(second)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 0..<a.count {
            var cur = [Int](repeating: 0, count: b.count + 1)
            cur[0] = i + 1
            for j in 0..<b.count {
                let cost = (a[i] == b[j]) ? 0 : 1
                cur[j + 1] = min(cur[j] + 1, prev[j + 1] + 1, prev[j] + cost)
            }
            prev = cur
        }
        return prev[b.count]
    }

    private static func commonPrefixRatio(_ first: String, _ second: String) -> Double {
        let a = Array(first)
        let b = Array(second)
        let maxLen = max(a.count, b.count)
        guard maxLen > 0 else { return 0 }
        let limit = min(a.count, b.count)
        var same = 0
        while same < limit && a[same] == b[same] { same += 1 }
        return Double(same) / Double(maxLen)
    }

    static func textSimilarity(_ first: String, _ second: String) -> Double {
        guard !first.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !second.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return 0 }
        let left = normalize(first)
        let right = normalize(second)
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        if left == right { return 1 }
        if left.contains(right) || right.contains(left) {
            return Double(min(left.count, right.count)) / Double(max(left.count, right.count))
        }
        return 1.0 - Double(editDistance(left, right)) / Double(max(left.count, right.count))
    }

    static func durationScore(expectedMs: Double, candidateMs: Double) -> Double {
        guard expectedMs > 0, candidateMs > 0 else { return 0 }
        let delta = abs(expectedMs - candidateMs)
        if delta <= 3000 { return 14 }
        if delta <= 8000 { return 8 }
        if delta <= 15000 { return 3 }
        if delta <= 30000 { return -8 }
        return -30
    }

    private static func splitArtistTokens(_ value: String) -> [String] {
        let compat = value.precomposedStringWithCompatibilityMapping
        let replaced = compat.replacingOccurrences(
            of: #"\s+(?:feat\.?|ft\.?|featuring|with|x)\s+|[、,;/\\&]"#,
            with: "\u{001F}",
            options: [.regularExpression, .caseInsensitive]
        )
        return replaced.split(separator: "\u{001F}").map { normalize(String($0)) }.filter { !$0.isEmpty }
    }

    static func artistsCompatible(wantedArtist: String, foundArtist: String, rawWanted: String, rawFound: String) -> Bool {
        if wantedArtist.isEmpty || foundArtist.isEmpty { return true }
        if wantedArtist == foundArtist { return true }
        if foundArtist.contains(wantedArtist) || wantedArtist.contains(foundArtist) { return true }
        let wTokens = splitArtistTokens(rawWanted)
        let fTokens = splitArtistTokens(rawFound)
        return wTokens.contains { wt in
            wt.count >= 2 && fTokens.contains { ft in ft == wt || ft.contains(wt) || wt.contains(ft) }
        }
    }

    static func scoreCatalogEntry(query: LyricSongQuery, entryTitle: String, entryArtists: [String], entryAlbums: [String]) -> Double {
        if versionTags(query.title) != versionTags(entryTitle) { return 0 }
        let candMeta = "\(entryTitle) \(entryAlbums.joined(separator: " "))"
        if hasMismatchedEditionTag(trackTitle: query.title, trackAlbum: query.album, candidateMeta: candMeta) {
            return 0
        }
        let qCore = coreTitle(query.title)
        let eCore = coreTitle(entryTitle)
        let tSim = max(
            textSimilarity(query.title, entryTitle),
            textSimilarity(qCore.isEmpty ? query.title : qCore, eCore.isEmpty ? entryTitle : eCore)
        )
        if tSim < 0.85 { return 0 }

        let artistStr = entryArtists.joined(separator: ", ")
        var aSim: Double = 0
        if !query.artist.isEmpty && !artistStr.isEmpty {
            let qa = normalize(query.artist)
            let ea = normalize(artistStr)
            if qa == ea {
                aSim = 1
            } else if !qa.isEmpty && !ea.isEmpty && (qa.contains(ea) || ea.contains(qa)) {
                aSim = 0.92
            } else {
                aSim = textSimilarity(query.artist, artistStr)
            }
            if aSim < 0.65 { return 0 }
        } else if !query.artist.isEmpty {
            return 0
        } else {
            aSim = 0.7
        }

        var albBonus: Double = 0
        if !query.album.isEmpty && !entryAlbums.isEmpty {
            let bestAlb = entryAlbums.map { textSimilarity(query.album, $0) }.max() ?? 0
            if bestAlb >= 0.8 { albBonus = 15 }
        }
        return tSim * 65 + aSim * 35 + albBonus
    }

    private static func matchScore(track: String, artist: String, candidateTrack: String, candidateArtist: String) -> Double {
        let wantedTrack = normalize(track)
        let foundTrack = normalize(candidateTrack)
        let wantedArtist = normalize(artist)
        let foundArtist = normalize(candidateArtist)
        guard !wantedTrack.isEmpty, !foundTrack.isEmpty else { return 0 }
        if !wantedArtist.isEmpty, !foundArtist.isEmpty,
           !artistsCompatible(wantedArtist: wantedArtist, foundArtist: foundArtist, rawWanted: artist, rawFound: candidateArtist) {
            return 0
        }
        let titlePoints: Double
        if wantedTrack == foundTrack {
            titlePoints = 80
        } else if wantedTrack.count >= 4 && (foundTrack.contains(wantedTrack) || wantedTrack.contains(foundTrack)) {
            titlePoints = 62
        } else if commonPrefixRatio(wantedTrack, foundTrack) >= 0.72 {
            titlePoints = 50
        } else {
            titlePoints = 0
        }

        let artistPoints: Double
        if wantedArtist.isEmpty {
            artistPoints = 12
        } else if wantedArtist == foundArtist {
            artistPoints = 20
        } else if artistsCompatible(wantedArtist: wantedArtist, foundArtist: foundArtist, rawWanted: artist, rawFound: candidateArtist) {
            artistPoints = 17
        } else {
            artistPoints = 0
        }
        return titlePoints + artistPoints
    }

    private static func platformMatchScore(
        track: String, artist: String, candidateTrack: String, candidateArtist: String,
        expectedMs: Double, candidateMs: Double
    ) -> Double {
        let strict = matchScore(track: track, artist: artist, candidateTrack: candidateTrack, candidateArtist: candidateArtist)
        let bonus = durationScore(expectedMs: expectedMs, candidateMs: candidateMs)
        if strict >= minAcceptableScore { return strict + bonus }

        let wantedTitle = titleIdentityKey(track)
        let foundTitle = titleIdentityKey(candidateTrack)
        let titleExact = !wantedTitle.isEmpty && wantedTitle == foundTitle
        let durReliable = expectedMs > 0 && candidateMs > 0 && abs(expectedMs - candidateMs) <= 10000
        guard durReliable else { return strict }
        if titleExact && textSimilarity(artist, candidateArtist) >= 0.55 {
            return 86 + bonus
        }
        return strict
    }

    private static func rankedSearchFallbackScore(
        searchTitle: String, artist: String, candidateTitle: String, candidateArtist: String,
        expectedMs: Double, candidateMs: Double, index: Int
    ) -> Double {
        guard expectedMs > 0, candidateMs > 0, abs(expectedMs - candidateMs) <= 6000 else { return 0 }
        let wantedTitle = titleIdentityKey(searchTitle)
        let foundTitle = titleIdentityKey(candidateTitle)
        let titleExact = !wantedTitle.isEmpty && wantedTitle == foundTitle
        let wantedArtist = normalize(artist)
        let foundArtist = normalize(candidateArtist)
        let artistStrong = !wantedArtist.isEmpty && !foundArtist.isEmpty && (
            artistsCompatible(wantedArtist: wantedArtist, foundArtist: foundArtist, rawWanted: artist, rawFound: candidateArtist)
            || textSimilarity(artist, candidateArtist) >= 0.58
        )
        let bonus = durationScore(expectedMs: expectedMs, candidateMs: candidateMs)
        let crossScriptArtist = containsCjk(artist) != containsCjk(candidateArtist)
        if titleExact && index <= 6 && (artistStrong || crossScriptArtist) {
            return 82 + bonus - Double(min(index, 6))
        }
        if artistStrong && index <= 2 && !(containsCjk(searchTitle) && containsCjk(candidateTitle)) {
            return 84 + bonus - Double(index)
        }
        return 0
    }

    static func tcrrrySearchPlans(song: LyricSongQuery) -> [LyricSearchPlan] {
        let title = song.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawArtist = song.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.count <= 512, rawArtist.count <= 512 else { return [] }
        let artist = NativeLyricsCrypto.toSimplifiedChinese(rawArtist)

        let simplified = NativeLyricsCrypto.toSimplifiedChinese(title)
        let core = coreTitle(title)
        let simpCore = NativeLyricsCrypto.toSimplifiedChinese(core)
        var variants: [String] = []
        for v in [simplified, title, simpCore, core] where !v.isEmpty && !variants.contains(v) {
            variants.append(v)
        }

        var plans: [LyricSearchPlan] = []
        var seen = Set<String>()
        for variant in variants {
            let q = artist.isEmpty ? variant : "\(variant) \(artist)"
            if seen.insert(q).inserted {
                plans.append(LyricSearchPlan(query: q, title: variant, includesArtist: !artist.isEmpty))
            }
        }
        if !artist.isEmpty {
            for variant in variants {
                if seen.insert(variant).inserted {
                    plans.append(LyricSearchPlan(query: variant, title: variant, includesArtist: false))
                }
            }
        }
        return plans
    }

    static func rankTcrrryCandidates(
        song: LyricSongQuery,
        candidates: [LyricSearchCandidate],
        searchTitle: String? = nil,
        allowRankFallback: Bool = true
    ) -> [LyricSearchCandidate] {
        guard !song.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let expectedMs = song.duration > 0 ? round(song.duration * 1000) : 0
        let activeSearchTitle = (searchTitle?.isEmpty == false) ? searchTitle! : song.title
        let originalKey = normalize(song.title)
        let variantChanged = normalize(activeSearchTitle) != originalKey
        let requiredVersions = versionTags(song.title)

        var ranked: [LyricSearchCandidate] = []
        for (position, cand) in candidates.enumerated() {
            guard !cand.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if versionTags(cand.title) != requiredVersions { continue }
            if hasMismatchedEditionTag(trackTitle: song.title, trackAlbum: song.album, candidateMeta: "\(cand.title) \(cand.album)") {
                continue
            }
            let candMs = cand.duration > 0 ? round(cand.duration * 1000) : 0
            if expectedMs > 15000 && candMs > 15000 && abs(expectedMs - candMs) > 18000 { continue }

            let idx = cand.searchIndex >= 0 ? cand.searchIndex : position
            let origScore = platformMatchScore(
                track: song.title, artist: song.artist, candidateTrack: cand.title, candidateArtist: cand.artist,
                expectedMs: expectedMs, candidateMs: candMs
            )
            let varScore = variantChanged
                ? platformMatchScore(
                    track: activeSearchTitle, artist: song.artist, candidateTrack: cand.title, candidateArtist: cand.artist,
                    expectedMs: expectedMs, candidateMs: candMs
                )
                : origScore
            let rScore = allowRankFallback
                ? rankedSearchFallbackScore(
                    searchTitle: activeSearchTitle, artist: song.artist, candidateTitle: cand.title, candidateArtist: cand.artist,
                    expectedMs: expectedMs, candidateMs: candMs, index: idx
                )
                : 0

            let score = max(origScore, varScore, rScore)
            guard score >= minAcceptableScore else { continue }
            var copy = cand
            copy.searchIndex = idx
            copy.matchScore = score
            ranked.append(copy)
        }
        return ranked.sorted {
            if $0.matchScore != $1.matchScore { return $0.matchScore > $1.matchScore }
            return $0.searchIndex < $1.searchIndex
        }
    }

    static func sameTcrrryRecording(_ first: LyricSearchCandidate, _ second: LyricSearchCandidate) -> Bool {
        let a1 = normalize(first.artist)
        let a2 = normalize(second.artist)
        return titleIdentityKey(first.title) == titleIdentityKey(second.title)
            && !a1.isEmpty && a1 == a2
            && versionTags(first.title) == versionTags(second.title)
            && first.duration > 0 && second.duration > 0
            && abs(first.duration - second.duration) <= 3.0
    }

    // MARK: - Instrumental / Credit Classifiers & Quality Scoring

    static func isInstrumentalMarkerLine(_ raw: String) -> Bool {
        let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !low.isEmpty else { return false }
        let compact = low.replacingOccurrences(of: #"[\s,，。.!！()（）\[\]【】\-—~·]"#, with: "", options: .regularExpression)
        guard !compact.isEmpty else { return false }
        return compact.contains("纯音乐")
            || compact.contains("純音樂")
            || compact.contains("纯伴奏")
            || compact.contains("纯器乐")
            || compact.contains("没有填词")
            || compact.contains("暂无歌词")
            || compact.contains("没有歌词")
            || compact == "伴奏"
            || compact == "请欣赏"
            || (compact.contains("请欣赏") && compact.count <= 16)
            || compact == "instrumental"
            || compact == "musiconly"
            || compact == "nolyrics"
            || low.contains("[instrumental]")
            || low.contains("(instrumental)")
            || (low.contains("instrumental") && low.count <= 28)
    }

    static func isCreditOrMetaLine(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return true }
        let low = t.lowercased()
        if low.range(of: #"^[\s♪♫♬.…\-~/*—]+$"#, options: .regularExpression) != nil { return true }
        if let colonRange = low.range(of: #"[:：]"#, options: .regularExpression) {
            let head = String(low[..<colonRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if head.count > 0 && head.count <= 14 {
                if creditPrefixes.contains(where: { head == $0 || head.hasPrefix($0) || head.hasSuffix($0) }) {
                    return true
                }
            }
        }
        return false
    }

    static func isEffectivelyInstrumentalOrEmpty(lines: [String]) -> Bool {
        if lines.isEmpty { return true }
        var instMarkers = 0
        var creditLines = 0
        var vocalLines = 0
        for raw in lines {
            let txt = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if txt.isEmpty { continue }
            if isInstrumentalMarkerLine(txt) {
                instMarkers += 1
            } else if isCreditOrMetaLine(txt) {
                creditLines += 1
            } else {
                vocalLines += 1
            }
        }
        if vocalLines == 0 { return true }
        if instMarkers > 0 && vocalLines <= 2 { return true }
        if lines.count <= 3 && creditLines >= 1 && vocalLines <= 1 { return true }
        return false
    }

    static func isEffectivelyInstrumentalOrEmpty(parsedLines: [ParsedLyricLine]) -> Bool {
        if parsedLines.isEmpty { return true }
        var instMarkers = 0
        var creditLines = 0
        var vocalLines = 0
        for item in parsedLines {
            let txt = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !txt.isEmpty {
                if isInstrumentalMarkerLine(txt) { instMarkers += 1 }
                else if isCreditOrMetaLine(txt) { creditLines += 1 }
                else { vocalLines += 1 }
            }
            if let tr = item.translationText, isInstrumentalMarkerLine(tr) {
                instMarkers += 1
            }
        }
        if vocalLines == 0 { return true }
        if instMarkers > 0 && vocalLines <= 2 { return true }
        if parsedLines.count <= 3 && creditLines >= 1 && vocalLines <= 1 { return true }
        return false
    }

    static func tcrrryLyricBody(_ lines: [String]) -> [String] {
        let meaningful = lines.compactMap { raw -> String? in
            let stripped = raw.replacingOccurrences(of: #"^(\[[^\]]+\])+"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !stripped.isEmpty, !isCreditOrMetaLine(stripped) else { return nil }
            return stripped
        }
        let body = meaningful.joined().replacingOccurrences(of: #"[\s,，。.!！?？、]"#, with: "", options: .regularExpression)
        if body.lowercased() == "null" || body.lowercased() == "undefined" { return [] }
        if body.count <= 48 && isInstrumentalMarkerLine(body) { return [] }
        return meaningful
    }

    static func lyricsPrecision(_ parsed: ParsedLyricsResult?) -> Int {
        guard let parsed else { return 0 }
        let lines = parsed.data.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !lines.isEmpty else { return 0 }
        if parsed.type == "None" { return 1 }

        for line in lines {
            let words = line.syllabus.filter {
                !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && $0.timeMs >= 0 && $0.durationMs > 0
            }
            if words.isEmpty { continue }
            if parsed.wordTiming { return 3 }
            if words.count > 1 && words.contains(where: { $0.timeMs != words[0].timeMs }) { return 3 }
            if words.count == 1 {
                let w = words[0]
                if normalizedParserKey(w.text) == normalizedParserKey(line.text)
                    && (w.timeMs > line.startTimeSec * 1000 + 20 || w.timeMs + w.durationMs < line.endTimeSec * 1000 - 20) {
                    return 3
                }
            }
        }
        let hasLine = lines.contains {
            $0.startTimeSec >= 0 && ($0.startTimeSec > 0 || $0.endTimeSec > 0 || parsed.type == "Line" || parsed.lineTiming)
        }
        return hasLine ? 2 : 1
    }

    static func isRichWordHit(_ parsed: ParsedLyricsResult?) -> Bool {
        guard let parsed, lyricsPrecision(parsed) == 3 else { return false }
        let lines = parsed.data
        guard lines.count >= 6 else { return false }
        let wordLines = lines.filter { line in
            line.syllabus.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.durationMs > 0 }
        }.count
        let totalWords = lines.reduce(0) { $0 + $1.syllabus.count }
        return Double(wordLines) / Double(lines.count) >= 0.55 && totalWords >= 20
    }

    static func candidateQuality(_ parsed: ParsedLyricsResult?, matchScore: Double) -> Double {
        guard let parsed else { return 0 }
        let precision = Double(lyricsPrecision(parsed))
        let lines = parsed.data
        let wordLines = lines.filter { line in
            line.syllabus.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.durationMs > 0 }
        }.count
        let wordCoverage = lines.isEmpty ? 0 : Double(wordLines) / Double(lines.count)
        let transCoverage = lines.isEmpty ? 0 : Double(lines.filter { $0.translationText?.isEmpty == false }.count) / Double(lines.count)
        let bodyBonus = Double(min(lines.count, 40)) * 50
        let effPrecision = (precision == 3 && (lines.count < 6 || wordCoverage < 0.55)) ? 1.5 : precision
        return effPrecision * 100_000 + wordCoverage * 10_000 + transCoverage * 1500 + bodyBonus + matchScore * 10
    }

    // MARK: - Multi-Format Parser (YRC / KRC / LRC / Text)

    private struct TempWord {
        var text: String
        var startMs: Double
        var endMs: Double?
    }

    private struct TempLine {
        var text: String
        var startMs: Double?
        var endMs: Double?
        var words: [TempWord]
        var explicitWords: Bool = false
        var translationText: String?
    }

    private static func splitSourceLines(_ content: String) -> [String] {
        let clean = content.hasPrefix("\u{FEFF}") ? String(content.dropFirst()) : content
        return clean.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
    }

    private static func parseTag(_ line: String) -> (String, String)? {
        let ns = line as NSString
        guard let m = reTagLine.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (ns.substring(with: m.range(at: 1)).lowercased(), ns.substring(with: m.range(at: 2)))
    }

    private static func parseTimestampMs(_ value: String, compact: Bool = false) -> Double? {
        let ns = value as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        if let m = reTimestamp.firstMatch(in: value, range: fullRange) {
            let minVal = Double(ns.substring(with: m.range(at: 1))) ?? 0
            let secVal = Double(ns.substring(with: m.range(at: 2))) ?? 0
            if secVal < 60 {
                let fracStr = m.range(at: 3).location != NSNotFound ? ns.substring(with: m.range(at: 3)) : "0"
                let frac = (Double("0." + fracStr) ?? 0) * 1000.0
                let ms = minVal * 60000.0 + secVal * 1000.0 + floor(frac + 0.00001)
                return (ms >= 0 && ms <= maxTimeMs) ? ms : nil
            }
        }
        if compact, let m = reCompactTimestamp.firstMatch(in: value, range: fullRange) {
            let minVal = Double(ns.substring(with: m.range(at: 1))) ?? 0
            let packed = Double(ns.substring(with: m.range(at: 2))) ?? 0
            if packed < 6000 {
                let ms = minVal * 60000.0 + packed * 10.0
                return (ms >= 0 && ms <= maxTimeMs) ? ms : nil
            }
        }
        return nil
    }

    private static func parseLrc(_ content: String, compact: Bool = false) -> (lines: [TempLine], tags: [String: String]) {
        var lines: [TempLine] = []
        var tags: [String: String] = [:]
        let leadRegex = reLeadTimestamp
        let inlineRegex = reInlineTimestamp

        for raw in splitSourceLines(content) {
            if let (k, v) = parseTag(raw) {
                tags[k] = v
                continue
            }
            var body = raw.trimmingCharacters(in: .whitespaces)
            var starts: [Double] = []
            while true {
                let ns = body as NSString
                guard let m = leadRegex.firstMatch(in: body, range: NSRange(location: 0, length: ns.length)),
                      let ts = parseTimestampMs(ns.substring(with: m.range(at: 1)), compact: compact) else {
                    break
                }
                starts.append(ts)
                body = ns.substring(from: m.range.length)
            }
            if starts.isEmpty {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty && !trimmed.hasPrefix("[") {
                    lines.append(TempLine(text: raw, startMs: nil, endMs: nil, words: []))
                }
                continue
            }

            var parsedText = body
            var parsedWords: [TempWord] = []
            do {
                let ns = body as NSString
                let ms = inlineRegex.matches(in: body, range: NSRange(location: 0, length: ns.length))
                if !ms.isEmpty {
                    var valid = true
                    var cursor = 0
                    var prev = starts[0]
                    var words: [TempWord] = []
                    for m in ms {
                        let tsRaw = m.range(at: 1).location != NSNotFound
                            ? ns.substring(with: m.range(at: 1))
                            : ns.substring(with: m.range(at: 2))
                        guard let t = parseTimestampMs(tsRaw, compact: compact) else {
                            valid = false
                            break
                        }
                        if t < prev { valid = false }
                        let chunk = ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                        if !chunk.isEmpty {
                            words.append(TempWord(text: chunk, startMs: prev, endMs: t))
                        }
                        prev = t
                        cursor = m.range.location + m.range.length
                    }
                    if cursor < ns.length {
                        words.append(TempWord(text: ns.substring(from: cursor), startMs: prev, endMs: nil))
                    }
                    if valid {
                        parsedText = words.map(\.text).joined()
                        parsedWords = words
                    }
                }
            }

            for st in starts {
                let shift = st - starts[0]
                let shifted = parsedWords.map { w in
                    TempWord(text: w.text, startMs: w.startMs + shift, endMs: w.endMs.map { $0 + shift })
                }
                lines.append(TempLine(text: parsedText, startMs: st, endMs: nil, words: shifted))
            }
        }
        return applyOffset(lines: lines, tags: tags)
    }

    private static func parseWordFormat(_ content: String, isKrc: Bool) -> (lines: [TempLine], tags: [String: String]) {
        var lines: [TempLine] = []
        var tags: [String: String] = [:]
        let lineRegex = reWordLine
        let tokenRegex: NSRegularExpression? = isKrc ? reKrcToken : reYrcToken

        for raw in splitSourceLines(content) {
            if let (k, v) = parseTag(raw) {
                tags[k] = v
                continue
            }
            let ns = raw as NSString
            guard let m = lineRegex.firstMatch(in: raw, range: NSRange(location: 0, length: ns.length)),
                  let start = Double(ns.substring(with: m.range(at: 1))),
                  let dur = Double(ns.substring(with: m.range(at: 2))) else {
                continue
            }
            let end = start + dur
            guard start >= 0, end <= maxTimeMs else { continue }
            let body = ns.substring(with: m.range(at: 3))
            let bodyNS = body as NSString
            let tokens = tokenRegex?.matches(in: body, range: NSRange(location: 0, length: bodyNS.length)) ?? []
            let prefix = tokens.isEmpty ? body : bodyNS.substring(to: tokens[0].range.location)
            var valid = !tokens.isEmpty && prefix.isEmpty
            var words: [TempWord] = []
            for (idx, tok) in tokens.enumerated() {
                let t0 = Double(bodyNS.substring(with: tok.range(at: 1))) ?? 0
                let td = Double(bodyNS.substring(with: tok.range(at: 2))) ?? 0
                let ws = t0 + (isKrc ? start : 0)
                let we = ws + td
                if ws < start || ws > maxTimeMs || we > maxTimeMs || (end > start && we > end + 2000) {
                    valid = false
                }
                let textStart = tok.range.location + tok.range.length
                let textEnd = (idx + 1 < tokens.count) ? tokens[idx + 1].range.location : bodyNS.length
                let chunk = bodyNS.substring(with: NSRange(location: textStart, length: max(0, textEnd - textStart)))
                words.append(TempWord(text: chunk, startMs: ws, endMs: we))
            }
            let lineText = prefix + words.map(\.text).joined()
            let hasExplicit = valid && words.contains {
                !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && ($0.endMs ?? 0) > $0.startMs
            }
            lines.append(TempLine(
                text: lineText,
                startMs: start,
                endMs: end,
                words: valid ? words : [],
                explicitWords: hasExplicit
            ))
        }

        if lines.isEmpty && content.range(of: #"(?m)^\s*\[\d+:\d{1,2}(?:[.:]\d+)?\]"#, options: .regularExpression) != nil {
            return parseLrc(content)
        }
        return applyOffset(lines: lines, tags: tags)
    }

    private static func applyOffset(lines: [TempLine], tags: [String: String]) -> (lines: [TempLine], tags: [String: String]) {
        guard let offsetStr = tags["offset"], let offset = Double(offsetStr), abs(offset) <= maxTimeMs, offset != 0 else {
            return (lines, tags)
        }
        let shifted = lines.map { line -> TempLine in
            var l = line
            guard let st = l.startMs else { return l }
            let newStart = max(0, st + offset)
            l.startMs = newStart
            if let ed = l.endMs { l.endMs = max(newStart, ed + offset) }
            l.words = l.words.map { w in
                let ws = max(0, w.startMs + offset)
                let we = w.endMs.map { max(ws, $0 + offset) }
                return TempWord(text: w.text, startMs: ws, endMs: we)
            }
            return l
        }
        return (shifted, tags)
    }

    private static func attachKrcLanguages(lines: inout [TempLine], tags: [String: String]) {
        guard let langB64 = tags["language"],
              let raw = Data(base64Encoded: langB64.replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let content = obj["content"] as? [[String: Any]] else {
            return
        }
        for axis in content {
            guard let axisType = axis["type"] as? Int,
                  axisType == 1,
                  let rows = axis["lyricContent"] as? [[String]],
                  rows.count == lines.count else {
                continue
            }
            for i in 0..<lines.count {
                if rows[i].count == 1 {
                    let tr = rows[i][0].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !tr.isEmpty { lines[i].translationText = tr }
                }
            }
        }
    }

    private static func finalizeLines(_ lines: [TempLine], durationMs: Double) -> [TempLine] {
        var ordered = lines.sorted { ($0.startMs ?? .infinity) < ($1.startMs ?? .infinity) }
        var nextStart: Double? = nil
        var lastStart: Double? = nil
        for i in stride(from: ordered.count - 1, through: 0, by: -1) {
            guard let st = ordered[i].startMs else { continue }
            if let ls = lastStart, ls > st { nextStart = ls }
            let wordEnd = ordered[i].words.reduce(st) { max($0, $1.endMs ?? $1.startMs) }
            if ordered[i].endMs == nil {
                if let ns = nextStart {
                    ordered[i].endMs = ns
                } else if durationMs > st && durationMs <= maxTimeMs {
                    ordered[i].endMs = durationMs
                } else {
                    ordered[i].endMs = wordEnd
                }
            }
            ordered[i].endMs = max(ordered[i].endMs ?? st, wordEnd)
            let finalEnd = ordered[i].endMs ?? st
            for wIdx in 0..<ordered[i].words.count {
                if ordered[i].words[wIdx].endMs == nil {
                    ordered[i].words[wIdx].endMs = max(ordered[i].words[wIdx].startMs, finalEnd)
                }
            }
            lastStart = st
        }
        return ordered.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private static func timeMatches(targets: [TempLine], auxiliary: [TempLine]) -> [Int: Int] {
        let timedTargets: [(index: Int, startMs: Double)] = targets.enumerated().compactMap { idx, l in
            guard let st = l.startMs else { return nil }
            return (idx, st)
        }
        guard !timedTargets.isEmpty else { return [:] }
        var matched: [Int: (auxIndex: Int, diff: Double)] = [:]
        for (auxIdx, auxLine) in auxiliary.enumerated() {
            guard let auxStart = auxLine.startMs else { continue }
            var lo = 0
            var hi = timedTargets.count
            while lo < hi {
                let mid = (lo + hi) >> 1
                if timedTargets[mid].startMs < auxStart { lo = mid + 1 } else { hi = mid }
            }
            var bestTarget: (index: Int, diff: Double)?
            for pos in [lo - 1, lo] where pos >= 0 && pos < timedTargets.count {
                let d = abs(timedTargets[pos].startMs - auxStart)
                if bestTarget == nil || d < bestTarget!.diff {
                    bestTarget = (timedTargets[pos].index, d)
                }
            }
            guard let target = bestTarget, target.diff <= auxWindowMs else { continue }
            if let prev = matched[target.index], prev.diff <= target.diff { continue }
            matched[target.index] = (auxIdx, target.diff)
        }
        return matched.mapValues(\.auxIndex)
    }

    private static func bridgeMatches(lines: [TempLine], bridge: [TempLine]) -> [Int: Int] {
        var buckets: [String: [Int]] = [:]
        for (idx, b) in bridge.enumerated() {
            let key = normalizedParserKey(b.text)
            if !key.isEmpty && b.startMs != nil {
                buckets[key, default: []].append(idx)
            }
        }
        var matched: [Int: Int] = [:]
        var used = Set<Int>()
        var last = -1
        for (idx, line) in lines.enumerated() {
            guard let lineStart = line.startMs else { continue }
            var best = -1
            var bestDiff = bridgeWindowMs + 1
            for other in buckets[normalizedParserKey(line.text)] ?? [] {
                guard other > last, !used.contains(other), let bStart = bridge[other].startMs else { continue }
                let dist = abs(lineStart - bStart)
                if dist < bestDiff {
                    best = other
                    bestDiff = dist
                }
            }
            if best >= 0 && bestDiff <= bridgeWindowMs {
                matched[idx] = best
                used.insert(best)
                last = best
            }
        }
        return matched
    }

    private static func attachTranslationAxis(
        lines: inout [TempLine],
        translationRaw: String,
        bridge: [TempLine],
        compact: Bool,
        isYrc: Bool
    ) {
        guard !translationRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let parsed = isYrc ? parseWordFormat(translationRaw, isKrc: false) : parseLrc(translationRaw, compact: compact)
        let aux = finalizeLines(parsed.lines, durationMs: 0).filter { $0.startMs != nil }
        guard !aux.isEmpty else { return }
        let direct = timeMatches(targets: lines, auxiliary: aux)
        let viaBridge = bridge.isEmpty ? [:] : timeMatches(targets: bridge, auxiliary: aux)
        let mainToBridge = bridge.isEmpty ? [:] : bridgeMatches(lines: lines, bridge: bridge)
        for i in 0..<lines.count {
            let auxIdx: Int?
            if let bIdx = mainToBridge[i] {
                auxIdx = viaBridge[bIdx]
            } else {
                auxIdx = direct[i]
            }
            if let auxIdx {
                let tr = aux[auxIdx].text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !tr.isEmpty { lines[i].translationText = tr }
            }
        }
    }

    static func parseFallbackLyrics(payload: RawLyricPayload, songDurationSec: Double) -> ParsedLyricsResult? {
        let fmt = payload.format.lowercased()
        guard ["krc", "krc-base64", "yrc", "lrc", "text"].contains(fmt),
              !payload.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let decodedContent: String
        if fmt == "krc-base64" {
            guard let krc = NativeLyricsCrypto.decodeKrc(base64: payload.content) else { return nil }
            decodedContent = krc
        } else {
            decodedContent = payload.content
        }

        var parsedLines: [TempLine]
        var tags: [String: String] = [:]
        if fmt == "text" {
            parsedLines = splitSourceLines(decodedContent)
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .map { TempLine(text: $0, startMs: nil, endMs: nil, words: []) }
        } else if fmt == "lrc" {
            let p = parseLrc(decodedContent)
            parsedLines = p.lines
            tags = p.tags
        } else {
            let p = parseWordFormat(decodedContent, isKrc: fmt != "yrc")
            parsedLines = p.lines
            tags = p.tags
        }
        guard parsedLines.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            return nil
        }

        if fmt == "krc" || fmt == "krc-base64" {
            attachKrcLanguages(lines: &parsedLines, tags: tags)
        }
        let durMs = max(0, songDurationSec) * 1000.0
        var finalized = finalizeLines(parsedLines, durationMs: durMs)
        let bridge: [TempLine] = payload.lineContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? []
            : finalizeLines(parseLrc(payload.lineContent).lines, durationMs: durMs).filter { $0.startMs != nil }

        let transIsYrc = payload.translationFormat == "yrc"
        attachTranslationAxis(
            lines: &finalized,
            translationRaw: payload.translation,
            bridge: transIsYrc ? [] : bridge,
            compact: fmt == "krc" || fmt == "krc-base64",
            isYrc: transIsYrc
        )

        // 过滤开头前 12 行中的作词/作曲/编曲等制作人员行
        let filtered = finalized.enumerated().compactMap { idx, line -> TempLine? in
            if idx < 12 && isCreditOrMetaLine(line.text) { return nil }
            return line
        }
        let data: [ParsedLyricLine] = filtered.map { line in
            let st = (line.startMs ?? 0) / 1000.0
            let ed = (line.endMs ?? 0) / 1000.0
            let dur = line.startMs == nil ? 0 : max(0, ed - st)
            let words = line.words.compactMap { w -> ParsedLyricWord? in
                guard !w.text.isEmpty else { return nil }
                return ParsedLyricWord(text: w.text, timeMs: w.startMs, durationMs: max(0, (w.endMs ?? w.startMs) - w.startMs))
            }
            return ParsedLyricLine(
                text: line.text,
                startTimeSec: st,
                endTimeSec: ed,
                durationSec: dur,
                syllabus: words,
                translationText: line.translationText,
                explicitWords: line.explicitWords
            )
        }
        let hasLineTiming = filtered.contains { $0.startMs != nil }
        let hasWordTiming = filtered.contains { l in
            l.explicitWords && l.words.contains {
                !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && ($0.endMs ?? 0) > $0.startMs
            }
        }
        var result = ParsedLyricsResult(
            type: hasLineTiming ? "Line" : "None",
            data: data,
            wordTiming: hasWordTiming,
            lineTiming: hasLineTiming
        )
        let prec = lyricsPrecision(result)
        guard prec > 0 else { return nil }
        result.type = (prec == 3) ? "Word" : (prec == 2 ? "Line" : "None")
        return result
    }

    // MARK: - Standard Apple TTML Serialization & Helpers

    private static func fmtSec(_ sec: Double) -> String {
        String(format: "%.3f", max(0, sec))
    }

    static func structuredLyricsToTtml(_ parsed: ParsedLyricsResult) -> String {
        let isWord = lyricsPrecision(parsed) == 3
        var rows: [String] = []
        rows.reserveCapacity(parsed.data.count)

        for (idx, line) in parsed.data.enumerated() {
            let startSec = max(0, line.startTimeSec)
            let endSec = max(startSec + 0.15, line.endTimeSec > 0 ? line.endTimeSec : startSec + 1.5)
            let transXml: String
            if let tr = line.translationText?.trimmingCharacters(in: .whitespacesAndNewlines), !tr.isEmpty {
                transXml = "<span ttm:role=\"x-translation\">\(NativeLyricsCrypto.escapeXml(tr))</span>"
            } else {
                transXml = ""
            }

            if isWord && !line.syllabus.isEmpty {
                var spans: [String] = []
                for w in line.syllabus {
                    let raw = w.text
                    if raw.isEmpty { continue }
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        spans.append(raw)
                        continue
                    }
                    let ws = max(0, w.timeMs / 1000.0)
                    let we = max(ws + 0.04, (w.timeMs + w.durationMs) / 1000.0)
                    let leadRange = raw.range(of: #"^\s+"#, options: .regularExpression)
                    let trailRange = raw.range(of: #"\s+$"#, options: .regularExpression)
                    let lead = leadRange.map { String(raw[$0]) } ?? ""
                    let trail = trailRange.map { String(raw[$0]) } ?? ""
                    spans.append("\(lead)<span begin=\"\(fmtSec(ws))\" end=\"\(fmtSec(we))\">\(NativeLyricsCrypto.escapeXml(trimmed))</span>\(trail)")
                }
                if !spans.isEmpty {
                    rows.append("      <p begin=\"\(fmtSec(startSec))\" end=\"\(fmtSec(endSec))\" itunes:key=\"L\(idx + 1)\" ttm:agent=\"v1\">\(spans.joined())\(transXml)</p>")
                    continue
                }
            }
            let cleanLine = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            rows.append("      <p begin=\"\(fmtSec(startSec))\" end=\"\(fmtSec(endSec))\" itunes:key=\"L\(idx + 1)\" ttm:agent=\"v1\">\(NativeLyricsCrypto.escapeXml(cleanLine))\(transXml)</p>")
        }

        let timingMode = isWord ? "Word" : "Line"
        return ([
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>",
            "<tt xmlns=\"http://www.w3.org/ns/ttml\" xmlns:itunes=\"http://music.apple.com/lyric-ttml-internal\" xmlns:ttm=\"http://www.w3.org/ns/ttml#metadata\" itunes:timing=\"\(timingMode)\">",
            "  <body>",
            "    <div>",
        ] + rows + [
            "    </div>",
            "  </body>",
            "</tt>",
        ]).joined(separator: "\n")
    }

    static func ttmlIsSyllableSynced(_ xml: String) -> Bool {
        if xml.range(of: #"itunes:timing=["']Word["']"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        return xml.range(of: #"<span\b[^>]*\bbegin=["'][^"']+["'][^>]*>"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func ttmlHasTranslations(_ xml: String) -> Bool {
        xml.range(of: #"ttm:role=["']x-translation["']|<translations\b|<translation\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func ttmlPlainLines(_ xml: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"<p\b[^>]*>([\s\S]*?)</p>"#, options: [.caseInsensitive]) else {
            return []
        }
        let ns = xml as NSString
        return regex.matches(in: xml, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            var inner = ns.substring(with: m.range(at: 1))
            inner = inner.replacingOccurrences(
                of: #"<span\b[^>]*ttm:role=["']x-translation["'][^>]*>[\s\S]*?</span>"#,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            inner = inner.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            inner = NativeLyricsCrypto.decodeEntities(inner).trimmingCharacters(in: .whitespacesAndNewlines)
            return inner.isEmpty ? nil : inner
        }
    }

    // MARK: - O(L+T) Monotonic Cross-Source Chinese Translation Backfill

    static func lyricsNeedChineseTranslation(_ rawText: String) -> Bool {
        let stripped = rawText
            .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"&[a-zA-Z#0-9]+;"#, with: " ", options: .regularExpression)
        var hanCount = 0
        var foreignCount = 0
        for scalar in stripped.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) {
                hanCount += 1
            } else if (65...90).contains(v) || (97...122).contains(v)
                || (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) {
                foreignCount += 1
            }
        }
        guard foreignCount >= 24 else { return false }
        return Double(hanCount) / Double(hanCount + foreignCount) < 0.25
    }

    private static func parseTranslationLrcEntries(_ tlyric: String) -> [(timeSec: Double, text: String)] {
        guard !tlyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let parsed = parseLrc(tlyric)
        var out: [(Double, String)] = []
        for line in parsed.lines {
            guard let st = line.startMs else { continue }
            let body = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty || body == "//" || isCreditOrMetaLine(body) || isInstrumentalMarkerLine(body) {
                continue
            }
            out.append((st / 1000.0, body))
        }
        return out.sorted { $0.0 < $1.0 }
    }

    private static func matchMonotonicTranslations(
        lineTimesSec: [Double],
        transEntries: [(timeSec: Double, text: String)],
        toleranceSec: Double = 1.35
    ) -> [String] {
        var results = Array(repeating: "", count: lineTimesSec.count)
        guard !lineTimesSec.isEmpty, !transEntries.isEmpty else { return results }
        var used = Array(repeating: false, count: transEntries.count)
        var cursor = 0
        var prevT = -Double.infinity

        for i in 0..<lineTimesSec.count {
            let t = lineTimesSec[i]
            guard t.isFinite else { continue }
            let minT = t - toleranceSec
            let maxT = t + toleranceSec
            if t < prevT {
                var lo = 0
                var hi = transEntries.count
                while lo < hi {
                    let mid = (lo + hi) >> 1
                    if transEntries[mid].timeSec < minT { lo = mid + 1 } else { hi = mid }
                }
                cursor = lo
            } else {
                while cursor < transEntries.count && (used[cursor] || transEntries[cursor].timeSec < minT) {
                    cursor += 1
                }
            }
            prevT = t

            var bestIdx = -1
            var bestDiff = toleranceSec + 1
            var j = cursor
            while j < transEntries.count && transEntries[j].timeSec <= maxT {
                if !used[j] {
                    let diff = abs(transEntries[j].timeSec - t)
                    if diff <= toleranceSec && diff < bestDiff {
                        bestDiff = diff
                        bestIdx = j
                    }
                }
                j += 1
            }
            if bestIdx >= 0 {
                used[bestIdx] = true
                while cursor < transEntries.count && used[cursor] { cursor += 1 }
                results[i] = transEntries[bestIdx].text
            }
        }
        return results
    }

    static func backfillParsedTranslationsFromLrc(_ parsed: inout ParsedLyricsResult, translationLrc: String, toleranceSec: Double = 1.35) -> Int {
        guard !parsed.data.isEmpty, !parsed.data.contains(where: { $0.translationText?.isEmpty == false }) else {
            return 0
        }
        let entries = parseTranslationLrcEntries(translationLrc)
        guard !entries.isEmpty else { return 0 }
        let matched = matchMonotonicTranslations(
            lineTimesSec: parsed.data.map(\.startTimeSec),
            transEntries: entries,
            toleranceSec: toleranceSec
        )
        var count = 0
        for i in 0..<parsed.data.count {
            let tr = matched[i]
            if !tr.isEmpty && tr != parsed.data[i].text.trimmingCharacters(in: .whitespacesAndNewlines) {
                parsed.data[i].translationText = tr
                count += 1
            }
        }
        return count
    }

    private static func parseTtmlClockSec(_ raw: String) -> Double {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.isEmpty { return .nan }
        if s.hasSuffix("ms"), let v = Double(s.dropLast(2)) { return v * 0.001 }
        if s.hasSuffix("s"), let v = Double(s.dropLast(1)) { return v }
        let parts = s.split(separator: ":").compactMap { Double($0) }
        if parts.count == 3 { return parts[0] * 3600 + parts[1] * 60 + parts[2] }
        if parts.count == 2 { return parts[0] * 60 + parts[1] }
        if parts.count == 1 { return parts[0] }
        return .nan
    }

    static func backfillTtmlTranslationsFromLrc(_ xml: String, translationLrc: String, toleranceSec: Double = 1.35) -> (xml: String, attachedCount: Int) {
        guard !xml.isEmpty, !ttmlHasTranslations(xml) else { return (xml, 0) }
        let entries = parseTranslationLrcEntries(translationLrc)
        guard !entries.isEmpty else { return (xml, 0) }
        guard let pRegex = try? NSRegularExpression(
            pattern: #"(<p\b[^>]*\bbegin=["']([^"']+)["'][^>]*>)([\s\S]*?)(</p>)"#,
            options: [.caseInsensitive]
        ) else {
            return (xml, 0)
        }
        let ns = xml as NSString
        let matches = pRegex.matches(in: xml, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (xml, 0) }

        let times = matches.map { parseTtmlClockSec(ns.substring(with: $0.range(at: 2))) }
        let matched = matchMonotonicTranslations(lineTimesSec: times, transEntries: entries, toleranceSec: toleranceSec)

        var attachedCount = 0
        var out = ""
        var lastIdx = 0
        for (i, m) in matches.enumerated() {
            if m.range.location > lastIdx {
                out += ns.substring(with: NSRange(location: lastIdx, length: m.range.location - lastIdx))
            }
            let tr = matched[i]
            let inner = ns.substring(with: m.range(at: 3))
            let plainLine = inner.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !tr.isEmpty && !plainLine.isEmpty && tr != plainLine && !isCreditOrMetaLine(plainLine) {
                let openTag = ns.substring(with: m.range(at: 1))
                let closeTag = ns.substring(with: m.range(at: 4))
                out += "\(openTag)\(inner)<span ttm:role=\"x-translation\">\(NativeLyricsCrypto.escapeXml(tr))</span>\(closeTag)"
                attachedCount += 1
            } else {
                out += ns.substring(with: m.range)
            }
            lastIdx = m.range.location + m.range.length
        }
        if lastIdx < ns.length {
            out += ns.substring(from: lastIdx)
        }
        if attachedCount > 0 && out.range(of: #"xmlns:ttm="#, options: .caseInsensitive) == nil,
           let ttRange = out.range(of: #"<tt\b"#, options: [.regularExpression, .caseInsensitive]) {
            out.replaceSubrange(ttRange, with: "<tt xmlns:ttm=\"http://www.w3.org/ns/ttml#metadata\"")
        }
        return (out, attachedCount)
    }
}
