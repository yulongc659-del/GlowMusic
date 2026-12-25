import CryptoKit
import Foundation

/// 纯 Swift 手机端原生多源直连逐字歌词引擎（v5 完整移植）：
/// 无需电脑 Bridge，在 iPhone 4G/5G 或 Apple Music 真机联动下直接请求全网多词源：
///   0. 直接曲目 ID 快速通道 (`ne:<id>` / `qq:<mid>`)
///   0.5 iTunes Search & Lookup 跨区归一化（美区英文元数据 -> 官方 Apple Music ID + 简体中文原名）
///   1. LunaBeat TTML Hub（精校逐字 TTML，索引 7 天磁盘缓存）
///   2. Zennmn/am-lyrics（精校逐字 TTML，多 CDN 镜像 + 7 天磁盘缓存）
///   3. AMLL TTML DB（按 Apple Music ID 直连 fastly/cdn jsDelivr）
///   4. QQ 音乐（QRC 3DES 逐字 + 翻译 / LRC 兜底）
///   5. 酷狗音乐（KRC XOR+zlib 逐字 + 内嵌翻译）
///   6. 网易云音乐（直连 + EAPI AES-ECB YRC 逐字 + 翻译）
///   7. 汽水音乐（Soda 逐字/逐行 + 翻译）
///   8. LRCLIB（同步 LRC 兜底）
///   + 非中文歌词自动跨源补全网易云中文翻译
actor NativeLyricsService {
    static let shared = NativeLyricsService()

    private static let cacheVersion = "v1"
    private static let indexTTLSek: TimeInterval = 7 * 24 * 3600 // 7 天，省手机流量
    private static let searchLimit = 20

    private static let lunaBeatBase = "https://2755337087.github.io/ttml-hub/"
    private static let amLyricsIndexURLs = [
        "https://cdn.jsdelivr.net/gh/Zennmn/am-lyrics@main/index.json",
        "https://fastly.jsdelivr.net/gh/Zennmn/am-lyrics@main/index.json",
        "https://raw.githubusercontent.com/Zennmn/am-lyrics/main/index.json",
    ]
    private static let amLyricsRawBases = [
        "https://cdn.jsdelivr.net/gh/Zennmn/am-lyrics@main/",
        "https://fastly.jsdelivr.net/gh/Zennmn/am-lyrics@main/",
        "https://raw.githubusercontent.com/Zennmn/am-lyrics/main/",
    ]
    private static let amllDbBases = [
        "https://fastly.jsdelivr.net/gh/Steve-xmh/amll-ttml-db@main/am-lyrics/",
        "https://cdn.jsdelivr.net/gh/Steve-xmh/amll-ttml-db@main/am-lyrics/",
    ]

    private static let defaultUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    private static let referers: [String: String] = [
        "https://music.163.com/api/cloudsearch/pc": "https://music.163.com/",
        "https://music.163.com/api/song/lyric": "https://music.163.com/",
        "https://interface.music.163.com/eapi/cloudsearch/pc": "https://music.163.com/",
        "https://interface.music.163.com/eapi/song/lyric/v1": "https://music.163.com/",
        "https://shc6.y.qq.com/soso/fcgi-bin/client_search_cp": "https://y.qq.com/",
        "https://shc.y.qq.com/soso/fcgi-bin/client_search_cp": "https://y.qq.com/",
        "https://shc6.y.qq.com/soso/fcgi-bin/search_for_qq_cp": "https://y.qq.com/",
        "https://shc.y.qq.com/soso/fcgi-bin/search_for_qq_cp": "https://y.qq.com/",
        "https://c.y.qq.com/soso/fcgi-bin/search_for_qq_cp": "https://y.qq.com/",
        "https://c.y.qq.com/qqmusic/fcgi-bin/lyric_download.fcg": "https://c.y.qq.com/",
        "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg": "https://y.qq.com/",
    ]

    private static let storefrontLangs: [String: String] = [
        "cn": "zh_cn", "hk": "zh_hk", "tw": "zh_tw",
        "jp": "ja_jp", "kr": "ko_kr", "us": "en_us",
        "gb": "en_gb", "sg": "en_sg",
    ]

    private static let platformLabels: [String: String] = [
        "qq": "QQ 音乐",
        "kugou": "酷狗音乐",
        "netease": "网易云音乐",
        "soda": "汽水音乐",
        "lrclib": "LRCLIB",
    ]

    private let session: URLSession
    private let cacheDir: URL

    private var lunaBeatSongs: [LunaBeatSong]?
    private var lunaBeatByAppleId: [String: LunaBeatSong] = [:]
    private var lunaBeatByNormTitle: [String: [Int]] = [:]
    private var lunaBeatLoadingTask: Task<[LunaBeatSong], Never>?
    private var amLyricsEntries: [AmLyricsEntry]?
    private var amLyricsByAppleId: [String: AmLyricsEntry] = [:]
    private var amLyricsByNormTitle: [String: [Int]] = [:]
    private var amLyricsLoadingTask: Task<[AmLyricsEntry], Never>?
    private var itunesCache: [String: ItunesIdentity] = [:]
    /// 不可达/超时主机的短暂冷却表（仅记录网络传输级失败，不记录 HTTP 404 或主动取消），避免单点被墙拖慢每首歌 6~20 秒 (F37)
    private var failedHostUntil: [String: Date] = [:]
    /// 全主机冷却期间单飞试探锁：同一时刻仅允许一个试探请求，避免并发打满同一故障源 (F37)
    private var activeProbeHost: String?
    private let nowProvider: @Sendable () -> Date

    init(
        cacheDirectory: URL? = nil,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 12
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpAdditionalHeaders = ["User-Agent": Self.defaultUA]
        self.session = URLSession(configuration: cfg)
        self.nowProvider = nowProvider

        if let cacheDirectory {
            try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            self.cacheDir = cacheDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let dir = appSupport.appendingPathComponent("GlowMusic/native-lyrics-cache", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.cacheDir = dir
        }
    }

    /// 启动时静默预热 TTML 索引到内存与哈希表，避免首次切歌被索引下载/解码阻塞
    func prewarmIndexes() async {
        async let lb = ensureLunaBeatIndex()
        async let am = ensureAmLyricsIndex()
        _ = await (lb, am)
    }

    // MARK: - Public Entrypoint & Cache Management

    func resolveAutoLyrics(
        track: TrackItem,
        sourcePref: LyricSourcePref,
        storefront: StorefrontCode,
        autoBackfillTranslation: Bool,
        deferTranslationBackfill: Bool = false,
        force: Bool = false
    ) async -> AutoLyricsResponse {
        let trackIdParam: String
        if track.backend == "netease" {
            trackIdParam = track.rawId.hasPrefix("ne:") ? track.rawId : "ne:\(track.rawId)"
        } else if track.backend == "qq" {
            trackIdParam = track.rawId.hasPrefix("qq:") ? track.rawId : "qq:\(track.rawId)"
        } else {
            trackIdParam = ""
        }
        return await resolveAutoLyrics(
            title: track.title,
            artist: track.artist,
            album: track.album,
            durationSec: track.durationSec,
            sourcePref: sourcePref,
            storefront: storefront,
            trackId: trackIdParam,
            qqSongId: track.qqSongId ?? "",
            autoBackfillTranslation: autoBackfillTranslation,
            deferTranslationBackfill: deferTranslationBackfill,
            force: force
        )
    }

    func resolveAutoLyrics(
        title: String,
        artist: String,
        album: String = "",
        durationSec: Double = 0,
        sourcePref: LyricSourcePref = .auto,
        storefront: StorefrontCode = .us,
        trackId: String = "",
        qqSongId: String = "",
        autoBackfillTranslation: Bool = true,
        deferTranslationBackfill: Bool = false,
        force: Bool = false
    ) async -> AutoLyricsResponse {
        let norm = NativeLyricsMatcher.normalizeTrackQuery(title: title, artist: artist, album: album)
        guard !norm.title.isEmpty else {
            return AutoLyricsResponse(found: false, reason: "EMPTY_TITLE")
        }

        let pref = sourcePref
        let sf = storefront.rawValue.lowercased()
        let cacheURL = cacheURLForQuery(
            normTitle: norm.title,
            normArtist: norm.artist,
            normAlbum: norm.album,
            durationSec: durationSec,
            pref: pref,
            sf: sf,
            trackId: trackId,
            autoBackfillTranslation: autoBackfillTranslation
        )

        if !force, let cached = readCachedResponse(at: cacheURL), cached.found, let c = cached.content, !c.isEmpty {
            var copy = cached
            copy.fromCache = true
            return copy
        }

        var songQuery = LyricSongQuery(
            title: norm.title,
            artist: norm.artist,
            album: norm.album,
            duration: max(0, durationSec)
        )
        var sawInstrumental = false

        // 0. 直接曲目 ID 快速通道 (`ne:<id>` / `qq:<mid>`)
        var directLineFallback: PlatformHit?
        if !trackId.isEmpty {
            if let directHit = await fetchDirectByTrackId(
                trackId: trackId,
                qqSongId: qqSongId,
                songQuery: songQuery,
                sourcePref: pref
            ) {
                if directHit.precision == 3 || pref != .auto {
                    var mutableHit = directHit
                    var backfilled = false
                    if autoBackfillTranslation,
                       !deferTranslationBackfill,
                       mutableHit.provider != "netease",
                       !mutableHit.parsed.data.contains(where: { $0.translationText?.isEmpty == false }),
                       NativeLyricsMatcher.lyricsNeedChineseTranslation(mutableHit.parsed.data.map(\.text).joined(separator: "\n")) {
                        let tLrc = await fetchNetEaseTranslationLrc(queries: [songQuery])
                        if !tLrc.isEmpty,
                           NativeLyricsMatcher.backfillParsedTranslationsFromLrc(&mutableHit.parsed, translationLrc: tLrc) > 0 {
                            backfilled = true
                        }
                    }
                    var resp = buildPlatformResponse(hit: mutableHit, sourcePref: pref)
                    if backfilled {
                        resp.source = (resp.source ?? "") + " + 网易云译"
                        resp.translationBackfilled = true
                    }
                    if !deferTranslationBackfill || !responseNeedsTranslationBackfill(resp, autoBackfill: autoBackfillTranslation) {
                        writeCachedResponse(resp, to: cacheURL)
                    }
                    return resp
                }
                directLineFallback = directHit
            }
        }

        if Task.isCancelled { return AutoLyricsResponse(found: false, reason: "CANCELLED") }

        var result: AutoLyricsResponse?
        var bestHit = directLineFallback
        var harvestedNeteaseTranslation = ""
        var localizedQuery: LyricSongQuery?

        if pref == .auto {
            // 并发竞速核心：
            // - 分支 A：iTunes 跨区归一化 + 3 大精校 TTML 梯队（LunaBeat / am-lyrics / AMLL DB 内部并发）
            // - 分支 B：国内高命中多源直连（QQ / 酷狗 / 网易云 0ms 立即并发起飞，不等 GitHub/iTunes）
            // 策略：TTML 精校优先；若分支 B 先拿到高质量逐字词，给分支 A 最多 0.65s 宽限窗口（缓存 TTML 毫秒级胜出，被墙/慢源绝不拖慢出词）
            let ttmlBranch = Task<TtmlBranchResult, Never> {
                await self.runItunesAndTtmlBranch(songQuery: songQuery, sf: sf, pref: pref)
            }
            let platformBranch = Task<ParallelPlatformBatch, Never> {
                await self.fetchPlatformsInParallel(providers: ["qq", "kugou", "netease"], song: songQuery)
            }

            let (fastBatch, ttmlOutcome): (ParallelPlatformBatch, TtmlBranchResult?) = await withTaskCancellationHandler {
                let batch = await platformBranch.value
                var candidateHit = bestHit
                if let hit = batch.bestHit, candidateHit == nil || hit.quality > candidateHit!.quality {
                    candidateHit = hit
                }
                let hasRichFastHit = candidateHit.map { NativeLyricsMatcher.isRichWordHit($0.parsed) } ?? false
                let outcome: TtmlBranchResult?
                if hasRichFastHit {
                    // 已有高质量逐字结果：仅给精校 TTML 0.65s 极短优先宽限期，不拖慢首帧出词
                    outcome = await awaitWithTimeout(seconds: 0.65, task: ttmlBranch)
                } else {
                    outcome = await ttmlBranch.value
                }
                return (batch, outcome)
            } onCancel: {
                ttmlBranch.cancel()
                platformBranch.cancel()
            }

            if fastBatch.sawInstrumental { sawInstrumental = true }
            if !fastBatch.neteaseTranslation.isEmpty {
                harvestedNeteaseTranslation = fastBatch.neteaseTranslation
            }
            if let hit = fastBatch.bestHit, bestHit == nil || hit.quality > bestHit!.quality {
                bestHit = hit
            }

            if let ttmlRes = ttmlOutcome?.ttmlResult {
                result = ttmlRes
            }
            if let d = ttmlOutcome?.resolvedDuration, d > 0, songQuery.duration <= 0 {
                songQuery.duration = d
            }
            localizedQuery = ttmlOutcome?.localizedQuery

            // 若分支 B 未拿到高质量逐字，但 iTunes 给出汉化译名（如美区英文歌名 -> 国区中文原名），立刻并发补查 QQ/酷狗/网易云
            let bestIsRichNow = bestHit.map { NativeLyricsMatcher.isRichWordHit($0.parsed) } ?? false
            if result == nil, !bestIsRichNow, let lq = localizedQuery, !Task.isCancelled {
                let locBatch = await fetchPlatformsInParallel(providers: ["qq", "kugou", "netease"], song: lq)
                if locBatch.sawInstrumental { sawInstrumental = true }
                if harvestedNeteaseTranslation.isEmpty && !locBatch.neteaseTranslation.isEmpty {
                    harvestedNeteaseTranslation = locBatch.neteaseTranslation
                }
                if let hit = locBatch.bestHit, bestHit == nil || hit.quality > bestHit!.quality {
                    bestHit = hit
                }
            }

            // 仍无高质量逐字时，并发兜底汽水音乐 + LRCLIB
            let finalIsRich = bestHit.map { NativeLyricsMatcher.isRichWordHit($0.parsed) } ?? false
            if result == nil, !finalIsRich, !Task.isCancelled {
                let sodaQuery = localizedQuery ?? songQuery
                let primaryLrcQuery = songQuery
                let secondaryLrcQuery = localizedQuery
                async let sodaTask = fetchFromPlatform(provider: "soda", song: sodaQuery)
                async let lrcTask = fetchFromLrclibBest(primary: primaryLrcQuery, secondary: secondaryLrcQuery)
                let (sodaOut, lrcHit) = await (sodaTask, lrcTask)
                if sodaOut.sawInstrumental { sawInstrumental = true }
                if let sh = sodaOut.hit, bestHit == nil || sh.quality > bestHit!.quality {
                    bestHit = sh
                }
                if bestHit == nil, let lh = lrcHit {
                    bestHit = lh
                }
            }

            if result == nil, var hit = bestHit {
                var backfilled = false
                if autoBackfillTranslation,
                   hit.provider != "netease",
                   !hit.parsed.data.contains(where: { $0.translationText?.isEmpty == false }),
                   NativeLyricsMatcher.lyricsNeedChineseTranslation(hit.parsed.data.map(\.text).joined(separator: "\n")) {
                    // 优先 0ms 直接复用并发批次里网易云已抓回的翻译，零额外请求
                    if !harvestedNeteaseTranslation.isEmpty,
                       NativeLyricsMatcher.backfillParsedTranslationsFromLrc(&hit.parsed, translationLrc: harvestedNeteaseTranslation) > 0 {
                        backfilled = true
                    } else if !deferTranslationBackfill {
                        let qs = [songQuery] + (localizedQuery.map { [$0] } ?? [])
                        let tLrc = await fetchNetEaseTranslationLrc(queries: qs)
                        if !tLrc.isEmpty,
                           NativeLyricsMatcher.backfillParsedTranslationsFromLrc(&hit.parsed, translationLrc: tLrc) > 0 {
                            backfilled = true
                        }
                    }
                }
                var built = buildPlatformResponse(hit: hit, sourcePref: pref)
                if backfilled {
                    built.source = (built.source ?? "") + " + 网易云译"
                    built.translationBackfilled = true
                }
                result = built
            }
        } else {
            // 用户指定了单一词源偏好（ttml / qq / kugou / netease / soda / lrclib）
            let needItunes = pref == .ttml || !NativeLyricsMatcher.containsHan("\(songQuery.title) \(songQuery.artist)")
            let itunes = needItunes ? await lookupItunesTrack(song: songQuery, preferredStorefront: sf) : nil
            let appleIds = itunes?.appleMusicIds ?? []
            if songQuery.duration <= 0, let d = itunes?.duration, d > 0 {
                songQuery.duration = d
            }
            let loc = buildLocalizedQuery(songQuery: songQuery, itunes: itunes)
            localizedQuery = loc.localizedQuery
            let altQueries = localizedQuery.map { [$0] } ?? []
            let primaryQuery = loc.primaryQuery
            let secondaryQuery = loc.secondaryQuery

            if pref == .ttml {
                result = await fetchTtmlTierInParallel(query: songQuery, appleIds: appleIds, altQueries: altQueries, pref: pref)
            } else if pref == .lrclib {
                if var lrcHit = await fetchFromLrclibBest(primary: songQuery, secondary: localizedQuery) {
                    var backfilled = false
                    if autoBackfillTranslation,
                       !deferTranslationBackfill,
                       NativeLyricsMatcher.lyricsNeedChineseTranslation(lrcHit.parsed.data.map(\.text).joined(separator: "\n")) {
                        let qs = [songQuery] + (localizedQuery.map { [$0] } ?? [])
                        let tLrc = await fetchNetEaseTranslationLrc(queries: qs)
                        if !tLrc.isEmpty,
                           NativeLyricsMatcher.backfillParsedTranslationsFromLrc(&lrcHit.parsed, translationLrc: tLrc) > 0 {
                            backfilled = true
                        }
                    }
                    var built = buildPlatformResponse(hit: lrcHit, sourcePref: pref)
                    if backfilled {
                        built.source = (built.source ?? "") + " + 网易云译"
                        built.translationBackfilled = true
                    }
                    result = built
                }
            } else {
                let outcome = await fetchFromPlatform(provider: pref.rawValue, song: primaryQuery)
                if outcome.sawInstrumental { sawInstrumental = true }
                if let hit = outcome.hit, bestHit == nil || hit.quality > bestHit!.quality {
                    bestHit = hit
                }
                let bestIsRich = bestHit.map { NativeLyricsMatcher.isRichWordHit($0.parsed) } ?? false
                if !bestIsRich, let secQuery = secondaryQuery, !Task.isCancelled {
                    let secOut = await fetchFromPlatform(provider: pref.rawValue, song: secQuery)
                    if secOut.sawInstrumental { sawInstrumental = true }
                    if let hit = secOut.hit, bestHit == nil || hit.quality > bestHit!.quality {
                        bestHit = hit
                    }
                }
                if var hit = bestHit {
                    var backfilled = false
                    if autoBackfillTranslation,
                       !deferTranslationBackfill,
                       hit.provider != "netease",
                       !hit.parsed.data.contains(where: { $0.translationText?.isEmpty == false }),
                       NativeLyricsMatcher.lyricsNeedChineseTranslation(hit.parsed.data.map(\.text).joined(separator: "\n")) {
                        let qs = [songQuery] + (localizedQuery.map { [$0] } ?? [])
                        let tLrc = await fetchNetEaseTranslationLrc(queries: qs)
                        if !tLrc.isEmpty,
                           NativeLyricsMatcher.backfillParsedTranslationsFromLrc(&hit.parsed, translationLrc: tLrc) > 0 {
                            backfilled = true
                        }
                    }
                    var built = buildPlatformResponse(hit: hit, sourcePref: pref)
                    if backfilled {
                        built.source = (built.source ?? "") + " + 网易云译"
                        built.translationBackfilled = true
                    }
                    result = built
                }
            }
        }

        // TTML 命中项的外文翻译补全：若并发批次已抓到网易云翻译则 0ms 瞬补，否则按 deferTranslationBackfill 决定是否阻塞
        if var res = result,
           res.format == .ttml,
           res.sourceId == "ttml",
           autoBackfillTranslation,
           let xml = res.content,
           !NativeLyricsMatcher.ttmlHasTranslations(xml),
           NativeLyricsMatcher.lyricsNeedChineseTranslation(NativeLyricsMatcher.ttmlPlainLines(xml).joined(separator: "\n")),
           !Task.isCancelled {
            let tLrc: String
            if !harvestedNeteaseTranslation.isEmpty {
                tLrc = harvestedNeteaseTranslation
            } else if !deferTranslationBackfill {
                let qs = [songQuery] + (localizedQuery.map { [$0] } ?? [])
                tLrc = await fetchNetEaseTranslationLrc(queries: qs)
            } else {
                tLrc = ""
            }
            if !tLrc.isEmpty {
                let filled = NativeLyricsMatcher.backfillTtmlTranslationsFromLrc(xml, translationLrc: tLrc)
                if filled.attachedCount > 0 {
                    res.content = filled.xml
                    res.source = (res.source ?? "") + " + 网易云译"
                    res.translationBackfilled = true
                    result = res
                }
            }
        }

        guard let finalRes = result else {
            return AutoLyricsResponse(
                found: false,
                sourcePref: pref.rawValue,
                instrumental: sawInstrumental,
                reason: sawInstrumental ? "INSTRUMENTAL" : "NOT_FOUND"
            )
        }

        if !deferTranslationBackfill || !responseNeedsTranslationBackfill(finalRes, autoBackfill: autoBackfillTranslation) {
            writeCachedResponse(finalRes, to: cacheURL)
        }
        return finalRes
    }

    /// 两阶段无阻塞翻译补全（F28）：
    /// - 首次网络波动失败时记录较短重试冷却（10 分钟），确认无译文记录 24 小时冷却；
    /// - 下次播放命中原文缓存且已过重试时间窗口时，可自动后台重试一次补齐中文翻译，不再永久锁死缺译缓存。
    func backfillTranslationIfNeeded(
        response: AutoLyricsResponse,
        track: TrackItem,
        sourcePref: LyricSourcePref,
        storefront: StorefrontCode,
        autoBackfillTranslation: Bool
    ) async -> AutoLyricsResponse? {
        let nowSec = nowProvider().timeIntervalSince1970
        guard Self.shouldAttemptTranslationBackfill(for: response, autoBackfill: autoBackfillTranslation, nowSec: nowSec),
              let xml = response.content, !xml.isEmpty else {
            return nil
        }
        let norm = NativeLyricsMatcher.normalizeTrackQuery(title: track.title, artist: track.artist, album: track.album)
        guard !norm.title.isEmpty else { return nil }

        let songQuery = LyricSongQuery(
            title: norm.title,
            artist: norm.artist,
            album: norm.album,
            duration: max(0, track.durationSec)
        )
        let fetchResult = await fetchNetEaseTranslationLrcWithStatus(queries: [songQuery])
        guard !Task.isCancelled else { return nil }

        let trackIdParam: String
        if track.backend == "netease" {
            trackIdParam = track.rawId.hasPrefix("ne:") ? track.rawId : "ne:\(track.rawId)"
        } else if track.backend == "qq" {
            trackIdParam = track.rawId.hasPrefix("qq:") ? track.rawId : "qq:\(track.rawId)"
        } else {
            trackIdParam = ""
        }
        let cacheURL = cacheURLForQuery(
            normTitle: norm.title,
            normArtist: norm.artist,
            normAlbum: norm.album,
            durationSec: track.durationSec,
            pref: sourcePref,
            sf: storefront.rawValue.lowercased(),
            trackId: trackIdParam,
            autoBackfillTranslation: autoBackfillTranslation
        )

        let attemptedAt = nowProvider().timeIntervalSince1970
        if !fetchResult.lrc.isEmpty {
            let filled = NativeLyricsMatcher.backfillTtmlTranslationsFromLrc(xml, translationLrc: fetchResult.lrc)
            if filled.attachedCount > 0 {
                var updated = response
                updated.content = filled.xml
                if !(updated.source ?? "").contains("网易云译") {
                    updated.source = (updated.source ?? "") + " + 网易云译"
                }
                updated.translationBackfilled = true
                updated.translationStatus = "available"
                updated.translationAttemptedAt = attemptedAt
                updated.translationRetryAfter = nil
                writeCachedResponse(updated, to: cacheURL)
                return updated
            }
        }
        // 保留原文缓存供下次秒出词，同时单列翻译失败/无译状态与重试冷却，恢复联网后可自动补齐 (F28)
        var cachedOriginal = response
        cachedOriginal.translationAttemptedAt = attemptedAt
        if fetchResult.hadTransportError {
            cachedOriginal.translationStatus = "failed"
            cachedOriginal.translationRetryAfter = attemptedAt + 600 // 网络故障 10 分钟后允许重试
        } else {
            cachedOriginal.translationStatus = "unavailable"
            cachedOriginal.translationRetryAfter = attemptedAt + 86_400 // 确实无译文 24 小时后再复查
        }
        writeCachedResponse(cachedOriginal, to: cacheURL)
        return nil
    }

    /// 判断是否应对当前歌词（含磁盘缓存命中）执行后台补译：已到重试冷却期且原文仍缺译文时返回 true (F28)
    nonisolated static func shouldAttemptTranslationBackfill(
        for res: AutoLyricsResponse,
        autoBackfill: Bool,
        nowSec: Double = Date().timeIntervalSince1970
    ) -> Bool {
        guard responseNeedsTranslationBackfillStatic(res, autoBackfill: autoBackfill) else {
            return false
        }
        if res.fromCache == true {
            if res.translationStatus == "available" { return false }
            if let retryAfter = res.translationRetryAfter {
                return nowSec >= retryAfter
            }
            // 旧版无 translationStatus 的缓存允许在到期/重新播放时补查一次
            return true
        }
        if let retryAfter = res.translationRetryAfter {
            return nowSec >= retryAfter
        }
        return true
    }

    private func responseNeedsTranslationBackfill(_ res: AutoLyricsResponse, autoBackfill: Bool) -> Bool {
        Self.responseNeedsTranslationBackfillStatic(res, autoBackfill: autoBackfill)
    }

    private nonisolated static func responseNeedsTranslationBackfillStatic(_ res: AutoLyricsResponse, autoBackfill: Bool) -> Bool {
        guard autoBackfill,
              res.found,
              res.translationBackfilled != true,
              res.sourceId != "netease",
              res.format == .ttml,
              let xml = res.content,
              !xml.isEmpty,
              !NativeLyricsMatcher.ttmlHasTranslations(xml) else {
            return false
        }
        return NativeLyricsMatcher.lyricsNeedChineseTranslation(
            NativeLyricsMatcher.ttmlPlainLines(xml).joined(separator: "\n")
        )
    }

    private func cacheURLForQuery(
        normTitle: String,
        normArtist: String,
        normAlbum: String = "",
        durationSec: Double,
        pref: LyricSourcePref,
        sf: String,
        trackId: String,
        autoBackfillTranslation: Bool
    ) -> URL {
        let durBucket = durationSec > 10 ? Int(round(durationSec / 4.0)) : 0
        // 缺少平台 ID 时纳入标准化专辑名，避免录音室版与现场版同名曲缓存互串 (F28)
        let albumHint = trackId.isEmpty ? NativeLyricsMatcher.normalize(normAlbum) : ""
        let rawKey = "\(Self.cacheVersion)|\(pref.rawValue)|\(sf)|\(trackId)|\(autoBackfillTranslation ? "1" : "0")|\(NativeLyricsMatcher.normalize(normTitle))|\(NativeLyricsMatcher.normalize(normArtist))|\(albumHint)|\(durBucket)"
        return cacheFileURL(forKey: rawKey)
    }

    private struct TtmlBranchResult {
        var ttmlResult: AutoLyricsResponse?
        var localizedQuery: LyricSongQuery?
        var resolvedDuration: Double
    }

    private struct ParallelPlatformBatch {
        var bestHit: PlatformHit?
        var neteaseTranslation: String
        var sawInstrumental: Bool
    }

    private func buildLocalizedQuery(
        songQuery: LyricSongQuery,
        itunes: ItunesIdentity?
    ) -> (localizedQuery: LyricSongQuery?, primaryQuery: LyricSongQuery, secondaryQuery: LyricSongQuery?) {
        let locTitle = NativeLyricsCrypto.toSimplifiedChinese(itunes?.localizedTitle ?? itunes?.title ?? "")
        let locArtist = NativeLyricsCrypto.toSimplifiedChinese(itunes?.localizedArtist ?? itunes?.artist ?? "")
        let locAlbum = NativeLyricsCrypto.toSimplifiedChinese(itunes?.localizedAlbum ?? itunes?.album ?? "")
        let hasLocalizedVariant = !locTitle.isEmpty && (
            NativeLyricsMatcher.normalize(locTitle) != NativeLyricsMatcher.normalize(songQuery.title)
            || (!locArtist.isEmpty && NativeLyricsMatcher.normalize(locArtist) != NativeLyricsMatcher.normalize(songQuery.artist))
        )
        let localizedQuery: LyricSongQuery? = hasLocalizedVariant
            ? LyricSongQuery(
                title: locTitle,
                artist: locArtist.isEmpty ? songQuery.artist : locArtist,
                album: locAlbum.isEmpty ? songQuery.album : locAlbum,
                duration: songQuery.duration
            )
            : nil
        let preferLocalizedFirst: Bool
        if let lq = localizedQuery {
            preferLocalizedFirst = (NativeLyricsMatcher.containsCjk(lq.title) || NativeLyricsMatcher.containsCjk(lq.artist))
                && (!NativeLyricsMatcher.containsCjk(songQuery.title) || (!songQuery.artist.isEmpty && !NativeLyricsMatcher.containsCjk(songQuery.artist)))
        } else {
            preferLocalizedFirst = false
        }
        let primaryQuery = preferLocalizedFirst ? (localizedQuery ?? songQuery) : songQuery
        let secondaryQuery = preferLocalizedFirst ? songQuery : localizedQuery
        return (localizedQuery, primaryQuery, secondaryQuery)
    }

    private func runItunesAndTtmlBranch(
        songQuery: LyricSongQuery,
        sf: String,
        pref: LyricSourcePref
    ) async -> TtmlBranchResult {
        let itunes = await lookupItunesTrack(song: songQuery, preferredStorefront: sf)
        var effectiveQuery = songQuery
        if effectiveQuery.duration <= 0, let d = itunes?.duration, d > 0 {
            effectiveQuery.duration = d
        }
        let loc = buildLocalizedQuery(songQuery: effectiveQuery, itunes: itunes)
        let appleIds = itunes?.appleMusicIds ?? []
        let altQueries = loc.localizedQuery.map { [$0] } ?? []
        let ttml = await fetchTtmlTierInParallel(
            query: effectiveQuery,
            appleIds: appleIds,
            altQueries: altQueries,
            pref: pref
        )
        return TtmlBranchResult(
            ttmlResult: ttml,
            localizedQuery: loc.localizedQuery,
            resolvedDuration: effectiveQuery.duration
        )
    }

    private func fetchTtmlTierInParallel(
        query: LyricSongQuery,
        appleIds: [String],
        altQueries: [LyricSongQuery],
        pref: LyricSourcePref
    ) async -> AutoLyricsResponse? {
        guard !Task.isCancelled else { return nil }
        // TaskGroup 并发竞速：任一精校 TTML 源率先命中即刻取消其余慢源并返回，避免被单个超时镜像拖垮 0.65s 宽限窗
        return await withTaskGroup(of: AutoLyricsResponse?.self) { group in
            group.addTask { await self.fetchFromLunaBeat(query: query, appleIds: appleIds, altQueries: altQueries, pref: pref) }
            group.addTask { await self.fetchFromAmLyrics(query: query, appleIds: appleIds, altQueries: altQueries, pref: pref) }
            group.addTask { await self.fetchFromAmllDb(query: query, appleIds: appleIds, pref: pref) }
            for await candidate in group {
                if let hit = candidate {
                    group.cancelAll()
                    return hit
                }
            }
            return nil
        }
    }

    private func fetchPlatformsInParallel(providers: [String], song: LyricSongQuery) async -> ParallelPlatformBatch {
        enum BatchEvent: Sendable {
            case result(String, PlatformFetchOutcome)
            case graceExpired
        }
        return await withTaskGroup(of: BatchEvent.self) { group in
            for p in providers {
                group.addTask {
                    let out = await self.fetchFromPlatform(provider: p, song: song)
                    return .result(p, out)
                }
            }
            var best: PlatformHit?
            var neTrans = ""
            var sawInst = false
            var remaining = providers.count
            var graceScheduled = false

            while remaining > 0, let event = await group.next() {
                switch event {
                case .graceExpired:
                    // 已有高质量逐字词且 350ms 宽限期已过：立即返回，避免被单个慢/超时源拖慢整首出词 (F20)
                    group.cancelAll()
                    return ParallelPlatformBatch(bestHit: best, neteaseTranslation: neTrans, sawInstrumental: sawInst)
                case .result(let provider, let outcome):
                    remaining -= 1
                    if outcome.sawInstrumental { sawInst = true }
                    if provider == "netease", !outcome.rawTranslationLrc.isEmpty {
                        neTrans = outcome.rawTranslationLrc
                    }
                    if let hit = outcome.hit {
                        if best == nil || hit.quality > best!.quality {
                            best = hit
                        }
                    }
                    if !graceScheduled,
                       remaining > 0,
                       let cur = best,
                       NativeLyricsMatcher.isRichWordHit(cur.parsed) {
                        graceScheduled = true
                        group.addTask {
                            try? await Task.sleep(for: .milliseconds(350))
                            return .graceExpired
                        }
                    }
                }
            }
            group.cancelAll()
            return ParallelPlatformBatch(bestHit: best, neteaseTranslation: neTrans, sawInstrumental: sawInst)
        }
    }

    private func fetchFromLrclibBest(primary: LyricSongQuery, secondary: LyricSongQuery?) async -> PlatformHit? {
        if let hit = await fetchFromLrclib(song: primary) {
            return hit
        }
        if let sec = secondary, !Task.isCancelled {
            return await fetchFromLrclib(song: sec)
        }
        return nil
    }

    private func awaitWithTimeout<T: Sendable>(seconds: Double, task: Task<T, Never>) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask {
                await task.value
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if first == nil {
                task.cancel()
            }
            return first
        }
    }

    func cacheStatistics() -> (lyricCount: Int, totalBytes: Int64) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (0, 0)
        }
        var count = 0
        var bytes: Int64 = 0
        for u in urls {
            let name = u.lastPathComponent
            if name.hasPrefix("\(Self.cacheVersion)-") && name.hasSuffix(".json") {
                count += 1
            }
            if let size = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                bytes += Int64(size)
            }
        }
        return (count, bytes)
    }

    func clearDiskCache(includeIndexes: Bool = false) {
        guard let urls = try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil) else {
            return
        }
        for u in urls {
            let name = u.lastPathComponent
            let isIndex = (name == "lunabeat-songs.json" || name == "zennmn-am-lyrics-index.json")
            if isIndex && !includeIndexes { continue }
            try? FileManager.default.removeItem(at: u)
        }
        if includeIndexes {
            lunaBeatSongs = nil
            lunaBeatByAppleId.removeAll()
            lunaBeatByNormTitle.removeAll()
            amLyricsEntries = nil
            amLyricsByAppleId.removeAll()
            amLyricsByNormTitle.removeAll()
        }
        itunesCache.removeAll()
        failedHostUntil.removeAll()
    }

    // MARK: - Internal Models

    private struct PlatformHit {
        var provider: String
        var candidate: LyricSearchCandidate
        var parsed: ParsedLyricsResult
        var precision: Int
        var quality: Double
        var directHit: Bool = false
    }

    private struct PlatformFetchOutcome {
        var hit: PlatformHit?
        var sawInstrumental: Bool
        var rawTranslationLrc: String = ""
    }

    private struct ItunesIdentity {
        var appleMusicIds: [String]
        var title: String?
        var artist: String?
        var album: String?
        var storefront: String?
        var duration: Double
        var localizedTitle: String?
        var localizedArtist: String?
        var localizedAlbum: String?
    }

    private struct LunaBeatManifest: Decodable {
        var index: String?
    }

    private struct LunaBeatIndexFile: Decodable {
        var songs: [LunaBeatSong]?
    }

    private struct LunaBeatSourceIds: Decodable {
        var appleMusicId: [String]?

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if let arr = try? c.decode([String].self, forKey: .appleMusicId) {
                appleMusicId = arr
            } else if let ints = try? c.decode([Int64].self, forKey: .appleMusicId) {
                appleMusicId = ints.map(String.init)
            } else {
                appleMusicId = nil
            }
        }

        enum CodingKeys: String, CodingKey { case appleMusicId }
    }

    private struct LunaBeatSong: Decodable {
        var title: String?
        var artists: [String]?
        var album: String?
        var albums: [String]?
        var path: String?
        var sourceIds: LunaBeatSourceIds?
    }

    private struct AmLyricsIndexFile: Decodable {
        var entries: [AmLyricsEntry]?
    }

    private struct AmLyricsEntry: Decodable {
        var enabled: Bool?
        var title: String?
        var artist: String?
        var album: String?
        var path: String?
        var appleMusicId: String?
        var alternateIds: [String]?

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try? c.decode(Bool.self, forKey: .enabled)
            title = try? c.decode(String.self, forKey: .title)
            artist = try? c.decode(String.self, forKey: .artist)
            album = try? c.decode(String.self, forKey: .album)
            path = try? c.decode(String.self, forKey: .path)
            if let s = try? c.decode(String.self, forKey: .appleMusicId) {
                appleMusicId = s
            } else if let i = try? c.decode(Int64.self, forKey: .appleMusicId) {
                appleMusicId = String(i)
            }
            if let arr = try? c.decode([String].self, forKey: .alternateIds) {
                alternateIds = arr
            } else if let ints = try? c.decode([Int64].self, forKey: .alternateIds) {
                alternateIds = ints.map(String.init)
            }
        }

        enum CodingKeys: String, CodingKey {
            case enabled, title, artist, album, path, appleMusicId, alternateIds
        }
    }

    // MARK: - HTTP & Disk Helpers

    private func cacheFileURL(forKey key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.prefix(20).map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent("\(Self.cacheVersion)-\(hex).json")
    }

    // MARK: - F39: TTML 候选结构校验（防 HTML 报错页/残缺 XML 误入缓存）

    private static let maxTtmlCandidateBytes = 2 * 1024 * 1024 // 2 MiB 安全上限

    private final class TtmlStructureValidator: NSObject, XMLParserDelegate {
        private(set) var rootLocalName: String?
        private(set) var rootNamespace: String?
        private(set) var paragraphCount: Int = 0
        private(set) var paragraphLines: [String] = []
        private var inMetadata = false
        private var inParagraph = false
        private var currentParagraphText = ""

        private static func localName(of elementName: String) -> String {
            if let colon = elementName.lastIndex(of: ":") {
                return String(elementName[elementName.index(after: colon)...]).lowercased()
            }
            return elementName.lowercased()
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let local = Self.localName(of: elementName)
            if rootLocalName == nil {
                rootLocalName = local
                rootNamespace = attributeDict["xmlns"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            if local == "metadata" {
                inMetadata = true
                return
            }
            if !inMetadata && local == "p" {
                paragraphCount += 1
                inParagraph = true
                currentParagraphText = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inParagraph && !inMetadata {
                currentParagraphText.append(string)
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let local = Self.localName(of: elementName)
            if local == "metadata" {
                inMetadata = false
            } else if local == "p" && inParagraph {
                let cleaned = currentParagraphText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    paragraphLines.append(cleaned)
                }
                inParagraph = false
                currentParagraphText = ""
            }
        }
    }

    /// F39 统一 TTML 候选结构校验：
    /// 1) 拒绝空文本、超 2MiB 异常载荷、HTML 提示页；
    /// 2) 使用 XMLParser 校验完整合法 XML 且根节点为 `tt`（支持命名空间前缀 `t:tt`）；
    /// 3) 若声明默认 `xmlns` 必须为 TTML/TTAF 命名空间（阻断 XHTML/SVG）；
    /// 4) 存在至少 1 条非纯音乐/非空 `<p>` 可展示正文（兼容合法行级与逐字歌词）。
    nonisolated static func validateTtmlCandidate(_ xml: String) -> Bool {
        let trimmed = xml.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxTtmlCandidateBytes else { return false }

        let headLower = String(trimmed.prefix(512)).lowercased()
        if headLower.contains("<!doctype html") || headLower.contains("<html") {
            return false
        }
        guard let data = trimmed.data(using: .utf8) else { return false }

        let validator = TtmlStructureValidator()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = validator
        guard parser.parse(), parser.parserError == nil else {
            return false
        }
        guard validator.rootLocalName == "tt" else {
            return false
        }
        if let ns = validator.rootNamespace, !ns.isEmpty {
            if !ns.contains("ttml") && !ns.contains("ttaf") {
                return false
            }
        }
        guard validator.paragraphCount > 0, !validator.paragraphLines.isEmpty else {
            return false
        }
        return !NativeLyricsMatcher.isEffectivelyInstrumentalOrEmpty(lines: validator.paragraphLines)
    }

    private func readCachedResponse(at url: URL) -> AutoLyricsResponse? {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(AutoLyricsResponse.self, from: data) else {
            return nil
        }
        // F39: 命中旧版磁盘缓存时复核 TTML 文档结构，损坏或 HTML 误存的坏缓存自动跳过重拉
        if decoded.found, decoded.format == .ttml {
            guard let content = decoded.content, Self.validateTtmlCandidate(content) else {
                return nil
            }
        }
        return decoded
    }

    private var diskCacheWriteCount: Int = 0
    private static let maxDiskCacheFiles = 500
    private static let maxDiskCacheBytes = 25 * 1024 * 1024

    private func writeCachedResponse(_ resp: AutoLyricsResponse, to url: URL) {
        // F39: 严禁将损坏 XML 或 HTML 报错页写入正缓存，避免污染磁盘缓存
        if resp.found, resp.format == .ttml {
            guard let content = resp.content, Self.validateTtmlCandidate(content) else {
                return
            }
        }
        if let data = try? JSONEncoder().encode(resp) {
            try? data.write(to: url, options: .atomic)
            diskCacheWriteCount += 1
            if diskCacheWriteCount == 1 || diskCacheWriteCount % 32 == 0 {
                let dir = url.deletingLastPathComponent()
                Task.detached(priority: .utility) {
                    Self.pruneDiskCacheDirectory(dir)
                }
            }
        }
    }

    static func pruneDiskCacheDirectory(_ dir: URL) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else {
            return
        }
        var items: [(url: URL, mod: Date, size: Int)] = []
        var totalSize = 0
        for u in urls where u.lastPathComponent.hasPrefix("\(cacheVersion)-") && u.pathExtension == "json" {
            guard let vals = try? u.resourceValues(forKeys: keys), vals.isRegularFile == true else { continue }
            let sz = vals.fileSize ?? 0
            totalSize += sz
            items.append((u, vals.contentModificationDate ?? .distantPast, sz))
        }
        guard items.count > maxDiskCacheFiles || totalSize > maxDiskCacheBytes else { return }
        items.sort { $0.mod < $1.mod }
        var remainingCount = items.count
        var remainingBytes = totalSize
        for entry in items {
            guard remainingCount > maxDiskCacheFiles || remainingBytes > maxDiskCacheBytes else { break }
            try? fm.removeItem(at: entry.url)
            remainingCount -= 1
            remainingBytes -= entry.size
        }
    }

    private func buildURL(_ base: String, query: [(String, String)]) -> URL? {
        guard var comp = URLComponents(string: base) else { return nil }
        if !query.isEmpty {
            comp.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        }
        return comp.url
    }

    private func formEncode(_ params: [(String, String)]) -> Data {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let encoded = params.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }

    private func isHostCoolingDown(_ url: URL) -> Bool {
        let now = nowProvider()
        guard let host = url.host?.lowercased(), let until = failedHostUntil[host] else { return false }
        if now < until { return true }
        failedHostUntil.removeValue(forKey: host)
        return false
    }

    func recordHostTransportFailure(_ url: URL, error: Error) {
        // 主动取消绝不计入主机网络故障冷却 (F37)
        guard !Task.isCancelled,
              let host = url.host?.lowercased(),
              let urlErr = error as? URLError,
              urlErr.code != .cancelled else { return }
        let now = nowProvider()
        switch urlErr.code {
        case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed, .secureConnectionFailed:
            failedHostUntil[host] = now.addingTimeInterval(180)
        default:
            break
        }
    }

    /// 按完整 URL 去重并选出本轮竞速目标（F37）：
    /// - 保留同镜像域名下不同候选 appleId 的独立路径，避免误丢次选 ID；
    /// - 有未冷却主机时全部参与竞速；
    /// - 全部主机冷却时选择「冷却最早到期」的单个主机做单飞试探，失败后自动轮换到其他主机。
    func selectMirrorTargets(from parsed: [URL]) -> (targets: [URL], probeHost: String?) {
        var uniqueUrls: [URL] = []
        var seenUrls = Set<String>()
        for url in parsed {
            if seenUrls.insert(url.absoluteString).inserted {
                uniqueUrls.append(url)
            }
        }
        guard !uniqueUrls.isEmpty else { return ([], nil) }

        let healthy = uniqueUrls.filter { !isHostCoolingDown($0) }
        if !healthy.isEmpty {
            return (healthy, nil)
        }

        // 全部主机均在冷却中：同一时刻只允许一个试探请求，避免多首并发查词集中轰炸同一主机
        if activeProbeHost != nil {
            return ([], nil)
        }
        let chosen = uniqueUrls.min { lhs, rhs in
            let lUntil = failedHostUntil[(lhs.host ?? "").lowercased()] ?? .distantPast
            let rUntil = failedHostUntil[(rhs.host ?? "").lowercased()] ?? .distantPast
            return lUntil < rUntil
        } ?? uniqueUrls[0]
        let chosenHost = (chosen.host ?? chosen.absoluteString).lowercased()
        activeProbeHost = chosenHost
        return ([chosen], chosenHost)
    }

    func finishMirrorProbe(host: String, succeeded: Bool) {
        if activeProbeHost == host {
            activeProbeHost = nil
        }
        if succeeded {
            failedHostUntil.removeValue(forKey: host)
        } else {
            // 试探仍失败时推迟该主机到当前最晚冷却之后（短轮换冷却 ≥ 30s），让下一轮自动轮换到其他主机
            let now = nowProvider()
            let maxOtherUntil = failedHostUntil
                .filter { $0.key != host }
                .values
                .max() ?? now
            failedHostUntil[host] = max(now.addingTimeInterval(30), maxOtherUntil.addingTimeInterval(5))
        }
    }

    private func requestData(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 4.5
    ) async throws -> Data {
        try Task.checkCancellation()
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.httpBody = body
        req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")

        let originPath = "\(url.scheme ?? "https")://\(url.host ?? "")\(url.path)"
        if let ref = Self.referers[originPath], headers["Referer"] == nil {
            req.setValue(ref, forHTTPHeaderField: "Referer")
        }
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            recordHostTransportFailure(url, error: error)
            throw error
        }
        try Task.checkCancellation()
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        if let host = url.host?.lowercased() {
            failedHostUntil.removeValue(forKey: host)
        }
        return data
    }

    private func requestJSONObject(
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval = 4.5
    ) async throws -> Any {
        var hdrs = headers
        if hdrs["Accept"] == nil { hdrs["Accept"] = "application/json" }
        let data = try await requestData(url: url, method: method, headers: hdrs, body: body, timeout: timeout)
        if let obj = try? JSONSerialization.jsonObject(with: data) {
            return obj
        }
        if let text = NativeLyricsCrypto.decodeTextUTF8OrGBK(data),
           let utf8 = text.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: utf8) {
            return obj
        }
        throw URLError(.cannotParseResponse)
    }

    /// 并发竞速拉取多镜像文本：首个返回有效非空内容即刻取消其余镜像，自动跳过近期超时主机并在全冷却时单飞轮换试探 (F37)
    private func fetchTextWithMirrors(_ urlStrings: [String], timeout: TimeInterval = 3.5) async -> String {
        let parsed = urlStrings.compactMap { URL(string: $0) }
        guard !parsed.isEmpty else { return "" }
        let selection = selectMirrorTargets(from: parsed)
        let targets = selection.targets
        guard !targets.isEmpty else { return "" }

        if let probeHost = selection.probeHost {
            var succeeded = false
            defer { finishMirrorProbe(host: probeHost, succeeded: succeeded) }
            if let data = try? await requestData(url: targets[0], headers: ["User-Agent": "GlowMusic/2.6"], timeout: timeout),
               let txt = String(data: data, encoding: .utf8), !txt.isEmpty {
                succeeded = true
                return txt
            }
            return ""
        }
        if targets.count == 1 {
            if let data = try? await requestData(url: targets[0], headers: ["User-Agent": "GlowMusic/2.6"], timeout: timeout),
               let txt = String(data: data, encoding: .utf8), !txt.isEmpty {
                return txt
            }
            return ""
        }
        return await withTaskGroup(of: String?.self) { group in
            for url in targets {
                group.addTask {
                    if let data = try? await self.requestData(url: url, headers: ["User-Agent": "GlowMusic/2.6"], timeout: timeout),
                       let txt = String(data: data, encoding: .utf8), !txt.isEmpty {
                        return txt
                    }
                    return nil
                }
            }
            for await hit in group {
                if let txt = hit, !txt.isEmpty {
                    group.cancelAll()
                    return txt
                }
            }
            return ""
        }
    }

    private func buildPlatformResponse(hit: PlatformHit, sourcePref: LyricSourcePref) -> AutoLyricsResponse {
        let isWord = hit.precision == 3
        let label = Self.platformLabels[hit.provider] ?? hit.provider
        let ttml = NativeLyricsMatcher.structuredLyricsToTtml(hit.parsed)
        let suffix = hit.directHit ? " · 精确 ID" : ""
        return AutoLyricsResponse(
            found: true,
            fromCache: false,
            source: "\(label) (直连\(isWord ? "逐字" : "逐行")\(suffix))",
            sourceId: hit.provider,
            sourcePref: sourcePref.rawValue,
            format: .ttml,
            syllableSynced: isWord,
            translationBackfilled: false,
            instrumental: false,
            content: ttml,
            translationLrc: nil,
            matchedTitle: hit.candidate.title,
            matchedArtist: hit.candidate.artist,
            reason: nil
        )
    }

    // MARK: - Step 0: Direct Track-ID Fast Path (`ne:` / `qq:`)

    private func fetchDirectByTrackId(
        trackId: String,
        qqSongId: String,
        songQuery: LyricSongQuery,
        sourcePref: LyricSourcePref
    ) async -> PlatformHit? {
        let raw = trackId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }

        if raw.hasPrefix("ne:") && (sourcePref == .auto || sourcePref == .netease) {
            let id = String(raw.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            if id.allSatisfy(\.isNumber), !id.isEmpty {
                let cand = LyricSearchCandidate(
                    id: id, title: songQuery.title, artist: songQuery.artist,
                    album: songQuery.album, duration: songQuery.duration, searchIndex: 0
                )
                if let payload = await fetchNeteaseLyrics(id: id, songDuration: songQuery.duration),
                   let parsed = NativeLyricsMatcher.parseFallbackLyrics(payload: payload, songDurationSec: songQuery.duration) {
                    let prec = NativeLyricsMatcher.lyricsPrecision(parsed)
                    if prec >= 2 && !NativeLyricsMatcher.isEffectivelyInstrumentalOrEmpty(parsedLines: parsed.data) {
                        return PlatformHit(
                            provider: "netease",
                            candidate: cand,
                            parsed: parsed,
                            precision: prec,
                            quality: NativeLyricsMatcher.candidateQuality(parsed, matchScore: 110),
                            directHit: true
                        )
                    }
                }
            }
        }

        if raw.hasPrefix("qq:") && (sourcePref == .auto || sourcePref == .qq) {
            let mid = String(raw.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !mid.isEmpty {
                let cand = LyricSearchCandidate(
                    id: mid, title: songQuery.title, artist: songQuery.artist,
                    album: songQuery.album, duration: songQuery.duration, searchIndex: 0,
                    qqSongId: qqSongId.isEmpty ? nil : qqSongId
                )
                if let payload = await fetchQqLyrics(candidate: cand),
                   let parsed = NativeLyricsMatcher.parseFallbackLyrics(payload: payload, songDurationSec: songQuery.duration) {
                    let prec = NativeLyricsMatcher.lyricsPrecision(parsed)
                    if prec >= 2 && !NativeLyricsMatcher.isEffectivelyInstrumentalOrEmpty(parsedLines: parsed.data) {
                        return PlatformHit(
                            provider: "qq",
                            candidate: cand,
                            parsed: parsed,
                            precision: prec,
                            quality: NativeLyricsMatcher.candidateQuality(parsed, matchScore: 110),
                            directHit: true
                        )
                    }
                }
            }
        }

        return nil
    }

    // MARK: - Step 0.5: iTunes Search + Cross-Storefront Localization

    private func lookupItunesTrack(song: LyricSongQuery, preferredStorefront: String) async -> ItunesIdentity? {
        let title = song.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = song.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = song.album.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        let sfCode = Self.storefrontLangs[preferredStorefront] != nil ? preferredStorefront : "cn"
        let expectedMs = song.duration > 0 ? round(song.duration * 1000) : 0
        let cacheKey = [sfCode, title, artist, album, String(Int(expectedMs / 2000))]
            .map { NativeLyricsMatcher.normalize($0) }
            .joined(separator: "|")
        if let hit = itunesCache[cacheKey] { return hit }

        let needsEnglishFirst = !NativeLyricsMatcher.containsCjk(title)
            || (!artist.isEmpty && !NativeLyricsMatcher.containsCjk(artist))
        var storefronts: [(country: String, lang: String)] = []
        var seenSf = Set<String>()
        let appendSf: (String) -> Void = { code in
            if seenSf.insert(code).inserted, let lang = Self.storefrontLangs[code] {
                storefronts.append((code, lang))
            }
        }
        if needsEnglishFirst {
            if sfCode != "cn" && sfCode != "us" { appendSf(sfCode) }
            appendSf("us")
            appendSf("cn")
        } else {
            appendSf(sfCode)
            appendSf("cn")
            appendSf("us")
        }

        let inputVersions = NativeLyricsMatcher.versionTags(title)
        var scoredIds: [String: Double] = [:]
        var bestScore: Double = 0
        var bestMatch: (id: String, title: String, artist: String, album: String, sf: String, duration: Double)?

        struct SearchOutcome {
            var scoredIds: [String: Double]
            var bestScore: Double
            var bestMatch: (id: String, title: String, artist: String, album: String, sf: String, duration: Double)?
        }

        func searchOneStorefront(sf: (country: String, lang: String), searchTitle: String, searchArtist: String) async -> SearchOutcome {
            if Task.isCancelled { return SearchOutcome(scoredIds: [:], bestScore: 0, bestMatch: nil) }
            let core = NativeLyricsMatcher.coreTitle(searchTitle)
            let q = "\(core.isEmpty ? searchTitle : core) \(searchArtist)".trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = buildURL("https://itunes.apple.com/search", query: [
                ("term", q), ("media", "music"), ("entity", "song"),
                ("limit", "12"), ("country", sf.country), ("lang", sf.lang),
            ]) else { return SearchOutcome(scoredIds: [:], bestScore: 0, bestMatch: nil) }
            guard let root = try? await requestJSONObject(url: url, timeout: 2.4) as? [String: Any],
                  let results = root["results"] as? [[String: Any]] else {
                return SearchOutcome(scoredIds: [:], bestScore: 0, bestMatch: nil)
            }

            var localScored: [String: Double] = [:]
            var localBestScore: Double = 0
            var localBest: (id: String, title: String, artist: String, album: String, sf: String, duration: Double)?

            for (idx, cand) in results.enumerated() {
                guard (cand["kind"] as? String) == "song",
                      let tidVal = cand["trackId"] else { continue }
                let id = "\(tidVal)"
                let cTitle = (cand["trackName"] as? String) ?? ""
                let cArtist = (cand["artistName"] as? String) ?? ""
                let cAlbum = (cand["collectionName"] as? String) ?? ""
                let cMs = (cand["trackTimeMillis"] as? Double) ?? Double(cand["trackTimeMillis"] as? Int ?? 0)

                if NativeLyricsMatcher.versionTags(cTitle) != inputVersions { continue }
                if expectedMs > 10000 && cMs > 10000 && abs(expectedMs - cMs) > 12000 { continue }

                let sCore = NativeLyricsMatcher.coreTitle(searchTitle)
                let cCore = NativeLyricsMatcher.coreTitle(cTitle)
                let tSim = NativeLyricsMatcher.textSimilarity(sCore.isEmpty ? searchTitle : sCore, cCore.isEmpty ? cTitle : cCore)
                let aSim = searchArtist.isEmpty ? 0.7 : NativeLyricsMatcher.textSimilarity(searchArtist, cArtist)
                let albSim = (!album.isEmpty && !cAlbum.isEmpty) ? NativeLyricsMatcher.textSimilarity(album, cAlbum) : 0
                let durBonus = (expectedMs > 0 && cMs > 0) ? NativeLyricsMatcher.durationScore(expectedMs: expectedMs, candidateMs: cMs) : 0

                if tSim < 0.65 { continue }
                if !searchArtist.isEmpty && aSim < 0.45
                    && !NativeLyricsMatcher.artistsCompatible(
                        wantedArtist: NativeLyricsMatcher.normalize(searchArtist),
                        foundArtist: NativeLyricsMatcher.normalize(cArtist),
                        rawWanted: searchArtist, rawFound: cArtist
                    ) {
                    continue
                }
                let score = tSim * 50 + aSim * 25 + albSim * 15 + durBonus + Double(max(0, 8 - idx))
                if score >= 58 {
                    if score > (localScored[id] ?? -1) { localScored[id] = score }
                    if score > localBestScore {
                        localBestScore = score
                        localBest = (id, cTitle, cArtist, cAlbum, sf.country, cMs > 0 ? cMs / 1000.0 : song.duration)
                    }
                }
            }
            return SearchOutcome(scoredIds: localScored, bestScore: localBestScore, bestMatch: localBest)
        }

        func mergeOutcome(_ out: SearchOutcome) {
            for (k, v) in out.scoredIds {
                if v > (scoredIds[k] ?? -1) { scoredIds[k] = v }
            }
            if out.bestScore > bestScore, let bm = out.bestMatch {
                bestScore = out.bestScore
                bestMatch = bm
            }
        }

        // 并发查前 2 个主力区服（典型为 us+cn 或首选区+cn），将 iTunes 归一化耗时压半
        let primaryBatch = Array(storefronts.prefix(2))
        await withTaskGroup(of: SearchOutcome.self) { group in
            for sf in primaryBatch {
                group.addTask {
                    await searchOneStorefront(sf: sf, searchTitle: title, searchArtist: artist)
                }
            }
            for await out in group {
                mergeOutcome(out)
            }
        }
        if bestScore < 82 && storefronts.count > 2 && !Task.isCancelled {
            let extra = await searchOneStorefront(sf: storefronts[2], searchTitle: title, searchArtist: artist)
            mergeOutcome(extra)
        }

        var locTitle: String?
        var locArtist: String?
        var locAlbum: String?

        // 中英混排兜底（例如 "瞬 | Zheng Runze" -> 先查艺人中文名再查 CN 曲库）
        if scoredIds.isEmpty && !artist.isEmpty && !NativeLyricsMatcher.containsCjk(artist) && !Task.isCancelled {
            if let cnArtist = await resolveChineseArtistName(artist: artist), !cnArtist.isEmpty {
                let cnOut = await searchOneStorefront(sf: ("cn", "zh_cn"), searchTitle: NativeLyricsCrypto.toSimplifiedChinese(title), searchArtist: cnArtist)
                mergeOutcome(cnOut)
                if let bm = bestMatch {
                    locTitle = NativeLyricsCrypto.toSimplifiedChinese(bm.title)
                    locArtist = NativeLyricsCrypto.toSimplifiedChinese(bm.artist)
                    locAlbum = NativeLyricsCrypto.toSimplifiedChinese(bm.album)
                } else {
                    locTitle = NativeLyricsCrypto.toSimplifiedChinese(title)
                    locArtist = cnArtist
                    locAlbum = NativeLyricsCrypto.toSimplifiedChinese(album)
                }
            }
        }

        let orderedIds = scoredIds.sorted { $0.value > $1.value }.map(\.key)

        // 跨区 CN/HK Track-ID 汉化（美区英文歌名 -> 国区官方简体歌名）
        let needsCnLookup = !orderedIds.isEmpty && locTitle == nil && (
            bestMatch == nil || bestMatch?.sf != "cn"
            || !NativeLyricsMatcher.containsCjk(bestMatch?.title ?? "")
            || (!artist.isEmpty && !NativeLyricsMatcher.containsCjk(bestMatch?.artist ?? ""))
        )
        if needsCnLookup && !Task.isCancelled {
            if let cn = await localizeTrackIdsToChinese(
                orderedIds: orderedIds,
                expectedVersions: inputVersions,
                expectedDurationMs: expectedMs
            ) {
                locTitle = cn.title
                locArtist = cn.artist
                locAlbum = cn.album
            }
        }

        guard bestMatch != nil || !orderedIds.isEmpty || locTitle != nil else { return nil }
        let identity = ItunesIdentity(
            appleMusicIds: orderedIds,
            title: bestMatch?.title,
            artist: bestMatch?.artist,
            album: bestMatch?.album,
            storefront: bestMatch?.sf,
            duration: bestMatch?.duration ?? song.duration,
            localizedTitle: locTitle,
            localizedArtist: locArtist,
            localizedAlbum: locAlbum
        )
        if itunesCache.count >= 200 { itunesCache.removeAll() }
        itunesCache[cacheKey] = identity
        return identity
    }

    private func resolveChineseArtistName(artist: String) async -> String? {
        guard let url = buildURL("https://itunes.apple.com/search", query: [
            ("term", artist), ("media", "music"), ("entity", "musicArtist"),
            ("limit", "5"), ("country", "us"), ("lang", "en_us"),
        ]),
        let root = try? await requestJSONObject(url: url, timeout: 2.8) as? [String: Any],
        let results = root["results"] as? [[String: Any]] else { return nil }

        let wanted = NativeLyricsMatcher.normalize(artist)
        let ids: [String] = results.compactMap { item in
            guard let aid = item["artistId"], let name = item["artistName"] as? String else { return nil }
            let norm = NativeLyricsMatcher.normalize(name)
            if norm == wanted || NativeLyricsMatcher.artistsCompatible(wantedArtist: wanted, foundArtist: norm, rawWanted: artist, rawFound: name) {
                return "\(aid)"
            }
            return nil
        }.prefix(3).map { $0 }
        guard !ids.isEmpty else { return nil }

        for (country, lang) in [("cn", "zh_cn"), ("hk", "zh_cn")] {
            if Task.isCancelled { break }
            guard let lu = buildURL("https://itunes.apple.com/lookup", query: [
                ("id", ids.joined(separator: ",")), ("country", country), ("lang", lang),
            ]),
            let luRoot = try? await requestJSONObject(url: lu, timeout: 2.8) as? [String: Any],
            let items = luRoot["results"] as? [[String: Any]] else { continue }
            if let name = items.compactMap({ $0["artistName"] as? String }).first(where: { NativeLyricsMatcher.containsCjk($0) }) {
                return NativeLyricsCrypto.toSimplifiedChinese(name)
            }
        }
        return nil
    }

    private func lookupItunesRegionForLocalization(
        ids: [String],
        country: String,
        lang: String,
        expectedVersions: Set<String>,
        expectedDurationMs: Double
    ) async -> (title: String, artist: String, album: String)? {
        guard !Task.isCancelled,
              let url = buildURL("https://itunes.apple.com/lookup", query: [
                  ("id", ids.joined(separator: ",")), ("country", country), ("lang", lang),
              ]),
              let root = try? await requestJSONObject(url: url, timeout: 2.4) as? [String: Any],
              let results = root["results"] as? [[String: Any]] else { return nil }

        let songs = results.filter { ($0["kind"] as? String) == "song" && $0["trackId"] != nil }
        guard !songs.isEmpty else { return nil }

        var byId: [String: [String: Any]] = [:]
        for s in songs {
            if let tid = s["trackId"] { byId["\(tid)"] = s }
        }
        var picked: [String: Any]?
        for id in ids {
            guard let cand = byId[id] else { continue }
            let cMs = (cand["trackTimeMillis"] as? Double) ?? Double(cand["trackTimeMillis"] as? Int ?? 0)
            if expectedDurationMs > 10000 && cMs > 10000 && abs(expectedDurationMs - cMs) > 12000 { continue }
            let cName = (cand["trackName"] as? String) ?? ""
            if !expectedVersions.isEmpty && NativeLyricsMatcher.versionTags(cName) != expectedVersions { continue }
            picked = cand
            break
        }
        let chosen = picked ?? songs[0]
        let lt = NativeLyricsCrypto.toSimplifiedChinese((chosen["trackName"] as? String) ?? "")
        let la = NativeLyricsCrypto.toSimplifiedChinese((chosen["artistName"] as? String) ?? "")
        let lAlb = NativeLyricsCrypto.toSimplifiedChinese((chosen["collectionName"] as? String) ?? "")
        if NativeLyricsMatcher.containsCjk(lt) || NativeLyricsMatcher.containsCjk(la) {
            return (lt, la, lAlb)
        }
        return nil
    }

    private func localizeTrackIdsToChinese(
        orderedIds: [String],
        expectedVersions: Set<String>,
        expectedDurationMs: Double
    ) async -> (title: String, artist: String, album: String)? {
        let ids = Array(orderedIds.prefix(6))
        guard !ids.isEmpty else { return nil }

        async let cnRes = lookupItunesRegionForLocalization(
            ids: ids, country: "cn", lang: "zh_cn",
            expectedVersions: expectedVersions, expectedDurationMs: expectedDurationMs
        )
        async let hkRes = lookupItunesRegionForLocalization(
            ids: ids, country: "hk", lang: "zh_cn",
            expectedVersions: expectedVersions, expectedDurationMs: expectedDurationMs
        )
        let (cn, hk) = await (cnRes, hkRes)
        return cn ?? hk
    }

    // MARK: - Sources 1-3: Curated TTML Tier (LunaBeat / Zennmn am-lyrics / AMLL DB)

    private func rebuildLunaBeatLookupMaps(_ songs: [LunaBeatSong]) {
        var byId: [String: LunaBeatSong] = [:]
        var byTitle: [String: [Int]] = [:]
        byId.reserveCapacity(songs.count)
        byTitle.reserveCapacity(songs.count)
        for (idx, s) in songs.enumerated() {
            if let ids = s.sourceIds?.appleMusicId {
                for aid in ids where !aid.isEmpty {
                    byId[aid] = s
                }
            }
            let rawT = s.title ?? ""
            if !rawT.isEmpty {
                let normT = NativeLyricsMatcher.normalize(rawT)
                if !normT.isEmpty {
                    byTitle[normT, default: []].append(idx)
                }
                let coreT = NativeLyricsMatcher.normalize(NativeLyricsMatcher.coreTitle(rawT))
                if !coreT.isEmpty && coreT != normT {
                    byTitle[coreT, default: []].append(idx)
                }
            }
        }
        lunaBeatByAppleId = byId
        lunaBeatByNormTitle = byTitle
    }

    private func ensureLunaBeatIndex() async -> [LunaBeatSong] {
        if let cached = lunaBeatSongs, !cached.isEmpty { return cached }
        if let task = lunaBeatLoadingTask { return await task.value }

        let manifestURL = URL(string: "\(Self.lunaBeatBase)api/v1/manifest.json")
        let skipNetwork = manifestURL.map { isHostCoolingDown($0) } ?? false

        let task = Task<[LunaBeatSong], Never> { [cacheDir, session] in
            let fileURL = cacheDir.appendingPathComponent("lunabeat-songs.json")
            if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
               let mtime = attrs[.modificationDate] as? Date,
               Date().timeIntervalSince(mtime) < Self.indexTTLSek,
               let data = try? Data(contentsOf: fileURL), data.count > 10_000,
               let decoded = try? JSONDecoder().decode(LunaBeatIndexFile.self, from: data),
               let songs = decoded.songs, !songs.isEmpty {
                return songs
            }
            if skipNetwork {
                if let data = try? Data(contentsOf: fileURL),
                   let decoded = try? JSONDecoder().decode(LunaBeatIndexFile.self, from: data) {
                    return decoded.songs ?? []
                }
                return []
            }
            guard let manifestURL else { return [] }
            var req = URLRequest(url: manifestURL, timeoutInterval: 4.0)
            req.setValue("GlowMusic/2.6", forHTTPHeaderField: "User-Agent")
            guard let (mData, mResp) = try? await session.data(for: req),
                  (mResp as? HTTPURLResponse)?.statusCode == 200,
                  let manifest = try? JSONDecoder().decode(LunaBeatManifest.self, from: mData),
                  let idxPath = manifest.index,
                  let baseV1 = URL(string: "\(Self.lunaBeatBase)api/v1/"),
                  let songsURL = URL(string: idxPath, relativeTo: baseV1) else {
                if let data = try? Data(contentsOf: fileURL),
                   let decoded = try? JSONDecoder().decode(LunaBeatIndexFile.self, from: data) {
                    return decoded.songs ?? []
                }
                return []
            }
            var sReq = URLRequest(url: songsURL, timeoutInterval: 7.0)
            sReq.setValue("GlowMusic/2.6", forHTTPHeaderField: "User-Agent")
            if let (sData, sResp) = try? await session.data(for: sReq),
               (sResp as? HTTPURLResponse)?.statusCode == 200,
               let decoded = try? JSONDecoder().decode(LunaBeatIndexFile.self, from: sData),
               let songs = decoded.songs, !songs.isEmpty {
                try? sData.write(to: fileURL, options: .atomic)
                return songs
            }
            return []
        }
        lunaBeatLoadingTask = task
        let songs = await task.value
        lunaBeatLoadingTask = nil
        if !songs.isEmpty {
            lunaBeatSongs = songs
            rebuildLunaBeatLookupMaps(songs)
        } else if let url = manifestURL, !skipNetwork {
            failedHostUntil[url.host?.lowercased() ?? ""] = Date().addingTimeInterval(180)
        }
        return songs
    }

    private func fetchFromLunaBeat(
        query: LyricSongQuery,
        appleIds: [String],
        altQueries: [LyricSongQuery],
        pref: LyricSourcePref
    ) async -> AutoLyricsResponse? {
        let songs = await ensureLunaBeatIndex()
        guard !songs.isEmpty, !Task.isCancelled else { return nil }

        // O(1) Apple Music ID 哈希直查
        var matched: LunaBeatSong?
        for aid in appleIds {
            if let hit = lunaBeatByAppleId[aid] {
                matched = hit
                break
            }
        }
        // O(1) 标准化歌名桶直查（仅对同名候选打分，耗时 <0.1ms，避免每次切歌线性扫描数千条）
        if matched == nil {
            let variants = [query] + altQueries
            var candidateIdx = Set<Int>()
            for q in variants {
                let n1 = NativeLyricsMatcher.normalize(q.title)
                if let bucket = lunaBeatByNormTitle[n1] { candidateIdx.formUnion(bucket) }
                let n2 = NativeLyricsMatcher.normalize(NativeLyricsMatcher.coreTitle(q.title))
                if !n2.isEmpty && n2 != n1, let bucket = lunaBeatByNormTitle[n2] {
                    candidateIdx.formUnion(bucket)
                }
            }
            var bestScore: Double = 0
            for idx in candidateIdx {
                let song = songs[idx]
                var albums: [String] = []
                if let a = song.album, !a.isEmpty { albums.append(a) }
                if let arr = song.albums { albums.append(contentsOf: arr.filter { !$0.isEmpty }) }
                for q in variants {
                    let s = NativeLyricsMatcher.scoreCatalogEntry(
                        query: q,
                        entryTitle: song.title ?? "",
                        entryArtists: song.artists ?? [],
                        entryAlbums: albums
                    )
                    if s > bestScore && s >= 92 {
                        bestScore = s
                        matched = song
                    }
                }
            }
        }

        guard let hit = matched, let relPath = hit.path, !relPath.isEmpty,
              let base = URL(string: Self.lunaBeatBase),
              let url = URL(string: relPath, relativeTo: base) else { return nil }
        let ttml = await fetchTextWithMirrors([url.absoluteString], timeout: 3.5)
        guard Self.validateTtmlCandidate(ttml) else {
            return nil
        }
        let syl = NativeLyricsMatcher.ttmlIsSyllableSynced(ttml)
        return AutoLyricsResponse(
            found: true,
            fromCache: false,
            source: "LunaBeat TTML (直连精校逐字)",
            sourceId: "ttml",
            sourcePref: pref.rawValue,
            format: .ttml,
            syllableSynced: syl,
            translationBackfilled: false,
            instrumental: false,
            content: ttml,
            translationLrc: nil,
            matchedTitle: hit.title ?? query.title,
            matchedArtist: hit.artists?.joined(separator: " / ") ?? query.artist,
            reason: nil
        )
    }

    private func rebuildAmLyricsLookupMaps(_ entries: [AmLyricsEntry]) {
        var byId: [String: AmLyricsEntry] = [:]
        var byTitle: [String: [Int]] = [:]
        byId.reserveCapacity(entries.count)
        byTitle.reserveCapacity(entries.count)
        for (idx, e) in entries.enumerated() {
            if let aid = e.appleMusicId, !aid.isEmpty { byId[aid] = e }
            if let alts = e.alternateIds {
                for aid in alts where !aid.isEmpty { byId[aid] = e }
            }
            let rawT = e.title ?? ""
            if !rawT.isEmpty {
                let normT = NativeLyricsMatcher.normalize(rawT)
                if !normT.isEmpty {
                    byTitle[normT, default: []].append(idx)
                }
                let coreT = NativeLyricsMatcher.normalize(NativeLyricsMatcher.coreTitle(rawT))
                if !coreT.isEmpty && coreT != normT {
                    byTitle[coreT, default: []].append(idx)
                }
            }
        }
        amLyricsByAppleId = byId
        amLyricsByNormTitle = byTitle
    }

    private func ensureAmLyricsIndex() async -> [AmLyricsEntry] {
        if let cached = amLyricsEntries, !cached.isEmpty { return cached }
        if let task = amLyricsLoadingTask { return await task.value }

        let task = Task<[AmLyricsEntry], Never> { [cacheDir, session] in
            let fileURL = cacheDir.appendingPathComponent("zennmn-am-lyrics-index.json")
            if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
               let mtime = attrs[.modificationDate] as? Date,
               Date().timeIntervalSince(mtime) < Self.indexTTLSek,
               let data = try? Data(contentsOf: fileURL), data.count > 500,
               let decoded = try? JSONDecoder().decode(AmLyricsIndexFile.self, from: data),
               let entries = decoded.entries {
                return entries.filter { $0.enabled != false }
            }
            // 并发竞速拉取 3 个 CDN 镜像，首个成功即刻取消其余镜像（不再串行等 3×7s=21s）
            let downloaded: [AmLyricsEntry] = await withTaskGroup(of: [AmLyricsEntry]?.self) { group in
                for rawUrl in Self.amLyricsIndexURLs {
                    guard let url = URL(string: rawUrl) else { continue }
                    group.addTask {
                        var req = URLRequest(url: url, timeoutInterval: 4.5)
                        req.setValue("GlowMusic/2.6", forHTTPHeaderField: "User-Agent")
                        if let (data, resp) = try? await session.data(for: req),
                           (resp as? HTTPURLResponse)?.statusCode == 200,
                           let decoded = try? JSONDecoder().decode(AmLyricsIndexFile.self, from: data),
                           let entries = decoded.entries {
                            try? data.write(to: fileURL, options: .atomic)
                            return entries.filter { $0.enabled != false }
                        }
                        return nil
                    }
                }
                for await hit in group {
                    if let entries = hit, !entries.isEmpty {
                        group.cancelAll()
                        return entries
                    }
                }
                return []
            }
            if !downloaded.isEmpty { return downloaded }
            if let data = try? Data(contentsOf: fileURL),
               let decoded = try? JSONDecoder().decode(AmLyricsIndexFile.self, from: data),
               let entries = decoded.entries {
                return entries.filter { $0.enabled != false }
            }
            return []
        }
        amLyricsLoadingTask = task
        let entries = await task.value
        amLyricsLoadingTask = nil
        if !entries.isEmpty {
            amLyricsEntries = entries
            rebuildAmLyricsLookupMaps(entries)
        }
        return entries
    }

    private func fetchFromAmLyrics(
        query: LyricSongQuery,
        appleIds: [String],
        altQueries: [LyricSongQuery],
        pref: LyricSourcePref
    ) async -> AutoLyricsResponse? {
        let entries = await ensureAmLyricsIndex()
        guard !entries.isEmpty, !Task.isCancelled else { return nil }

        // O(1) Apple Music ID 哈希直查
        var matched: AmLyricsEntry?
        for aid in appleIds {
            if let hit = amLyricsByAppleId[aid] {
                matched = hit
                break
            }
        }
        // O(1) 标准化歌名桶直查
        if matched == nil {
            let variants = [query] + altQueries
            var candidateIdx = Set<Int>()
            for q in variants {
                let n1 = NativeLyricsMatcher.normalize(q.title)
                if let bucket = amLyricsByNormTitle[n1] { candidateIdx.formUnion(bucket) }
                let n2 = NativeLyricsMatcher.normalize(NativeLyricsMatcher.coreTitle(q.title))
                if !n2.isEmpty && n2 != n1, let bucket = amLyricsByNormTitle[n2] {
                    candidateIdx.formUnion(bucket)
                }
            }
            var bestScore: Double = 0
            for idx in candidateIdx {
                let e = entries[idx]
                let artists = (e.artist?.isEmpty == false) ? [e.artist!] : []
                let albums = (e.album?.isEmpty == false) ? [e.album!] : []
                for q in variants {
                    let s = NativeLyricsMatcher.scoreCatalogEntry(
                        query: q,
                        entryTitle: e.title ?? "",
                        entryArtists: artists,
                        entryAlbums: albums
                    )
                    if s > bestScore && s >= 92 {
                        bestScore = s
                        matched = e
                    }
                }
            }
        }

        guard let hit = matched, let relPath = hit.path, !relPath.isEmpty else { return nil }
        let encodedPath = relPath.split(separator: "/").map { seg in
            String(seg).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(seg)
        }.joined(separator: "/")
        let urls = Self.amLyricsRawBases.map { "\($0)\(encodedPath)" }
        let ttml = await fetchTextWithMirrors(urls, timeout: 3.5)
        guard Self.validateTtmlCandidate(ttml) else {
            return nil
        }
        let syl = NativeLyricsMatcher.ttmlIsSyllableSynced(ttml)
        return AutoLyricsResponse(
            found: true,
            fromCache: false,
            source: "am-lyrics TTML (直连精校逐字)",
            sourceId: "ttml",
            sourcePref: pref.rawValue,
            format: .ttml,
            syllableSynced: syl,
            translationBackfilled: false,
            instrumental: false,
            content: ttml,
            translationLrc: nil,
            matchedTitle: hit.title ?? query.title,
            matchedArtist: hit.artist ?? query.artist,
            reason: nil
        )
    }

    private func fetchFromAmllDb(query: LyricSongQuery, appleIds: [String], pref: LyricSourcePref) async -> AutoLyricsResponse? {
        let validIds = appleIds.prefix(2).filter { $0.allSatisfy(\.isNumber) && !$0.isEmpty }
        guard !validIds.isEmpty, !Task.isCancelled else { return nil }
        var urls: [String] = []
        for aid in validIds {
            for base in Self.amllDbBases {
                urls.append("\(base)\(aid).ttml")
            }
        }
        let ttml = await fetchTextWithMirrors(urls, timeout: 2.0)
        if Self.validateTtmlCandidate(ttml) {
            let syl = NativeLyricsMatcher.ttmlIsSyllableSynced(ttml)
            return AutoLyricsResponse(
                found: true,
                fromCache: false,
                source: syl ? "AMLL TTML (直连精校逐字)" : "AMLL 同步歌词 (直连)",
                sourceId: "ttml",
                sourcePref: pref.rawValue,
                format: .ttml,
                syllableSynced: syl,
                translationBackfilled: false,
                instrumental: false,
                content: ttml,
                translationLrc: nil,
                matchedTitle: query.title,
                matchedArtist: query.artist,
                reason: nil
            )
        }
        return nil
    }

    // MARK: - Sources 4-7: Platform Orchestrator

    private func fetchFromPlatform(provider: String, song: LyricSongQuery) async -> PlatformFetchOutcome {
        var attempted = Set<String>()
        var best: PlatformHit?
        var sawInstrumental = false
        var bestRawTranslation = ""

        let plans: [LyricSearchPlan]
        if ["qq", "kugou", "netease"].contains(provider) {
            plans = NativeLyricsMatcher.tcrrrySearchPlans(song: song)
        } else {
            let fullQ = "\(song.artist) \(song.title)".trimmingCharacters(in: .whitespacesAndNewlines)
            var list: [LyricSearchPlan] = []
            if !fullQ.isEmpty { list.append(LyricSearchPlan(query: fullQ, title: song.title, includesArtist: !song.artist.isEmpty)) }
            if song.title != fullQ && !song.title.isEmpty {
                list.append(LyricSearchPlan(query: song.title, title: song.title, includesArtist: false))
            }
            plans = list
        }

        func evaluateCandidate(_ cand: LyricSearchCandidate, payload: RawLyricPayload?) {
            guard let payload else { return }
            if bestRawTranslation.isEmpty && !payload.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                bestRawTranslation = payload.translation
            }
            guard let parsed = NativeLyricsMatcher.parseFallbackLyrics(
                payload: payload,
                songDurationSec: song.duration > 0 ? song.duration : cand.duration
            ) else { return }
            let prec = NativeLyricsMatcher.lyricsPrecision(parsed)
            if prec < 2 { return }
            if NativeLyricsMatcher.tcrrryLyricBody(parsed.data.map(\.text)).isEmpty
                || NativeLyricsMatcher.isEffectivelyInstrumentalOrEmpty(parsedLines: parsed.data) {
                sawInstrumental = true
                return
            }
            let q = NativeLyricsMatcher.candidateQuality(parsed, matchScore: cand.matchScore)
            if best == nil || q > best!.quality {
                best = PlatformHit(provider: provider, candidate: cand, parsed: parsed, precision: prec, quality: q)
            }
        }

        for plan in plans {
            if Task.isCancelled { break }
            let rawResults = await searchPlatform(provider: provider, keyword: plan.query)
            if rawResults.isEmpty { continue }

            let candidates = Array(
                NativeLyricsMatcher.rankTcrrryCandidates(
                    song: song,
                    candidates: rawResults,
                    searchTitle: plan.title,
                    allowRankFallback: plan.includesArtist
                )
                .filter { !attempted.contains($0.id) }
                .prefix(provider == "soda" ? 2 : 3)
            )
            guard !candidates.isEmpty else { continue }

            // 先单发命中率最高的第 1 候选（约 85% 曲目单次 RTT 直接拿到完整逐字词）
            let first = candidates[0]
            attempted.insert(first.id)
            let firstPayload = await fetchPlatformLyrics(provider: provider, candidate: first, songDuration: song.duration)
            evaluateCandidate(first, payload: firstPayload)

            let firstDone = best.map {
                NativeLyricsMatcher.isRichWordHit($0.parsed)
                    && $0.parsed.data.contains(where: { $0.translationText?.isEmpty == false })
            } ?? false

            // 仅当第 1 候选未达标时，并发拉取剩余候选 #2~#3（不再串行累加延迟）
            if !firstDone && candidates.count > 1 && !Task.isCancelled {
                let remaining = candidates.dropFirst().filter { cand in
                    if let b = best, b.precision == 3 && !NativeLyricsMatcher.sameTcrrryRecording(b.candidate, cand) {
                        return false
                    }
                    return true
                }
                if !remaining.isEmpty {
                    for c in remaining { attempted.insert(c.id) }
                    let results: [(LyricSearchCandidate, RawLyricPayload?)] = await withTaskGroup(of: (LyricSearchCandidate, RawLyricPayload?).self) { group in
                        for cand in remaining {
                            group.addTask {
                                let p = await self.fetchPlatformLyrics(provider: provider, candidate: cand, songDuration: song.duration)
                                return (cand, p)
                            }
                        }
                        var collected: [(LyricSearchCandidate, RawLyricPayload?)] = []
                        for await pair in group {
                            collected.append(pair)
                        }
                        return collected
                    }
                    for (cand, payload) in results {
                        evaluateCandidate(cand, payload: payload)
                    }
                }
            }

            if let b = best, NativeLyricsMatcher.isRichWordHit(b.parsed) { break }
        }

        return PlatformFetchOutcome(hit: best, sawInstrumental: sawInstrumental, rawTranslationLrc: bestRawTranslation)
    }

    private func searchPlatform(provider: String, keyword: String) async -> [LyricSearchCandidate] {
        switch provider {
        case "qq": return await searchQqSongs(keyword: keyword)
        case "kugou": return await searchKugouSongs(keyword: keyword)
        case "netease": return await searchNeteaseSongs(keyword: keyword)
        case "soda": return await searchSodaSongs(keyword: keyword)
        default: return []
        }
    }

    private func fetchPlatformLyrics(provider: String, candidate: LyricSearchCandidate, songDuration: Double) async -> RawLyricPayload? {
        switch provider {
        case "qq": return await fetchQqLyrics(candidate: candidate)
        case "kugou": return await fetchKugouLyrics(candidate: candidate, songDuration: songDuration)
        case "netease": return await fetchNeteaseLyrics(id: candidate.id, songDuration: songDuration)
        case "soda": return await fetchSodaLyrics(id: candidate.id)
        default: return nil
        }
    }

    // MARK: - Provider: QQ Music (QRC + LRC)

    private static let qqSearchEndpoints: [(base: String, newJson: Bool)] = [
        ("https://shc6.y.qq.com/soso/fcgi-bin/client_search_cp", true),
        ("https://shc.y.qq.com/soso/fcgi-bin/client_search_cp", true),
        ("https://shc6.y.qq.com/soso/fcgi-bin/search_for_qq_cp", false),
    ]

    private func searchQqSongs(keyword: String) async -> [LyricSearchCandidate] {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        for endpoint in Self.qqSearchEndpoints {
            if Task.isCancelled { return [] }
            var query: [(String, String)] = [
                ("format", "json"),
                ("inCharset", "utf8"),
                ("outCharset", "utf-8"),
                ("p", "1"),
                ("n", "\(Self.searchLimit)"),
                ("w", trimmed),
            ]
            if endpoint.newJson {
                query.insert(("new_json", "1"), at: 0)
            }
            guard let url = buildURL(endpoint.base, query: query),
                  let root = try? await requestJSONObject(url: url, timeout: 4.0) as? [String: Any] else {
                continue
            }
            let candidates = Self.parseQqSearchCandidates(from: root)
            if !candidates.isEmpty {
                return candidates
            }
        }
        return []
    }

    static func parseQqSearchCandidates(from root: [String: Any]) -> [LyricSearchCandidate] {
        guard let data = root["data"] as? [String: Any],
              let songObj = data["song"] as? [String: Any],
              let list = songObj["list"] as? [[String: Any]] else { return [] }

        var seen = Set<String>()
        var out: [LyricSearchCandidate] = []
        for (idx, item) in list.enumerated() {
            let mid = ((item["mid"] as? String) ?? (item["songmid"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !mid.isEmpty, mid != "0", seen.insert(mid).inserted else { continue }
            let rawTitle = (item["name"] as? String)
                ?? (item["title"] as? String)
                ?? (item["songname"] as? String)
                ?? (item["songorig"] as? String)
                ?? ""
            let title = NativeLyricsCrypto.cleanSongText(rawTitle)
            var artist = ""
            if let singers = item["singer"] as? [[String: Any]] {
                artist = singers.compactMap {
                    NativeLyricsCrypto.cleanSongText(($0["name"] as? String) ?? ($0["title"] as? String) ?? "")
                }
                .filter { !$0.isEmpty }
                .joined(separator: ", ")
            }
            if artist.isEmpty {
                artist = NativeLyricsCrypto.cleanSongText((item["singername"] as? String) ?? "")
            }
            guard !title.isEmpty, !artist.isEmpty else { continue }
            let albumObj = item["album"] as? [String: Any]
            let album = NativeLyricsCrypto.cleanSongText(
                (albumObj?["name"] as? String)
                    ?? (albumObj?["title"] as? String)
                    ?? (item["albumname"] as? String)
                    ?? ""
            )
            let dur = (item["interval"] as? Double) ?? Double(item["interval"] as? Int ?? 0)
            let songId = Self.extractPositiveQqNumericId(item["id"] ?? item["songid"])

            out.append(LyricSearchCandidate(
                id: mid, title: title, artist: artist, album: album,
                duration: max(0, dur), searchIndex: idx, qqSongId: songId
            ))
        }
        return out
    }

    private static func extractPositiveQqNumericId(_ raw: Any?) -> String? {
        if let num = raw as? Int64, num > 0 { return String(num) }
        if let num = raw as? Int, num > 0 { return String(num) }
        if let num = raw as? NSNumber, num.int64Value > 0 { return String(num.int64Value) }
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed.allSatisfy(\.isNumber), trimmed != "0" {
                return trimmed
            }
        }
        return nil
    }

    private func fetchQqLyrics(candidate: LyricSearchCandidate) async -> RawLyricPayload? {
        if let richId = candidate.qqSongId, !richId.isEmpty,
           let url = URL(string: "https://c.y.qq.com/qqmusic/fcgi-bin/lyric_download.fcg") {
            let body = formEncode([
                ("version", "15"), ("miniversion", "82"), ("lrctype", "4"),
                ("roma", "1"), ("musicid", richId),
            ])
            if let data = try? await requestData(
                url: url,
                method: "POST",
                headers: [
                    "Accept": "text/plain, application/xml;q=0.9, */*;q=0.1",
                    "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8",
                ],
                body: body,
                timeout: 4.0
            ),
            let xml = NativeLyricsCrypto.decodeTextUTF8OrGBK(data),
            xml.range(of: #"<result>\s*0\s*</result>"#, options: .regularExpression) != nil,
            let encMain = extractQqCdata(xml, tag: "content"), !encMain.isEmpty {
                let decodedMain = decodeQqTrack(encMain)
                let original = extractQqLyricContent(decodedMain)
                let lineLrc = qrcToLineLrc(original)
                if isUsableQqLyrics(lineLrc, title: candidate.title) {
                    var trans = ""
                    if let encTs = extractQqCdata(xml, tag: "contentts"), !encTs.isEmpty {
                        let decodedTs = decodeQqTrack(encTs)
                        trans = qrcToLineLrc(extractQqLyricContent(decodedTs))
                    }
                    let wordYrc = hasQrcWordTiming(original) ? qrcToWordYrc(original) : ""
                    let hasWords = !wordYrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    return RawLyricPayload(
                        format: hasWords ? "yrc" : "lrc",
                        content: hasWords ? wordYrc : lineLrc,
                        translation: cleanQqTranslation(trans),
                        translationFormat: "lrc",
                        lineContent: hasWords ? lineLrc : "",
                        language: "zh"
                    )
                }
            }
        }

        // 兜底：明文 LRC + 翻译接口
        guard !candidate.id.isEmpty,
              let url = buildURL("https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg", query: [
                  ("songmid", candidate.id), ("format", "json"), ("nobase64", "1"), ("trans", "1"),
              ]),
              let root = try? await requestJSONObject(url: url, timeout: 4.0) as? [String: Any] else {
            return nil
        }
        let lineContent = NativeLyricsCrypto.decodeEntities((root["lyric"] as? String) ?? "")
        guard isUsableQqLyrics(lineContent, title: candidate.title) else { return nil }
        let trans = cleanQqTranslation(NativeLyricsCrypto.decodeEntities((root["trans"] as? String) ?? ""))
        return RawLyricPayload(format: "lrc", content: lineContent, translation: trans, language: "zh")
    }

    private func extractQqCdata(_ xml: String, tag: String) -> String? {
        let pattern = "<\(tag)(?:\\s[^>]*)?><!\\[CDATA\\[([\\s\\S]*?)\\]\\]></\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = xml as NSString
        guard let m = regex.firstMatch(in: xml, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func decodeQqTrack(_ payload: String) -> String {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 16, trimmed.count % 2 == 0,
           trimmed.range(of: #"^[0-9a-fA-F]+$"#, options: .regularExpression) != nil,
           let dec = NativeLyricsCrypto.decodeQqQrc(hex: trimmed) {
            return dec
        }
        return trimmed
    }

    private func extractQqLyricContent(_ payload: String) -> String {
        if let regex = try? NSRegularExpression(pattern: #"LyricContent="([\s\S]*?)""#, options: [.caseInsensitive]) {
            let ns = payload as NSString
            if let m = regex.firstMatch(in: payload, range: NSRange(location: 0, length: ns.length)) {
                return NativeLyricsCrypto.decodeEntities(ns.substring(with: m.range(at: 1)))
                    .replacingOccurrences(of: "&#10;", with: "\n")
                    .replacingOccurrences(of: "&#13;", with: "")
            }
        }
        return NativeLyricsCrypto.decodeEntities(payload)
            .replacingOccurrences(of: "&#10;", with: "\n")
            .replacingOccurrences(of: "&#13;", with: "")
    }

    private func hasQrcWordTiming(_ payload: String) -> Bool {
        payload.range(of: #"(?m)^\[\d+,\d+\]"#, options: .regularExpression) != nil
            && payload.range(of: #"\(\d+,\d+(?:,\d+)?\)"#, options: .regularExpression) != nil
    }

    private func formatLrcTime(_ ms: Double) -> String {
        let safe = max(0, Int(ms))
        let m = safe / 60000
        let s = (safe / 1000) % 60
        let r = safe % 1000
        return String(format: "[%02d:%02d.%03d]", m, s, r)
    }

    private func qrcToLineLrc(_ payload: String) -> String {
        guard !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        let lineRegex = try? NSRegularExpression(pattern: #"^\[(\d+),(\d+)\](.*)$"#)
        var out: [String] = []
        for raw in payload.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let ns = line as NSString
            if let m = lineRegex?.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
               let start = Double(ns.substring(with: m.range(at: 1))) {
                let body = ns.substring(with: m.range(at: 3))
                    .replacingOccurrences(of: #"\(\d+,\d+(?:,\d+)?\)"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !body.isEmpty { out.append("\(formatLrcTime(start))\(body)") }
            } else if line.range(of: #"^\[\d{1,3}:\d{2}(?:[.:]\d+)?\]"#, options: .regularExpression) != nil {
                out.append(line)
            }
        }
        return out.joined(separator: "\n")
    }

    private func qrcToWordYrc(_ payload: String) -> String {
        guard !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        let lineRegex = try? NSRegularExpression(pattern: #"^\[(\d+),(\d+)\](.*)$"#)
        let markerRegex = try? NSRegularExpression(pattern: #"\((\d+),(\d+)(?:,\d+)?\)"#)
        var out: [String] = []
        for raw in payload.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let ns = line as NSString
            guard let lm = lineRegex?.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { continue }
            let st = ns.substring(with: lm.range(at: 1))
            let dur = ns.substring(with: lm.range(at: 2))
            let body = ns.substring(with: lm.range(at: 3))
            let bodyNS = body as NSString
            let markers = markerRegex?.matches(in: body, range: NSRange(location: 0, length: bodyNS.length)) ?? []
            guard !markers.isEmpty else { continue }
            var cursor = 0
            var words = ""
            for m in markers {
                let wStart = bodyNS.substring(with: m.range(at: 1))
                let wDur = bodyNS.substring(with: m.range(at: 2))
                let chunk = bodyNS.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
                words += "(\(wStart),\(wDur))\(chunk)"
                cursor = m.range.location + m.range.length
            }
            if cursor < bodyNS.length {
                words += bodyNS.substring(from: cursor)
            }
            out.append("[\(st),\(dur)]\(words)")
        }
        return out.joined(separator: "\n")
    }

    private func cleanQqTranslation(_ lyrics: String) -> String {
        lyrics.components(separatedBy: "\n").filter { line in
            let body = line.replacingOccurrences(of: #"^(\[[^\]]+\])+"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return body != "//"
                && !body.contains("QQ音乐享有本翻译作品的著作权")
                && !body.contains("TME享有本翻译作品的著作权")
        }.joined(separator: "\n")
    }

    private func isUsableQqLyrics(_ lyrics: String, title: String) -> Bool {
        let lines = NativeLyricsMatcher.tcrrryLyricBody(
            lyrics.replacingOccurrences(of: "\r", with: "").components(separatedBy: "\n")
        )
        if lines.isEmpty { return false }
        if lines.count != 1 { return true }
        let firstPart = lines[0].components(separatedBy: " - ").first ?? lines[0]
        return NativeLyricsMatcher.normalize(firstPart) != NativeLyricsMatcher.normalize(title)
    }

    // MARK: - Provider: Kugou Music (KRC)

    private func searchKugouSongs(keyword: String) async -> [LyricSearchCandidate] {
        guard let url = buildURL("https://songsearch.kugou.com/song_search_v2", query: [
            ("keyword", keyword), ("platform", "WebFilter"), ("format", "json"),
            ("page", "1"), ("pagesize", "\(Self.searchLimit)"), ("userid", "-1"),
            ("clientver", ""), ("tag", "em"), ("filter", "2"),
            ("iscorrection", "1"), ("privilege_filter", "0"),
        ]),
        let root = try? await requestJSONObject(url: url, timeout: 4.0) as? [String: Any],
        let data = root["data"] as? [String: Any],
        let lists = data["lists"] as? [[String: Any]] else { return [] }

        var seen = Set<String>()
        var out: [LyricSearchCandidate] = []
        for (idx, song) in lists.enumerated() {
            let hashCandidates = [song["FileHash"], song["SQFileHash"], song["HQFileHash"]]
                .compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            guard let hash = hashCandidates.first(where: { $0.count == 32 && $0.range(of: #"^[a-f0-9]{32}$"#, options: .regularExpression) != nil }),
                  seen.insert(hash).inserted else { continue }
            let title = NativeLyricsCrypto.cleanSongText((song["SongName"] as? String) ?? "")
            var artist = NativeLyricsCrypto.cleanSongText((song["SingerName"] as? String) ?? "")
            if artist.isEmpty, let singers = song["Singers"] as? [[String: Any]] {
                artist = singers.compactMap { ($0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: ", ")
            }
            guard !title.isEmpty, !artist.isEmpty else { continue }
            let album = NativeLyricsCrypto.cleanSongText((song["AlbumName"] as? String) ?? "")
            let dur = (song["Duration"] as? Double) ?? Double(song["Duration"] as? Int ?? 0)
            let aaid = (song["AlbumAudioId"] ?? song["album_audio_id"]).map { "\($0)" }
            out.append(LyricSearchCandidate(
                id: hash, title: title, artist: artist, album: album,
                duration: max(0, dur), searchIndex: idx, albumAudioId: aaid
            ))
        }
        return out
    }

    private func fetchKugouLyrics(candidate: LyricSearchCandidate, songDuration: Double) async -> RawLyricPayload? {
        guard candidate.id.count == 32 else { return nil }
        let durMs = Int(round(max(candidate.duration, songDuration) * 1000))
        guard let url = buildURL("https://krcs.kugou.com/search", query: [
            ("ver", "1"), ("client", "mobi"), ("hash", candidate.id),
            ("duration", "\(durMs)"), ("album_audio_id", candidate.albumAudioId ?? ""),
        ]),
        let root = try? await requestJSONObject(url: url, timeout: 4.0) as? [String: Any],
        let candidates = root["candidates"] as? [[String: Any]] else { return nil }

        let targetSong = LyricSongQuery(title: candidate.title, artist: candidate.artist, album: candidate.album, duration: candidate.duration)
        let filtered = candidates.filter { item in
            guard let idVal = item["id"], let ak = item["accesskey"] as? String, !ak.isEmpty else { return false }
            let idStr = "\(idVal)"
            guard idStr.allSatisfy(\.isNumber) else { return false }
            let s = NativeLyricsCrypto.cleanSongText((item["song"] as? String) ?? "")
            let ar = NativeLyricsCrypto.cleanSongText((item["singer"] as? String) ?? "")
            if s.isEmpty || ar.isEmpty { return true }
            let dMs = (item["duration"] as? Double) ?? Double(item["duration"] as? Int ?? 0)
            let ranked = NativeLyricsMatcher.rankTcrrryCandidates(
                song: targetSong,
                candidates: [LyricSearchCandidate(id: idStr, title: s, artist: ar, album: "", duration: dMs / 1000.0, searchIndex: 0)],
                allowRankFallback: false
            )
            return !ranked.isEmpty
        }

        var bestPayload: RawLyricPayload?
        var bestPrec = 0
        for item in filtered.prefix(3) {
            if Task.isCancelled { break }
            guard let idVal = item["id"], let ak = item["accesskey"] as? String else { continue }
            guard let dlUrl = buildURL("https://lyrics.kugou.com/download", query: [
                ("ver", "1"), ("client", "pc"), ("id", "\(idVal)"),
                ("accesskey", ak), ("fmt", "krc"), ("charset", "utf8"),
            ]),
            let dl = try? await requestJSONObject(url: dlUrl, timeout: 4.0) as? [String: Any],
            let rawContent = dl["content"] as? String, !rawContent.isEmpty else { continue }

            let fmtStr = (dl["fmt"] as? String)?.lowercased() ?? ""
            let contentType = (dl["contenttype"] as? Int) ?? Int((dl["contenttype"] as? String) ?? "") ?? 0
            let isLrc = (fmtStr == "lrc" || contentType == 2)
            let payload: RawLyricPayload
            if isLrc {
                guard let decoded = Data(base64Encoded: rawContent).flatMap({ String(data: $0, encoding: .utf8) }), !decoded.isEmpty else {
                    continue
                }
                payload = RawLyricPayload(format: detectLyricFormat(decoded), content: decoded, language: "zh")
            } else {
                payload = RawLyricPayload(format: "krc-base64", content: rawContent, language: "zh")
            }
            let prec = NativeLyricsMatcher.lyricsPrecision(
                NativeLyricsMatcher.parseFallbackLyrics(payload: payload, songDurationSec: max(candidate.duration, songDuration))
            )
            if prec > bestPrec {
                bestPrec = prec
                bestPayload = payload
            }
            if prec == 3 { break }
        }
        return bestPayload
    }

    // MARK: - Provider: NetEase Cloud Music (Direct + EAPI YRC)

    private func neteaseEapi(endpointPath: String, params: [String: Any]) async throws -> [String: Any] {
        guard let encrypted = NativeLyricsCrypto.buildEapiParams(endpointPath: endpointPath, params: params),
              let url = URL(string: "https://interface.music.163.com\(endpointPath)") else {
            throw URLError(.badURL)
        }
        let body = formEncode([("params", encrypted)])
        guard let root = try await requestJSONObject(
            url: url,
            method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: body,
            timeout: 4.0
        ) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        if let code = root["code"] as? Int, code != 200 {
            throw URLError(.badServerResponse)
        }
        return root
    }

    private func searchNeteaseSongs(keyword: String) async -> [LyricSearchCandidate] {
        var root: [String: Any]?
        if let url = URL(string: "https://music.163.com/api/cloudsearch/pc") {
            let body = formEncode([("s", keyword), ("type", "1"), ("limit", "\(Self.searchLimit)"), ("offset", "0")])
            if let r = try? await requestJSONObject(
                url: url,
                method: "POST",
                headers: ["Content-Type": "application/x-www-form-urlencoded; charset=UTF-8"],
                body: body,
                timeout: 4.0
            ) as? [String: Any], (r["code"] as? Int) == 200 {
                root = r
            }
        }
        if root == nil {
            root = try? await neteaseEapi(
                endpointPath: "/eapi/cloudsearch/pc",
                params: ["s": keyword, "type": 1, "limit": Self.searchLimit, "offset": 0]
            )
        }
        guard let result = root?["result"] as? [String: Any],
              let songs = result["songs"] as? [[String: Any]] else { return [] }

        var seen = Set<String>()
        var out: [LyricSearchCandidate] = []
        for (idx, song) in songs.enumerated() {
            guard let idVal = song["id"] else { continue }
            let id = "\(idVal)"
            guard id.allSatisfy(\.isNumber), seen.insert(id).inserted else { continue }
            let title = (song["name"] as? String) ?? ""
            let artistArr = (song["ar"] as? [[String: Any]]) ?? (song["artists"] as? [[String: Any]]) ?? []
            let artist = artistArr.compactMap { ($0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: ", ")
            guard !title.isEmpty else { continue }
            let albumObj = (song["al"] as? [String: Any]) ?? (song["album"] as? [String: Any])
            let album = (albumObj?["name"] as? String) ?? ""
            let dt = (song["dt"] as? Double) ?? Double(song["dt"] as? Int ?? 0)
            let durMs = dt > 0 ? dt : ((song["duration"] as? Double) ?? Double(song["duration"] as? Int ?? 0))
            out.append(LyricSearchCandidate(
                id: id, title: title, artist: artist, album: album,
                duration: max(0, durMs / 1000.0), searchIndex: idx
            ))
        }
        return out
    }

    private func extractNeteasePayload(_ data: [String: Any]) -> RawLyricPayload? {
        func extractText(_ key: String) -> String {
            if let str = data[key] as? String { return str }
            if let dict = data[key] as? [String: Any] {
                return (dict["lyric"] as? String) ?? (dict["content"] as? String) ?? ""
            }
            return ""
        }
        let lrc = extractText("lrc")
        let yrc = extractText("yrc")
        let klyric = extractText("klyric")
        let word = !yrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? yrc
            : (!klyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? klyric : "")
        let content = word.isEmpty ? lrc : word
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        let ytlrc = extractText("ytlrc")
        let ytlyric = extractText("ytlyric")
        let tlyric = extractText("tlyric")
        let trans = !ytlrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ytlrc
            : (!ytlyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ytlyric : tlyric)
        let transFmt = trans.range(of: #"(?m)^\s*\[\d+,\d+\]"#, options: .regularExpression) != nil
            ? "yrc" : detectLyricFormat(trans)

        return RawLyricPayload(
            format: word.isEmpty ? detectLyricFormat(lrc) : "yrc",
            content: content,
            translation: trans,
            translationFormat: transFmt,
            lineContent: word.isEmpty ? "" : lrc,
            language: "zh"
        )
    }

    private func mergeNeteasePayloads(primary: RawLyricPayload, other: RawLyricPayload?) -> RawLyricPayload {
        guard let other else { return primary }
        var out = primary
        if out.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            out.translation = other.translation
            out.translationFormat = other.translationFormat
        }
        if out.lineContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !other.lineContent.isEmpty {
                out.lineContent = other.lineContent
            } else if out.format == "yrc" && other.format != "yrc" {
                out.lineContent = other.content
            }
        }
        return out
    }

    private func fetchNeteaseDirectRoot(id: String) async -> [String: Any]? {
        guard let url = buildURL("https://music.163.com/api/song/lyric", query: [
            ("os", "pc"), ("id", id), ("lv", "-1"), ("kv", "-1"), ("tv", "-1"), ("yv", "-1"), ("rv", "-1"),
        ]),
        let root = try? await requestJSONObject(url: url, timeout: 4.0) as? [String: Any],
        (root["code"] as? Int) == 200 else { return nil }
        return root
    }

    private func fetchNeteaseLyrics(id: String, songDuration: Double) async -> RawLyricPayload? {
        guard id.allSatisfy(\.isNumber), !id.isEmpty else { return nil }

        // 并发请求直连与 EAPI 接口（单次 RTT 同时拿全 YRC 逐字 + 翻译，耗时减半）
        async let directRootTask = fetchNeteaseDirectRoot(id: id)
        async let eapiRootTask: [String: Any]? = try? await neteaseEapi(
            endpointPath: "/eapi/song/lyric/v1",
            params: ["id": id, "lv": -1, "tv": -1, "rv": -1, "yv": -1, "ytv": -1, "yrv": -1]
        )

        let (directRoot, eapiRoot) = await (directRootTask, eapiRootTask)
        let direct = directRoot.flatMap { extractNeteasePayload($0) }
        let fallback = eapiRoot.flatMap { extractNeteasePayload($0) }

        let directPrec = direct.map {
            NativeLyricsMatcher.lyricsPrecision(NativeLyricsMatcher.parseFallbackLyrics(payload: $0, songDurationSec: songDuration))
        } ?? 0
        let fbPrec = fallback.map {
            NativeLyricsMatcher.lyricsPrecision(NativeLyricsMatcher.parseFallbackLyrics(payload: $0, songDurationSec: songDuration))
        } ?? 0

        let chosen: RawLyricPayload?
        if let fb = fallback, fbPrec > directPrec {
            chosen = mergeNeteasePayloads(primary: fb, other: direct)
        } else if let d = direct, directPrec > 0 {
            chosen = mergeNeteasePayloads(primary: d, other: fallback)
        } else {
            chosen = fallback ?? direct
        }

        guard let result = chosen else { return nil }
        if result.format == "yrc",
           !result.lineContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           NativeLyricsMatcher.lyricsPrecision(NativeLyricsMatcher.parseFallbackLyrics(payload: result, songDurationSec: songDuration)) == 0 {
            var downgraded = result
            downgraded.format = detectLyricFormat(result.lineContent)
            downgraded.content = result.lineContent
            downgraded.lineContent = ""
            return downgraded
        }
        return result
    }

    // MARK: - Provider: Soda (汽水音乐)

    private func searchSodaSongs(keyword: String) async -> [LyricSearchCandidate] {
        guard let url = buildURL("https://api.qishui.com/luna/search/track", query: [
            ("q", keyword), ("cursor", "0"), ("count", "\(Self.searchLimit)"),
            ("aid", "386088"), ("device_platform", "android"), ("os", "android"),
            ("ssmix", "a"), ("cdid", "46556f98-1720-4248-83da-62b74b60b46a"),
            ("channel", "xiaomi_8478_64"), ("app_name", "luna"),
            ("version_code", "100198030"), ("version_name", "19.8.0"),
            ("manifest_version_code", "100198030"), ("update_version_code", "100198030"),
            ("resolution", "1080*1920"), ("dpi", "480"),
            ("device_type", "ABR-AL80"), ("device_brand", "HUAWEI"),
            ("language", "zh"), ("os_api", "35"), ("os_version", "15"), ("ac", "wifi"),
            ("device_model", "ABR-AL80"), ("package", "com.luna.music"),
            ("sim_region", "cn"), ("iid", "2204957404569386"),
            ("device_id", "2204957404565290"),
            ("_rticket", "\(Int64(Date().timeIntervalSince1970 * 1000))"),
        ]),
        let root = try? await requestJSONObject(url: url, timeout: 4.0) as? [String: Any] else { return [] }
        let container = (root["data"] as? [String: Any]).flatMap { $0["result_groups"] != nil ? $0 : nil } ?? root
        guard let groups = container["result_groups"] as? [[String: Any]] else { return [] }

        var seen = Set<String>()
        var out: [LyricSearchCandidate] = []
        var idx = 0
        for group in groups {
            guard let items = group["data"] as? [[String: Any]] else { continue }
            for item in items {
                guard let entity = item["entity"] as? [String: Any],
                      let song = entity["track"] as? [String: Any],
                      let idVal = song["id"] else { continue }
                let id = "\(idVal)"
                guard id.allSatisfy(\.isNumber), seen.insert(id).inserted else { continue }
                let title = (song["name"] as? String) ?? ""
                let artists = (song["artists"] as? [[String: Any]]) ?? []
                let artist = artists.compactMap { ($0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: ", ")
                guard !title.isEmpty else { continue }
                let album = ((song["album"] as? [String: Any])?["name"] as? String) ?? ""
                let durMs = (song["duration"] as? Double) ?? Double(song["duration"] as? Int ?? 0)
                out.append(LyricSearchCandidate(
                    id: id, title: title, artist: artist, album: album,
                    duration: max(0, durMs / 1000.0), searchIndex: idx
                ))
                idx += 1
            }
        }
        return out
    }

    private func fetchSodaLyrics(id: String) async -> RawLyricPayload? {
        guard id.allSatisfy(\.isNumber), !id.isEmpty,
              let url = buildURL("https://beta-luna.douyin.com/luna/h5/seo_track", query: [
                  ("track_id", id), ("device_platform", "web"),
              ]),
              let root = try? await requestJSONObject(url: url, timeout: 4.0) as? [String: Any] else { return nil }
        let dataObj = root["data"] as? [String: Any]
        let seoTrack = (root["seo_track"] as? [String: Any]) ?? (dataObj?["seo_track"] as? [String: Any])
        let lyricObj = seoTrack?["lyric"] ?? root["lyric"] ?? dataObj?["lyric"]
        let content: String
        var trans = ""
        if let str = lyricObj as? String {
            content = str
        } else if let dict = lyricObj as? [String: Any] {
            content = (dict["content"] as? String) ?? (dict["lyric"] as? String) ?? ""
            if let translations = dict["translations"] as? [String: Any] {
                if let cn = translations["cn"] as? String { trans = cn }
                else if let cnDict = translations["cn"] as? [String: Any] {
                    trans = (cnDict["content"] as? String) ?? (cnDict["lyric"] as? String) ?? ""
                } else if let zh = translations["zh"] as? String { trans = zh }
            }
        } else {
            return nil
        }
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return RawLyricPayload(format: detectLyricFormat(content), content: content, translation: trans, language: "zh")
    }

    // MARK: - Source 8: LRCLIB Fallback

    private func fetchFromLrclib(song: LyricSongQuery) async -> PlatformHit? {
        guard !song.title.isEmpty, !Task.isCancelled else { return nil }
        var params: [(String, String)] = [("track_name", song.title)]
        if !song.artist.isEmpty { params.append(("artist_name", song.artist)) }
        if !song.album.isEmpty { params.append(("album_name", song.album)) }
        guard let url = buildURL("https://lrclib.net/api/search", query: params),
              let items = try? await requestJSONObject(url: url, timeout: 4.5) as? [[String: Any]],
              !items.isEmpty else { return nil }

        let candidates: [LyricSearchCandidate] = items.enumerated().compactMap { idx, item in
            guard let synced = item["syncedLyrics"] as? String,
                  !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            let id = item["id"].map { "\($0)" } ?? "\(idx)"
            return LyricSearchCandidate(
                id: id,
                title: (item["trackName"] as? String) ?? "",
                artist: (item["artistName"] as? String) ?? "",
                album: (item["albumName"] as? String) ?? "",
                duration: (item["duration"] as? Double) ?? Double(item["duration"] as? Int ?? 0),
                searchIndex: idx,
                syncedLyrics: synced
            )
        }
        let ranked = NativeLyricsMatcher.rankTcrrryCandidates(song: song, candidates: candidates, allowRankFallback: false)
        for cand in ranked.prefix(2) {
            guard let synced = cand.syncedLyrics else { continue }
            let payload = RawLyricPayload(format: "lrc", content: synced, language: "und")
            if let parsed = NativeLyricsMatcher.parseFallbackLyrics(payload: payload, songDurationSec: max(song.duration, cand.duration)),
               NativeLyricsMatcher.lyricsPrecision(parsed) >= 2,
               !NativeLyricsMatcher.isEffectivelyInstrumentalOrEmpty(parsedLines: parsed.data) {
                return PlatformHit(
                    provider: "lrclib",
                    candidate: cand,
                    parsed: parsed,
                    precision: 2,
                    quality: NativeLyricsMatcher.candidateQuality(parsed, matchScore: cand.matchScore)
                )
            }
        }
        return nil
    }

    // MARK: - Cross-Source NetEase Chinese Translation Backfill

    private func fetchNetEaseTranslationLrc(queries: [LyricSongQuery]) async -> String {
        await fetchNetEaseTranslationLrcWithStatus(queries: queries).lrc
    }

    private func fetchNetEaseTranslationLrcWithStatus(queries: [LyricSongQuery]) async -> (lrc: String, hadTransportError: Bool) {
        let neteaseHost = "music.163.com"
        let beforeFailureUntil = failedHostUntil[neteaseHost]
        for song in queries {
            if Task.isCancelled { break }
            guard let plan = NativeLyricsMatcher.tcrrrySearchPlans(song: song).first else { continue }
            let raw = await searchNeteaseSongs(keyword: plan.query)
            let candidates = NativeLyricsMatcher.rankTcrrryCandidates(
                song: song,
                candidates: raw,
                searchTitle: plan.title,
                allowRankFallback: plan.includesArtist
            ).prefix(2)
            for cand in candidates {
                if Task.isCancelled { break }
                if let payload = await fetchNeteaseLyrics(id: cand.id, songDuration: song.duration),
                   !payload.translation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return (payload.translation, false)
                }
            }
        }
        let afterFailureUntil = failedHostUntil[neteaseHost]
        let hadTransportError = afterFailureUntil != nil && afterFailureUntil != beforeFailureUntil
        return ("", hadTransportError)
    }

    private func detectLyricFormat(_ content: String) -> String {
        if content.range(of: #"(?m)(?:^|\n)\s*\[\d+,\d+\].*?<\d+,\d+,\d+>"#, options: .regularExpression) != nil {
            return "krc"
        }
        if content.range(of: #"\[\d+:\d{2}(?:[.:]\d+)?\]"#, options: .regularExpression) != nil {
            return "lrc"
        }
        return "text"
    }
}
