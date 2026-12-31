import CryptoKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// 纯 Swift 手机端网易云音乐全功能直连服务（1:1 移植 server/neteaseService.mjs）：
/// 支持二维码扫码登录、Cookie 校验、主页精选与官方榜单、歌单/专辑/艺人/每日推荐详情、全站搜索与无损音频流直连解析。
actor NativeNeteaseService {
    static let shared = NativeNeteaseService()

    private static let referer = "https://music.163.com/"
    private static let baseCookie = "os=pc; appver=3.0.18.203152; channel=netease"
    private static let defaultUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    private static let placeholderPicId = "5639395138885805"
    private static let cookieDefaultsKey = "glowmusic.nativeNeteaseCookie.v1"
    private static let cookieKeychainAccount = "netease.cookie.v1"

    private let session: URLSession
    private let credentials: KeychainCredentialStore

    init(credentials: KeychainCredentialStore = .shared, session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.httpShouldSetCookies = false
            cfg.httpCookieAcceptPolicy = .never
            cfg.timeoutIntervalForRequest = 10
            cfg.timeoutIntervalForResource = 16
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg)
        }
        self.credentials = credentials
    }

    // MARK: - Cookie Persistence & Normalization

    func savedCookie() -> String {
        credentials.readString(account: Self.cookieKeychainAccount, legacyDefaultsKey: Self.cookieDefaultsKey)
    }

    private struct VerifiedAccount: Codable {
        let fingerprint: Data
        let info: NetEaseAccountInfo
    }
    private static let verifiedKey = "netease.verified.v1"
    private var verificationRevision: UInt64 = 0

    private func verifiedAccount(for cookie: String) -> NetEaseAccountInfo? {
        let raw = credentials.readString(account: Self.verifiedKey)
        guard let data = raw.data(using: .utf8),
              let cached = try? JSONDecoder().decode(VerifiedAccount.self, from: data),
              cached.fingerprint == Data(SHA256.hash(data: Data(cookie.utf8))) else { return nil }
        return cached.info
    }

    private func checkedCookie(uid: Int) throws -> String {
        try Task.checkCancellation()
        let cookie = savedCookie()
        guard verifiedAccount(for: cookie)?.uid == uid else {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "网易云账号已变更，请重新验证"])
        }
        return cookie
    }

    func saveCookie(_ raw: String) -> String {
        let norm = Self.normalizeCookie(raw)
        verificationRevision &+= 1
        if norm != savedCookie() { credentials.delete(account: Self.verifiedKey) }
        if norm.isEmpty {
            credentials.delete(account: Self.cookieKeychainAccount, legacyDefaultsKey: Self.cookieDefaultsKey)
        } else {
            credentials.writeString(norm, account: Self.cookieKeychainAccount, legacyDefaultsKey: Self.cookieDefaultsKey)
        }
        return norm
    }

    func clearCookie() {
        verificationRevision &+= 1
        credentials.delete(account: Self.verifiedKey)
        credentials.delete(account: Self.cookieKeychainAccount, legacyDefaultsKey: Self.cookieDefaultsKey)
    }

    static func hasMusicU(_ cookie: String) -> Bool {
        cookie.split(separator: ";").contains { seg in
            let s = seg.trimmingCharacters(in: .whitespacesAndNewlines)
            return s.hasPrefix("MUSIC_U=") && s.count > "MUSIC_U=".count
        }
    }

    static func normalizeCookie(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'`"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        var musicU = ""
        var csrf = ""

        for rawLine in trimmed.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            let low = line.lowercased()
            if low.hasPrefix("set-cookie:") {
                line = String(line.dropFirst(11)).trimmingCharacters(in: .whitespaces)
            } else if low.hasPrefix("cookie:") {
                line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            }

            if line.contains("\t") {
                let cols = line.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if cols.count >= 2 {
                    if cols[0].lowercased() == "music_u" {
                        musicU = cols[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                        continue
                    }
                    if cols[0].lowercased() == "__csrf" {
                        csrf = cols[1].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                        continue
                    }
                }
            }

            for rawSeg in line.split(separator: ";") {
                var seg = rawSeg.trimmingCharacters(in: .whitespaces)
                let slow = seg.lowercased()
                if slow.hasPrefix("set-cookie:") { seg = String(seg.dropFirst(11)).trimmingCharacters(in: .whitespaces) }
                else if slow.hasPrefix("cookie:") { seg = String(seg.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
                if let eq = seg.firstIndex(of: "=") {
                    let k = String(seg[..<eq]).trimmingCharacters(in: .whitespaces).lowercased()
                    let v = String(seg[seg.index(after: eq)...])
                        .trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    if k == "music_u" && !v.isEmpty { musicU = v }
                    else if k == "__csrf" && !v.isEmpty { csrf = v }
                }
            }
        }

        if !musicU.isEmpty {
            return csrf.isEmpty ? "MUSIC_U=\(musicU)" : "MUSIC_U=\(musicU); __csrf=\(csrf)"
        }
        if trimmed.count >= 40,
           trimmed.range(of: #"^[A-Za-z0-9_.\-+~]+$"#, options: .regularExpression) != nil {
            return "MUSIC_U=\(trimmed)"
        }
        return ""
    }

    // MARK: - QR Login & Account Verification

    func startQRLogin() async throws -> QRStartResponse {
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        let json = try await fetchJSON("https://music.163.com/api/login/qrcode/unikey?type=1&timestamp=\(ts)")
        let unikey = ((json["unikey"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !unikey.isEmpty else {
            return QRStartResponse(ok: false, error: "获取网易云登录二维码 Key 失败")
        }
        let qrUrl = "https://music.163.com/login?codekey=\(unikey)"
        let dataUrl = Self.generateQRCodeDataUrl(from: qrUrl)
        return QRStartResponse(
            ok: true,
            unikey: unikey,
            key: unikey,
            mode: "netease",
            qrUrl: qrUrl,
            qrDataUrl: dataUrl,
            message: "请使用网易云音乐 App 扫码登录（或保存二维码后相册扫码）",
            error: nil
        )
    }

    func pollQRLogin(key: String) async throws -> (QRPollResponse, String?) {
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        let encoded = key.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? key
        guard let url = URL(string: "https://music.163.com/api/login/qrcode/client/login?key=\(encoded)&type=1&timestamp=\(ts)") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
        req.setValue(Self.referer, forHTTPHeaderField: "Referer")
        req.setValue(Self.baseCookie, forHTTPHeaderField: "Cookie")

        let (data, resp) = try await session.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        var rawLines: [String] = []
        if let http = resp as? HTTPURLResponse {
            for (k, v) in http.allHeaderFields {
                if "\(k)".lowercased() == "set-cookie" {
                    rawLines.append("\(v)")
                }
            }
            if let fields = http.allHeaderFields as? [String: String] {
                let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
                for c in cookies {
                    rawLines.append("\(c.name)=\(c.value)")
                }
            }
        }
        if let bodyCookie = json["cookie"] as? String, !bodyCookie.isEmpty {
            rawLines.append(bodyCookie)
        }

        let code = (json["code"] as? Int) ?? Int("\(json["code"] ?? "0")") ?? 0
        let fallbackMsg: String
        switch code {
        case 800: fallbackMsg = "二维码已过期，请点击重新生成"
        case 801: fallbackMsg = "等待网易云音乐 App 扫码…"
        case 802: fallbackMsg = "已扫码，请在网易云 App 点击确认登录"
        case 803: fallbackMsg = "登录成功！正在同步网易云账号…"
        default: fallbackMsg = "等待扫码响应…"
        }
        let message = ((json["message"] as? String)?.isEmpty == false ? (json["message"] as? String)! : fallbackMsg)
        let norm = Self.normalizeCookie(rawLines.joined(separator: "\n"))
        if code == 803 && Self.hasMusicU(norm) {
            return (QRPollResponse(ok: true, code: code, message: message, loggedIn: true, error: nil), norm)
        }
        return (QRPollResponse(ok: true, code: code, message: message, loggedIn: false, error: nil), nil)
    }

    func verifyAccount(rawCookie: String? = nil) async -> NetEaseAccountInfo {
        let norm = Self.normalizeCookie(rawCookie ?? savedCookie())
        guard Self.hasMusicU(norm) else {
            return .empty
        }
        verificationRevision &+= 1
        let revision = verificationRevision
        async let acctTask = try? fetchJSON("https://music.163.com/api/nuser/account/get", cookie: norm, timeout: 8)
        async let vipTask = try? fetchJSON("https://music.163.com/api/music-vip-membership/front/vip/info", cookie: norm, timeout: 8)
        let acctJson = await acctTask
        let vipJson = await vipTask

        let canPersist = revision == verificationRevision && !Task.isCancelled && savedCookie() == norm
        let code = acctJson?["code"] as? Int
        guard let json = acctJson, (code ?? 200) < 500 else {
            if let cached = verifiedAccount(for: norm) { return cached }
            return NetEaseAccountInfo(
                loggedIn: false, uid: 0, nickname: "", avatarUrl: "",
                isVip: false, vipLabel: "", message: "网络异常，网易云账号校验失败"
            )
        }
        let profile = json["profile"] as? [String: Any]
        let account = json["account"] as? [String: Any]
        let isAnon = (account?["anonimousUser"] as? Bool) ?? false
        let uid = (profile?["userId"] as? Int)
            ?? (!isAnon ? (account?["id"] as? Int) : nil)
            ?? 0
        guard uid > 0, code != 301, code != 401 else {
            if code == 301 || code == 401 {
                if canPersist { credentials.delete(account: Self.verifiedKey) }
            } else if let cached = verifiedAccount(for: norm) {
                return cached
            }
            return NetEaseAccountInfo(
                loggedIn: false, uid: 0, nickname: "", avatarUrl: "",
                isVip: false, vipLabel: "", message: "Cookie 已过期或无效，请重新扫码登录或粘贴最新 MUSIC_U"
            )
        }
        let nickname = (profile?["nickname"] as? String) ?? (account?["userName"] as? String) ?? "网易云用户"
        let avatarUrl = Self.upgradeCover((profile?["avatarUrl"] as? String) ?? "", dim: 160)
        let vipType = (profile?["vipType"] as? Int) ?? (account?["vipType"] as? Int) ?? 0
        let vip = Self.parseVipInfo(vipJson ?? [:], fallbackVipType: vipType)
        let info = NetEaseAccountInfo(
            loggedIn: true,
            uid: uid,
            nickname: nickname,
            avatarUrl: avatarUrl,
            isVip: vip.isVip,
            vipLabel: vip.vipLabel,
            message: "已登录：\(nickname) · \(vip.vipLabel) (UID \(uid))"
        )
        if canPersist {
            let entry = VerifiedAccount(fingerprint: Data(SHA256.hash(data: Data(norm.utf8))), info: info)
            if let data = try? JSONEncoder().encode(entry) {
                _ = credentials.writeString(String(decoding: data, as: UTF8.self), account: Self.verifiedKey)
            }
        }
        return info
    }

    // MARK: - Home / Detail / Search

    func fetchHome() async -> [CatalogShelf] {
        let cookie = savedCookie()
        let hasLogin = Self.hasMusicU(cookie)

        async let persTask = try? fetchJSON("https://music.163.com/api/personalized/playlist?limit=12", method: "POST", form: [], cookie: cookie)
        async let topTask = try? fetchJSON("https://music.163.com/api/toplist", cookie: cookie)
        async let newSongTask = try? fetchJSON("https://music.163.com/api/personalized/newsong?limit=12", method: "POST", form: [], cookie: cookie)
        async let newAlbTask = try? fetchJSON("https://music.163.com/api/album/new?limit=12&offset=0", cookie: cookie)
        async let hotPlTask = try? fetchJSON("https://music.163.com/api/playlist/list?cat=%E5%85%A8%E9%83%A8&order=hot&limit=12&offset=0", cookie: cookie)

        let pers = await persTask
        let top = await topTask
        let newSong = await newSongTask
        let newAlb = await newAlbTask
        let hotPl = await hotPlTask

        var shelves: [CatalogShelf] = []

        var topItems: [CatalogCard] = []
        if hasLogin {
            topItems.append(CatalogCard(
                id: "daily",
                kind: "ne-daily",
                backend: "netease",
                title: "每日歌曲推荐",
                subtitle: "根据你的网易云听歌口味定制",
                description: nil,
                badge: "每日推荐",
                artworkUrl: "https://p1.music.126.net/6y-UleORITEDbvrOLV0Q8A==/5639395138885805.jpg?param=480y480",
                trackCount: nil,
                appleMusicUrl: nil
            ))
        }
        if let list = pers?["result"] as? [[String: Any]] {
            for item in list.prefix(12) {
                guard let idVal = item["id"] else { continue }
                let copy = (item["copywriter"] as? String) ?? ""
                let sub = copy.isEmpty ? Self.formatPlayCount(item["playCount"]) : copy
                topItems.append(CatalogCard(
                    id: "\(idVal)",
                    kind: "ne-playlist",
                    backend: "netease",
                    title: (item["name"] as? String) ?? "",
                    subtitle: sub,
                    description: nil,
                    badge: "推荐歌单",
                    artworkUrl: Self.upgradeCover((item["picUrl"] as? String) ?? "", dim: 480),
                    trackCount: nil,
                    appleMusicUrl: nil
                ))
            }
        }
        if !topItems.isEmpty {
            shelves.append(CatalogShelf(
                id: "ne-top-picks",
                title: "为你推荐 · 网易云精选",
                subtitle: "个性化推荐与热门精选歌单",
                layout: "hero",
                items: topItems,
                tracks: nil
            ))
        }

        if let list = newSong?["result"] as? [[String: Any]] {
            let tracks = list.prefix(12).compactMap { item -> TrackItem? in
                guard let song = item["song"] as? [String: Any] else { return nil }
                return Self.parseSong(song, fallbackArt: (item["picUrl"] as? String) ?? "")
            }
            if !tracks.isEmpty {
                shelves.append(CatalogShelf(
                    id: "ne-new-songs",
                    title: "推荐新音乐",
                    subtitle: "手机直连播放并加载逐字歌词",
                    layout: "tracks",
                    items: nil,
                    tracks: tracks
                ))
            }
        }

        if let list = top?["list"] as? [[String: Any]] {
            let charts = list.prefix(12).compactMap { item -> CatalogCard? in
                guard let idVal = item["id"] else { return nil }
                return CatalogCard(
                    id: "\(idVal)",
                    kind: "ne-playlist",
                    backend: "netease",
                    title: (item["name"] as? String) ?? "",
                    subtitle: (item["updateFrequency"] as? String) ?? "官方榜单",
                    description: nil,
                    badge: "官方榜",
                    artworkUrl: Self.upgradeCover((item["coverImgUrl"] as? String) ?? "", dim: 480),
                    trackCount: nil,
                    appleMusicUrl: nil
                )
            }
            if !charts.isEmpty {
                shelves.append(CatalogShelf(
                    id: "ne-toplists",
                    title: "官方排行榜",
                    subtitle: "飙升榜 · 新歌榜 · 热歌榜 · 原创榜",
                    layout: "cards",
                    items: charts,
                    tracks: nil
                ))
            }
        }

        if let list = newAlb?["albums"] as? [[String: Any]] {
            let albums = list.prefix(12).compactMap { item -> CatalogCard? in
                guard let idVal = item["id"] else { return nil }
                let artist = ((item["artist"] as? [String: Any])?["name"] as? String) ?? "新碟首发"
                let pic = (item["picUrl"] as? String) ?? (item["blurPicUrl"] as? String) ?? ""
                return CatalogCard(
                    id: "\(idVal)",
                    kind: "ne-album",
                    backend: "netease",
                    title: (item["name"] as? String) ?? "",
                    subtitle: artist,
                    description: nil,
                    badge: "新碟",
                    artworkUrl: Self.upgradeCover(pic, dim: 480),
                    trackCount: nil,
                    appleMusicUrl: nil
                )
            }
            if !albums.isEmpty {
                shelves.append(CatalogShelf(
                    id: "ne-new-albums",
                    title: "新碟首发",
                    subtitle: "网易云最新发行专辑",
                    layout: "cards",
                    items: albums,
                    tracks: nil
                ))
            }
        }

        if let list = hotPl?["playlists"] as? [[String: Any]] {
            let items = list.prefix(12).compactMap { item -> CatalogCard? in
                guard let idVal = item["id"] else { return nil }
                let nick = ((item["creator"] as? [String: Any])?["nickname"] as? String) ?? "网友精选"
                return CatalogCard(
                    id: "\(idVal)",
                    kind: "ne-playlist",
                    backend: "netease",
                    title: (item["name"] as? String) ?? "",
                    subtitle: "by \(nick)",
                    description: nil,
                    badge: "歌单广场",
                    artworkUrl: Self.upgradeCover((item["coverImgUrl"] as? String) ?? "", dim: 480),
                    trackCount: nil,
                    appleMusicUrl: nil
                )
            }
            if !items.isEmpty {
                shelves.append(CatalogShelf(
                    id: "ne-hot-playlists",
                    title: "网友精选碟",
                    subtitle: "按热度实时更新",
                    layout: "cards",
                    items: items,
                    tracks: nil
                ))
            }
        }

        return shelves
    }

    func fetchDetail(kind: String, id: String, titleHint: String = "") async throws -> CatalogDetail {
        let cookie = savedCookie()
        let encId = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id

        if kind == "ne-daily" {
            guard Self.hasMusicU(cookie) else {
                throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "请先在设置中扫码或绑定 Cookie 登录网易云账号"])
            }
            let json = try await fetchJSON("https://music.163.com/api/v3/discovery/recommend/songs", cookie: cookie)
            let rawArr = ((json["data"] as? [String: Any])?["dailySongs"] as? [[String: Any]])
                ?? (json["recommend"] as? [[String: Any]]) ?? []
            let tracks = rawArr.compactMap { Self.parseSong($0) }
            return CatalogDetail(
                id: "daily", kind: "ne-daily", backend: "netease",
                title: "每日歌曲推荐", subtitle: "网易云每日定制 · \(tracks.count) 首歌曲",
                description: "根据你的听歌口味每日 6:00 更新",
                artworkUrl: tracks.first?.artworkUrl ?? "", tracks: tracks
            )
        }

        if kind == "ne-album" {
            let json = try await fetchJSON("https://music.163.com/api/v1/album/\(encId)", cookie: cookie)
            let alb = (json["album"] as? [String: Any]) ?? [:]
            let art = Self.upgradeCover((alb["picUrl"] as? String) ?? "", dim: 600)
            let tracks = ((json["songs"] as? [[String: Any]]) ?? []).compactMap { Self.parseSong($0, fallbackArt: art) }
            return CatalogDetail(
                id: id, kind: "ne-album", backend: "netease",
                title: (alb["name"] as? String) ?? (titleHint.isEmpty ? "网易云专辑" : titleHint),
                subtitle: ((alb["artist"] as? [String: Any])?["name"] as? String) ?? "网易云专辑",
                description: (alb["description"] as? String) ?? "",
                artworkUrl: art, tracks: tracks
            )
        }

        if kind == "ne-artist" {
            let json = try await fetchJSON("https://music.163.com/api/v1/artist/\(encId)", cookie: cookie)
            let artist = (json["artist"] as? [String: Any]) ?? [:]
            let pic = (artist["picUrl"] as? String) ?? (artist["img1v1Url"] as? String) ?? ""
            let tracks = ((json["hotSongs"] as? [[String: Any]]) ?? []).compactMap { Self.parseSong($0) }
            return CatalogDetail(
                id: id, kind: "ne-artist", backend: "netease",
                title: (artist["name"] as? String) ?? (titleHint.isEmpty ? "网易云艺人" : titleHint),
                subtitle: "网易云艺人 · \(tracks.count) 首热门歌曲",
                description: (artist["briefDesc"] as? String) ?? "",
                artworkUrl: Self.upgradeCover(pic, dim: 600), tracks: tracks
            )
        }

        // ne-playlist
        let qId = id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? id
        let json = try await fetchJSON("https://music.163.com/api/v6/playlist/detail?id=\(qId)&n=500&s=0", cookie: cookie)
        guard let pl = json["playlist"] as? [String: Any] else {
            throw NSError(domain: "GlowMusic", code: 404, userInfo: [NSLocalizedDescriptionKey: "未能加载网易云歌单详情"])
        }
        let inlineTracks = ((pl["tracks"] as? [[String: Any]]) ?? []).compactMap { Self.parseSong($0) }
        var byId: [String: TrackItem] = [:]
        for t in inlineTracks { byId[t.rawId] = t }

        let orderedIds: [String] = ((pl["trackIds"] as? [[String: Any]]) ?? []).compactMap { item in
            guard let idVal = item["id"] else { return nil }
            let s = "\(idVal)"
            return s.allSatisfy(\.isNumber) ? s : nil
        }.prefix(200).map { $0 }

        let missing = orderedIds.filter { byId[$0] == nil }
        if !missing.isEmpty {
            let hydrated = await fetchSongsDetailBatch(ids: missing, cookie: cookie).tracks
            for t in hydrated {
                if byId[t.rawId] == nil { byId[t.rawId] = t }
            }
        }
        let tracks = orderedIds.isEmpty ? inlineTracks : orderedIds.compactMap { byId[$0] }
        let creator = ((pl["creator"] as? [String: Any])?["nickname"] as? String) ?? "网易云歌单"
        return CatalogDetail(
            id: id, kind: "ne-playlist", backend: "netease",
            title: (pl["name"] as? String) ?? (titleHint.isEmpty ? "网易云歌单" : titleHint),
            subtitle: "\(creator) · \(tracks.count) 首歌曲",
            description: (pl["description"] as? String) ?? "",
            artworkUrl: Self.upgradeCover((pl["coverImgUrl"] as? String) ?? "", dim: 600),
            tracks: tracks
        )
    }

    private func fetchSongsDetailBatch(ids: [String], cookie: String) async -> (tracks: [TrackItem], failedChunks: Int) {
        guard !ids.isEmpty else { return ([], 0) }
        let chunkSize = 200
        var chunks: [[String]] = []
        var idx = 0
        while idx < ids.count {
            let end = min(idx + chunkSize, ids.count)
            chunks.append(Array(ids[idx..<end]))
            idx = end
        }

        // 限制 4 并发批量补全曲目详情，1000+ 首我喜欢可在 1 秒左右完整拉齐；显式记录失败分片数防止缺歌被记为完整
        var resultsByChunk: [Int: [TrackItem]] = [:]
        var failedChunks = 0
        let maxConcurrency = 4
        var nextIndex = 0
        await withTaskGroup(of: (Int, [TrackItem]?).self) { group in
            while !Task.isCancelled && nextIndex < min(maxConcurrency, chunks.count) {
                let cIdx = nextIndex
                let chunk = chunks[cIdx]
                nextIndex += 1
                group.addTask {
                    let items = await self.fetchSingleSongDetailChunk(chunk, cookie: cookie)
                    return (cIdx, items)
                }
            }
            while let (cIdx, items) = await group.next() {
                if Task.isCancelled { group.cancelAll(); break }
                if let items {
                    resultsByChunk[cIdx] = items
                } else {
                    failedChunks += 1
                }
                if nextIndex < chunks.count {
                    let nextIdx = nextIndex
                    let chunk = chunks[nextIdx]
                    nextIndex += 1
                    group.addTask {
                        let fetched = await self.fetchSingleSongDetailChunk(chunk, cookie: cookie)
                        return (nextIdx, fetched)
                    }
                }
            }
        }
        var out: [TrackItem] = []
        out.reserveCapacity(ids.count)
        for i in 0..<chunks.count {
            if let part = resultsByChunk[i] {
                out.append(contentsOf: part)
            }
        }
        return (out, failedChunks)
    }

    private func fetchSingleSongDetailChunk(_ chunk: [String], cookie: String) async -> [TrackItem]? {
        let cParam = "[" + chunk.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
        guard let json = try? await fetchJSON(
            "https://music.163.com/api/v3/song/detail",
            method: "POST",
            form: [("c", cParam)],
            cookie: cookie,
            timeout: 12
        ),
        let songs = json["songs"] as? [[String: Any]] else {
            return nil
        }
        return songs.compactMap { Self.parseSong($0) }
    }

    private func fetchJSONResult(
        _ urlStr: String,
        method: String = "GET",
        form: [(String, String)]? = nil,
        cookie: String = "",
        timeout: TimeInterval = 10
    ) async -> Result<[String: Any], Error> {
        do {
            return .success(try await fetchJSON(urlStr, method: method, form: form, cookie: cookie, timeout: timeout))
        } catch {
            return .failure(error)
        }
    }

    func searchCatalog(query: String, scope: SearchEntityScope = .all) async -> CatalogSearchBucket {
        await searchCatalogWithStatus(query: query, scope: scope).bucket
    }

    func searchCatalogWithStatus(query: String, scope: SearchEntityScope = .all) async -> CatalogSearchSourceUpdate {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            return CatalogSearchSourceUpdate(
                platform: .netease,
                bucket: CatalogSearchBucket(songs: [], playlists: [], albums: [], artists: []),
                succeeded: true,
                errorMessage: nil
            )
        }
        let cookie = savedCookie()
        let needPlaylists = scope.includesPlaylists
        let needAlbums = scope.includesAlbums
        let needArtists = scope.includesArtists

        async let sTask = fetchJSONResult("https://music.163.com/api/cloudsearch/pc", method: "POST", form: [("s", q), ("type", "1"), ("limit", "20"), ("offset", "0")], cookie: cookie)
        async let pTask: Result<[String: Any], Error>? = needPlaylists
            ? fetchJSONResult("https://music.163.com/api/cloudsearch/pc", method: "POST", form: [("s", q), ("type", "1000"), ("limit", "10"), ("offset", "0")], cookie: cookie)
            : nil
        async let alTask: Result<[String: Any], Error>? = needAlbums
            ? fetchJSONResult("https://music.163.com/api/cloudsearch/pc", method: "POST", form: [("s", q), ("type", "10"), ("limit", "10"), ("offset", "0")], cookie: cookie)
            : nil
        async let arTask: Result<[String: Any], Error>? = needArtists
            ? fetchJSONResult("https://music.163.com/api/cloudsearch/pc", method: "POST", form: [("s", q), ("type", "100"), ("limit", "8"), ("offset", "0")], cookie: cookie)
            : nil

        let (resSongs, resPlaylists, resAlbums, resArtists) = await (sTask, pTask, alTask, arTask)

        var anySuccess = false
        var firstError: String?

        func unwrap(_ res: Result<[String: Any], Error>?) -> [String: Any]? {
            guard let res else { return nil }
            switch res {
            case .success(let obj):
                anySuccess = true
                return obj
            case .failure(let err):
                firstError = firstError ?? err.localizedDescription
                return nil
            }
        }

        let rSongs = unwrap(resSongs)
        let rPlaylists = unwrap(resPlaylists)
        let rAlbums = unwrap(resAlbums)
        let rArtists = unwrap(resArtists)

        let songs = (((rSongs?["result"] as? [String: Any])?["songs"] as? [[String: Any]]) ?? []).compactMap { Self.parseSong($0) }
        let playlists = (((rPlaylists?["result"] as? [String: Any])?["playlists"] as? [[String: Any]]) ?? []).compactMap { v -> CatalogCard? in
            guard let idVal = v["id"] else { return nil }
            return CatalogCard(
                id: "\(idVal)", kind: "ne-playlist", backend: "netease",
                title: (v["name"] as? String) ?? "",
                subtitle: ((v["creator"] as? [String: Any])?["nickname"] as? String) ?? "网易云歌单",
                description: nil, badge: "歌单",
                artworkUrl: Self.upgradeCover((v["coverImgUrl"] as? String) ?? "", dim: 480),
                trackCount: nil, appleMusicUrl: nil
            )
        }
        let albums = (((rAlbums?["result"] as? [String: Any])?["albums"] as? [[String: Any]]) ?? []).compactMap { v -> CatalogCard? in
            guard let idVal = v["id"] else { return nil }
            let pic = (v["picUrl"] as? String) ?? (v["blurPicUrl"] as? String) ?? ""
            return CatalogCard(
                id: "\(idVal)", kind: "ne-album", backend: "netease",
                title: (v["name"] as? String) ?? "",
                subtitle: ((v["artist"] as? [String: Any])?["name"] as? String) ?? "网易云专辑",
                description: nil, badge: "专辑",
                artworkUrl: Self.upgradeCover(pic, dim: 480),
                trackCount: nil, appleMusicUrl: nil
            )
        }
        let artists = (((rArtists?["result"] as? [String: Any])?["artists"] as? [[String: Any]]) ?? []).compactMap { v -> CatalogCard? in
            guard let idVal = v["id"] else { return nil }
            let pic = (v["img1v1Url"] as? String) ?? (v["picUrl"] as? String) ?? ""
            let albSize = (v["albumSize"] as? Int) ?? 0
            return CatalogCard(
                id: "\(idVal)", kind: "ne-artist", backend: "netease",
                title: (v["name"] as? String) ?? "",
                subtitle: albSize > 0 ? "艺人 · \(albSize) 张专辑" : "网易云艺人",
                description: nil, badge: "艺人",
                artworkUrl: Self.upgradeCover(pic, dim: 480),
                trackCount: nil, appleMusicUrl: nil
            )
        }
        return CatalogSearchSourceUpdate(
            platform: .netease,
            bucket: CatalogSearchBucket(songs: songs, playlists: playlists, albums: albums, artists: artists),
            succeeded: anySuccess,
            errorMessage: anySuccess ? nil : (firstError ?? "网易云搜索请求失败")
        )
    }

    // MARK: - Artist Profile, Album Profile & Account Library / Favorite Sync

    func fetchArtistProfile(id: String, nameHint: String = "") async throws -> ArtistProfile {
        let cookie = savedCookie()
        var resolvedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedId.isEmpty || !resolvedId.allSatisfy(\.isNumber) {
            let q = nameHint.trimmingCharacters(in: .whitespacesAndNewlines)
            if !q.isEmpty {
                let outcome = await searchCatalogWithStatus(query: q, scope: .songsAndArtists)
                if !outcome.succeeded {
                    throw NSError(domain: "GlowMusic", code: 503, userInfo: [NSLocalizedDescriptionKey: outcome.errorMessage ?? "无法连接网易云音乐，请检查网络后重试"])
                }
                let normQ = AppleCatalogService.normalizeMatchToken(q)
                if let hit = outcome.bucket.artists?.first(where: {
                    AppleCatalogService.normalizeMatchToken($0.title) == normQ
                }) ?? outcome.bucket.artists?.first {
                    resolvedId = hit.id
                }
            }
        }
        guard !resolvedId.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到该网易云艺人信息"])
        }
        let encId = resolvedId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? resolvedId

        async let baseTask = fetchJSONResult("https://music.163.com/api/v1/artist/\(encId)", cookie: cookie)
        async let albumsTask = fetchJSONResult("https://music.163.com/api/artist/albums/\(encId)?limit=50&offset=0", cookie: cookie)
        async let descTask = fetchJSONResult("https://music.163.com/api/artist/desc?id=\(encId)", cookie: cookie)

        let (baseRes, albumsRes, descRes) = await (baseTask, albumsTask, descTask)
        let baseJson = try? baseRes.get()
        let albumsJson = try? albumsRes.get()
        let descJson = try? descRes.get()

        // 严禁在全部分支均因断网/超时失败时构造空占位档案（否则会被错误缓存导致恢复网络后仍打不开）
        if baseJson == nil && albumsJson == nil && descJson == nil {
            if case .failure(let err) = baseRes { throw err }
            if case .failure(let err) = albumsRes { throw err }
            if case .failure(let err) = descRes { throw err }
            throw NSError(domain: "GlowMusic", code: 503, userInfo: [NSLocalizedDescriptionKey: "加载网易云艺人资料失败，请稍后重试"])
        }

        let artistObj = (baseJson?["artist"] as? [String: Any]) ?? [:]
        let name = ((artistObj["name"] as? String)?.isEmpty == false ? (artistObj["name"] as? String)! : (nameHint.isEmpty ? "网易云艺人" : nameHint))
        let rawPic = (artistObj["picUrl"] as? String) ?? (artistObj["img1v1Url"] as? String) ?? ""
        let heroArt = Self.upgradeCover(rawPic, dim: 900)
        let topSongs = ((baseJson?["hotSongs"] as? [[String: Any]]) ?? []).compactMap { Self.parseSong($0) }

        var bioParts: [String] = []
        if let brief = (descJson?["briefDesc"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !brief.isEmpty {
            bioParts.append(brief)
        } else if let brief = (artistObj["briefDesc"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !brief.isEmpty {
            bioParts.append(brief)
        }
        if let intros = descJson?["introduction"] as? [[String: Any]] {
            for item in intros.prefix(4) {
                let ti = ((item["ti"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let txt = ((item["txt"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !txt.isEmpty {
                    bioParts.append(ti.isEmpty ? txt : "\(ti)\n\(txt)")
                }
            }
        }
        let fullBio = bioParts.joined(separator: "\n\n")

        let hotAlbumsRaw = (albumsJson?["hotAlbums"] as? [[String: Any]]) ?? []
        let allAlbumCards: [CatalogCard] = hotAlbumsRaw.compactMap { item -> CatalogCard? in
            guard let aidVal = item["id"] else { return nil }
            let aid = "\(aidVal)"
            let title = ((item["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            let pubTime = (item["publishTime"] as? Double) ?? Double((item["publishTime"] as? Int64) ?? 0)
            let formatted = AppleCatalogService.formatChineseDate(millis: pubTime)
            let pic = Self.upgradeCover((item["picUrl"] as? String) ?? (item["blurPicUrl"] as? String) ?? "", dim: 600)
            let size = (item["size"] as? Int) ?? 0
            let subType = ((item["type"] as? String) ?? (item["subType"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return CatalogCard(
                id: aid,
                kind: "ne-album",
                backend: "netease",
                title: title,
                subtitle: name,
                description: subType.isEmpty ? nil : subType,
                badge: subType.isEmpty ? "专辑" : subType,
                artworkUrl: pic,
                trackCount: size > 0 ? size : nil,
                appleMusicUrl: nil,
                releaseDate: formatted.date,
                releaseYear: formatted.year,
                artistId: resolvedId
            )
        }

        let classified = AppleCatalogService.classifyArtistReleases(allAlbumCards)
        let finalHero = heroArt.isEmpty ? (classified.latestRelease?.artworkUrl ?? topSongs.first?.artworkUrl ?? "") : heroArt

        return ArtistProfile(
            id: resolvedId,
            backend: "netease",
            name: name,
            artworkUrl: finalHero,
            originPlace: nil,
            birthDate: nil,
            genre: nil,
            biography: fullBio.isEmpty ? nil : fullBio,
            latestRelease: classified.latestRelease,
            topSongs: topSongs,
            essentialAlbums: classified.essentialAlbums,
            albums: classified.albums,
            singlesAndEPs: classified.singlesAndEPs
        )
    }

    func fetchAlbumProfile(id: String, titleHint: String = "", artistHint: String = "") async throws -> AlbumProfile {
        let cookie = savedCookie()
        var resolvedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedId.isEmpty || !resolvedId.allSatisfy(\.isNumber) {
            let q = "\(titleHint) \(artistHint)".trimmingCharacters(in: .whitespacesAndNewlines)
            if !q.isEmpty {
                let outcome = await searchCatalogWithStatus(query: q, scope: .all)
                if !outcome.succeeded {
                    throw NSError(domain: "GlowMusic", code: 503, userInfo: [NSLocalizedDescriptionKey: outcome.errorMessage ?? "无法连接网易云音乐，请检查网络后重试"])
                }
                let normTitle = AppleCatalogService.normalizeMatchToken(titleHint)
                let normArtist = AppleCatalogService.normalizeMatchToken(artistHint)
                let hit = outcome.bucket.albums?.first(where: { card in
                    let ct = AppleCatalogService.normalizeMatchToken(card.title)
                    let ca = AppleCatalogService.normalizeMatchToken(card.subtitle)
                    let titleOk = !normTitle.isEmpty && (ct == normTitle || ct.contains(normTitle) || normTitle.contains(ct))
                    let artistOk = normArtist.isEmpty || ca == normArtist || ca.contains(normArtist) || normArtist.contains(ca)
                    return titleOk && artistOk
                }) ?? (normArtist.isEmpty ? outcome.bucket.albums?.first(where: { $0.title.localizedCaseInsensitiveContains(titleHint) }) : nil)
                if let hit {
                    resolvedId = hit.id
                }
            }
        }
        guard !resolvedId.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到该网易云专辑信息"])
        }
        let encId = resolvedId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? resolvedId
        let json = try await fetchJSON("https://music.163.com/api/v1/album/\(encId)", cookie: cookie)
        let alb = (json["album"] as? [String: Any]) ?? [:]
        let art = Self.upgradeCover((alb["picUrl"] as? String) ?? "", dim: 800)
        let tracks = ((json["songs"] as? [[String: Any]]) ?? []).compactMap { Self.parseSong($0, fallbackArt: art) }
        let artistObj = alb["artist"] as? [String: Any]
        let artistName = ((artistObj?["name"] as? String)?.isEmpty == false ? (artistObj?["name"] as? String)! : (artistHint.isEmpty ? "网易云艺人" : artistHint))
        let artistId = artistObj?["id"].map { "\($0)" }
        let pubTime = (alb["publishTime"] as? Double) ?? Double((alb["publishTime"] as? Int64) ?? 0)
        let formatted = AppleCatalogService.formatChineseDate(millis: pubTime)
        let company = ((alb["company"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let desc = ((alb["description"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let isHiRes = tracks.contains { $0.traits?.contains("hi-res") == true }
        let isLossless = isHiRes || tracks.contains { $0.traits?.contains("lossless") == true }

        return AlbumProfile(
            id: resolvedId,
            backend: "netease",
            title: (alb["name"] as? String) ?? (titleHint.isEmpty ? "网易云专辑" : titleHint),
            artist: artistName,
            artistId: artistId,
            artworkUrl: art,
            genre: nil, // 区分发行类型（subType/type 如「录音室版」）与音乐流派，真实流派由后台轻量元数据补齐
            releaseYear: formatted.year,
            releaseDate: formatted.date,
            recordLabel: company.isEmpty ? nil : company,
            copyright: company.isEmpty ? nil : "℗ \(formatted.year ?? "") \(company)",
            editorialNotes: desc.isEmpty ? nil : desc,
            isLossless: isLossless,
            isHiRes: isHiRes,
            trackCount: max((alb["size"] as? Int) ?? 0, tracks.count),
            tracks: tracks
        )
    }

    /// 读取网易云「我喜欢的音乐」歌曲 ID 列表（登录失效时抛错而非静默返回空数组）
    func fetchUserLikedSongIds(uid: Int) async throws -> [String] {
        let cookie = try checkedCookie(uid: uid)
        guard Self.hasMusicU(cookie), uid > 0 else {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "请先登录网易云音乐账号"])
        }
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        let json = try await fetchJSON(
            "https://music.163.com/api/song/like/get?uid=\(uid)&timestamp=\(ts)",
            method: "POST",
            form: [("uid", "\(uid)")],
            cookie: cookie,
            timeout: 10
        )
        let code = (json["code"] as? Int) ?? 200
        if code == 301 || code == 401 {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "网易云登录态已过期，请重新登录"])
        }
        guard let rawIds = json["ids"] as? [Any] else {
            throw NSError(domain: "GlowMusic", code: 502, userInfo: [NSLocalizedDescriptionKey: "网易云喜欢列表返回缺少 ids 字段"])
        }
        return rawIds.map { "\($0)" }.filter { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    /// 通过「我喜欢的音乐」歌单详情接口实时拉取全量 trackIds（无 /api/song/like/get 缓存延迟）
    func fetchLikedPlaylistTrackIds(playlistId: String, uid: Int) async throws -> [String] {
        let cookie = try checkedCookie(uid: uid)
        let pid = playlistId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.hasMusicU(cookie), !pid.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "请先登录网易云音乐账号"])
        }
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        let json = try await fetchJSON(
            "https://music.163.com/api/v6/playlist/detail?id=\(pid)&n=1000&s=0&timestamp=\(ts)",
            cookie: cookie,
            timeout: 12
        )
        let code = (json["code"] as? Int) ?? 200
        if code == 301 || code == 401 {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "网易云登录态已过期，请重新登录"])
        }
        guard let pl = json["playlist"] as? [String: Any],
              let trackIds = pl["trackIds"] as? [[String: Any]] else {
            throw NSError(domain: "GlowMusic", code: 502, userInfo: [NSLocalizedDescriptionKey: "网易云喜欢歌单未返回曲目列表"])
        }
        let ids: [String] = trackIds.compactMap { item in
            guard let idVal = item["id"] else { return nil }
            let s = "\(idVal)"
            return s.allSatisfy(\.isNumber) && !s.isEmpty ? s : nil
        }
        guard ids.count == trackIds.count, (pl["trackCount"] as? Int ?? ids.count) <= ids.count else {
            throw URLError(.cannotParseResponse)
        }
        return ids
    }

    /// 读取网易云「我喜欢的音乐」完整曲目（优先走实时歌单 detail 避免旧缓存，严格按原序重排，并明确报告分片完整度）
    func fetchUserLikedTracks(
        uid: Int,
        likedPlaylistId: String? = nil,
        maxCount: Int = 5000
    ) async throws -> (orderedIds: [String], tracks: [TrackItem], isComplete: Bool, isCapped: Bool) {
        let cookie = try checkedCookie(uid: uid)
        var ids: [String] = []
        if let pid = likedPlaylistId, !pid.isEmpty,
           let liveIds = try? await fetchLikedPlaylistTrackIds(playlistId: pid, uid: uid) {
            ids = liveIds
        } else {
            ids = try await fetchUserLikedSongIds(uid: uid)
        }
        try Task.checkCancellation()
        guard !ids.isEmpty else { return ([], [], true, false) }
        let truncated = ids.count > maxCount
        let targetIds = truncated ? Array(ids.prefix(maxCount)) : ids
        let batch = await fetchSongsDetailBatch(ids: targetIds, cookie: cookie)
        var byId: [String: TrackItem] = [:]
        byId.reserveCapacity(batch.tracks.count)
        for t in batch.tracks { byId[t.rawId] = t }
        let orderedTracks = targetIds.compactMap { byId[$0] }
        // 若存在详情分片失败或超过单次上限，标记非完整，防止缺失条目被误当成“完整快照”
        try Task.checkCancellation()
        let clean = batch.failedChunks == 0 && orderedTracks.count == targetIds.count
        return (ids, orderedTracks, clean && !truncated, clean && truncated)
    }

    /// 读取网易云用户自建与收藏歌单（拆分出系统「我喜欢的音乐」specialType == 5）
    func fetchUserPlaylists(uid: Int) async throws -> (likedPlaylistId: String?, created: [CatalogCard], collected: [CatalogCard]) {
        let cookie = try checkedCookie(uid: uid)
        guard Self.hasMusicU(cookie), uid > 0 else {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "请先登录网易云音乐账号"])
        }
        let json = try await fetchJSON(
            "https://music.163.com/api/user/playlist?uid=\(uid)&limit=100&offset=0",
            cookie: cookie,
            timeout: 10
        )
        let code = (json["code"] as? Int) ?? 200
        if code == 301 || code == 401 {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "网易云登录态已过期"])
        }
        let list = (json["playlist"] as? [[String: Any]]) ?? []
        var likedPlId: String?
        var created: [CatalogCard] = []
        var collected: [CatalogCard] = []

        for item in list {
            guard let idVal = item["id"] else { continue }
            let pid = "\(idVal)"
            let specialType = (item["specialType"] as? Int) ?? 0
            let creator = item["creator"] as? [String: Any]
            let creatorUid = (creator?["userId"] as? Int) ?? 0
            let creatorNick = (creator?["nickname"] as? String) ?? "网易云歌单"
            let trackCount = (item["trackCount"] as? Int) ?? 0
            let name = ((item["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if specialType == 5 && creatorUid == uid {
                likedPlId = pid
                continue
            }
            guard !name.isEmpty else { continue }
            let card = CatalogCard(
                id: pid,
                kind: "ne-playlist",
                backend: "netease",
                title: name,
                subtitle: creatorUid == uid ? "\(trackCount) 首 · 自建歌单" : "by \(creatorNick) · \(trackCount) 首",
                description: item["description"] as? String,
                badge: creatorUid == uid ? "自建" : "收藏",
                artworkUrl: Self.upgradeCover((item["coverImgUrl"] as? String) ?? "", dim: 480),
                trackCount: trackCount,
                appleMusicUrl: nil
            )
            if creatorUid == uid {
                created.append(card)
            } else {
                collected.append(card)
            }
        }
        return (likedPlId, created, collected)
    }

    /// 向网易云同步单曲红心（like = true 添加，false 取消）：
    /// 优先直接操作「我喜欢的音乐」歌单 `/api/playlist/tracks` 保证实时落盘，再同步 `/api/radio/like` 红心状态
    func setSongFavorite(songId: String, like: Bool, uid: Int, likedPlaylistId: String? = nil) async throws -> Bool {
        let cookie = try checkedCookie(uid: uid)
        guard Self.hasMusicU(cookie), uid > 0 else {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "请先登录网易云账号"])
        }
        let sid = songId.replacingOccurrences(of: #"^(?:ne-song:|ne:|netease:)"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty, sid.allSatisfy(\.isNumber) else {
            throw NSError(domain: "GlowMusic", code: 400, userInfo: [NSLocalizedDescriptionKey: "无效的网易云歌曲 ID"])
        }

        // 确保拿到「我喜欢的音乐」歌单 ID
        var resolvedPid = (likedPlaylistId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedPid.isEmpty {
            resolvedPid = (try? await fetchUserPlaylists(uid: uid).likedPlaylistId) ?? ""
        }

        try Task.checkCancellation()
        let csrf = Self.extractCsrfToken(from: cookie)
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        var playlistOpSucceeded = false
        var lastErrorMsg: String?

        // 1) 首选 /api/playlist/tracks 直接写入或移除「我喜欢的音乐」歌单（实时生效，无延迟）
        if !resolvedPid.isEmpty {
            var plUrl = "https://music.163.com/api/playlist/tracks?timestamp=\(ts)"
            if !csrf.isEmpty { plUrl += "&csrf_token=\(csrf)" }
            if let plJson = try? await fetchJSON(
                plUrl,
                method: "POST",
                form: [
                    ("op", like ? "add" : "del"),
                    ("pid", resolvedPid),
                    ("trackIds", "[\(sid)]"),
                    ("tracks", "[\(sid)]"),
                ],
                cookie: cookie,
                timeout: 10
            ) {
                let code = (plJson["code"] as? Int) ?? 0
                if code == 301 || code == 401 {
                    throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "网易云登录态失效，请重新登录"])
                }
                // 200 表示成功；502 在 add 时表示“歌曲已存在歌单内”
                if code == 200 || (like && code == 502) {
                    playlistOpSucceeded = true
                } else {
                    lastErrorMsg = (plJson["message"] as? String) ?? (plJson["msg"] as? String) ?? "歌单写入失败 (code \(code))"
                }
            }
        }

        // 2) 同步调用 /api/radio/like
        var radioUrl = "https://music.163.com/api/radio/like?alg=itembased&trackId=\(sid)&like=\(like ? "true" : "false")&time=25&timestamp=\(ts)"
        if !csrf.isEmpty { radioUrl += "&csrf_token=\(csrf)" }
        var radioSucceeded = false
        try Task.checkCancellation()
        if let json = try? await fetchJSON(
            radioUrl,
            method: "POST",
            form: [
                ("trackId", sid),
                ("like", like ? "true" : "false"),
                ("alg", "itembased"),
                ("time", "25"),
            ],
            cookie: cookie,
            timeout: 10
        ) {
            let code = (json["code"] as? Int) ?? 0
            if code == 301 || code == 401 {
                throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "网易云登录态失效，请重新登录"])
            }
            if code == 200 {
                radioSucceeded = true
            } else if lastErrorMsg == nil {
                lastErrorMsg = (json["message"] as? String) ?? (json["msg"] as? String) ?? "网易云同步喜欢失败 (code \(code))"
            }
        }

        guard playlistOpSucceeded || radioSucceeded else {
            throw NSError(domain: "GlowMusic", code: 500, userInfo: [NSLocalizedDescriptionKey: lastErrorMsg ?? "网易云同步喜欢未生效"])
        }

        // 3) 通过实时歌单 detail 回查确认（若未落盘则明确报错，避免伪造本地数量）
        if !resolvedPid.isEmpty, let liveIds = try? await fetchLikedPlaylistTrackIds(playlistId: resolvedPid, uid: uid) {
            let present = liveIds.contains(sid)
            if present != like {
                throw NSError(domain: "GlowMusic", code: 502, userInfo: [NSLocalizedDescriptionKey: "网易云接口未落盘，请重新扫码登录网易云后再试"])
            }
            return true
        }
        return true
    }

    private static func extractCsrfToken(from cookie: String) -> String {
        for seg in cookie.split(separator: ";") {
            let trimmed = seg.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("__csrf="),
               let eq = trimmed.firstIndex(of: "=") {
                return String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return ""
    }

    // MARK: - Audio Stream Resolver

    struct DirectStream {
        var url: URL
        var ext: String
        var qualityLabel: String
        var bitrateKbps: Int
        var isTrial: Bool
        var headers: [String: String]
        var backupUrls: [URL] = []
    }

    func resolveStream(rawSongId: String, quality: NetEaseQuality) async -> DirectStream? {
        let sid = rawSongId.replacingOccurrences(of: #"^(?:ne-song:|ne:)"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty, sid.allSatisfy(\.isNumber) else { return nil }
        let cookie = savedCookie()

        let levels: [String]
        switch quality {
        case .hires: levels = ["hires", "lossless", "exhigh", "standard"]
        case .lossless: levels = ["lossless", "exhigh", "standard"]
        case .exhigh: levels = ["exhigh", "standard"]
        case .standard: levels = ["standard"]
        }

        for level in levels {
            let encodeType = (level == "lossless" || level == "hires") ? "flac" : "mp3"
            for endpoint in [
                "https://interface3.music.163.com/api/song/enhance/player/url/v1",
                "https://music.163.com/api/song/enhance/player/url/v1",
            ] {
                guard let json = try? await fetchJSON(
                    endpoint,
                    method: "POST",
                    form: [("ids", "[\(sid)]"), ("level", level), ("encodeType", encodeType)],
                    cookie: cookie,
                    timeout: 8
                ),
                let dataArr = json["data"] as? [[String: Any]],
                let first = dataArr.first else { continue }
                guard let rawUrl = first["url"] as? String, rawUrl.hasPrefix("http") else {
                    // 首选接口已返回明确无该档位 URL，直接降级下一音质，不再对备用域名发重复请求
                    break
                }

                let httpsStr = rawUrl.replacingOccurrences(of: "http://", with: "https://", options: [.anchored, .caseInsensitive])
                guard let url = URL(string: httpsStr) else { continue }

                let br = (first["br"] as? Int) ?? Int((first["br"] as? Double) ?? 128000)
                let ext = ((first["type"] as? String)?.lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? encodeType
                let isTrial = (first["freeTrialInfo"] != nil && !(first["freeTrialInfo"] is NSNull))
                let baseLabel: String
                if ext == "flac" {
                    baseLabel = (level == "hires") ? "Hi-Res FLAC" : "无损 FLAC"
                } else if br >= 300_000 {
                    baseLabel = "极高 320k"
                } else {
                    baseLabel = "标准音频"
                }
                let cookieHeader = cookie.isEmpty ? Self.baseCookie : "\(Self.baseCookie); \(cookie)"
                return DirectStream(
                    url: url,
                    ext: ext,
                    qualityLabel: isTrial ? "\(baseLabel) (试听)" : baseLabel,
                    bitrateKbps: Int(round(Double(br) / 1000.0)),
                    isTrial: isTrial,
                    headers: [
                        "User-Agent": Self.defaultUA,
                        "Referer": Self.referer,
                        "Cookie": cookieHeader,
                    ]
                )
            }
        }
        return nil
    }

    // MARK: - Private HTTP & Parsing Helpers

    private func fetchJSON(
        _ urlString: String,
        method: String = "GET",
        form: [(String, String)]? = nil,
        cookie: String = "",
        timeout: TimeInterval = 10
    ) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
        req.setValue(Self.referer, forHTTPHeaderField: "Referer")
        req.setValue("https://music.163.com", forHTTPHeaderField: "Origin")
        req.setValue(cookie.isEmpty ? Self.baseCookie : "\(Self.baseCookie); \(cookie)", forHTTPHeaderField: "Cookie")
        if let form {
            req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            let encoded = form.map { k, v in
                let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
                let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
                return "\(ek)=\(ev)"
            }.joined(separator: "&")
            req.httpBody = Data(encoded.utf8)
        }
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, [301, 401].contains(http.statusCode),
           urlString.contains("/api/nuser/account/get") {
            return ["code": http.statusCode]
        }
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.badServerResponse)
        }
        return obj
    }

    private static func upgradeCover(_ raw: String, dim: Int) -> String {
        let u = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty, !u.contains(placeholderPicId) else { return "" }
        let https: String
        if u.hasPrefix("http://") { https = "https://" + u.dropFirst(7) }
        else if u.hasPrefix("//") { https = "https:" + u }
        else if u.hasPrefix("https://") { https = u }
        else { return "" }
        return https.contains("?") ? https : "\(https)?param=\(dim)y\(dim)"
    }

    private static func formatPlayCount(_ val: Any?) -> String {
        let num = (val as? Double) ?? Double((val as? Int64) ?? Int64((val as? Int) ?? 0))
        if num >= 100_000_000 { return String(format: "%.1f亿次播放", num / 100_000_000) }
        if num >= 10_000 { return String(format: "%.1f万次播放", num / 10_000) }
        if num > 0 { return "\(Int(num))次播放" }
        return "网易云精选"
    }

    private static func parseSong(_ v: [String: Any], fallbackArt: String = "") -> TrackItem? {
        guard let idVal = v["id"] else { return nil }
        let rawId = "\(idVal)"
        guard rawId.allSatisfy(\.isNumber), !rawId.isEmpty else { return nil }
        let name = ((v["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }

        let artistsArr = (v["ar"] as? [[String: Any]]) ?? (v["artists"] as? [[String: Any]]) ?? []
        let artist = artistsArr.compactMap { ($0["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
        let primaryArtistId: String? = artistsArr.first.flatMap { a in
            guard let idVal = a["id"] else { return nil }
            let s = "\(idVal)"
            return (s != "0" && !s.isEmpty) ? s : nil
        }
        let al = (v["al"] as? [String: Any]) ?? (v["album"] as? [String: Any]) ?? [:]
        let album = ((al["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let albumId: String? = al["id"].flatMap { val in
            let s = "\(val)"
            return (s != "0" && !s.isEmpty) ? s : nil
        }
        let discNumber: Int? = {
            if let cdInt = v["cd"] as? Int, cdInt > 0 { return cdInt }
            if let cdStr = v["cd"] as? String, let parsed = Int(cdStr.trimmingCharacters(in: .whitespacesAndNewlines)), parsed > 0 {
                return parsed
            }
            return nil
        }()
        let trackNumber: Int? = (v["no"] as? Int).flatMap { $0 > 0 ? $0 : nil }
        let art = [
            upgradeCover((al["picUrl"] as? String) ?? "", dim: 480),
            upgradeCover((al["blurPicUrl"] as? String) ?? "", dim: 480),
            upgradeCover((v["picUrl"] as? String) ?? "", dim: 480),
            upgradeCover(fallbackArt, dim: 480),
        ].first { !$0.isEmpty } ?? ""

        let rawDur = (v["dt"] as? Double) ?? Double((v["dt"] as? Int) ?? (v["duration"] as? Int) ?? 0)
        let durSec = rawDur > 1000 ? round(rawDur / 1000.0) : round(rawDur)

        var traits: [String] = []
        if v["hr"] != nil && !(v["hr"] is NSNull) { traits.append("hi-res") }
        else if v["sq"] != nil && !(v["sq"] is NSNull) { traits.append("lossless") }
        if ((v["fee"] as? Int) ?? 0) == 1 { traits.append("vip") }

        return TrackItem(
            id: "ne:\(rawId)",
            rawId: rawId,
            backend: "netease",
            title: name,
            artist: artist.isEmpty ? "未知艺人" : artist,
            album: album,
            durationSec: durSec,
            artworkUrl: art,
            traits: traits,
            artistId: primaryArtistId,
            albumId: albumId,
            discNumber: discNumber,
            trackNumber: trackNumber,
            origin: TrackOrigin(provider: "netease", namespace: "song_id", songID: rawId, storefront: nil)
        )
    }

    private static func parseVipInfo(_ vipJson: [String: Any], fallbackVipType: Int) -> (isVip: Bool, vipLabel: String) {
        let data = (vipJson["data"] as? [String: Any]) ?? vipJson
        let redLvl = max(0, (data["redVipLevel"] as? Int) ?? 0)
        let redplus = ((data["redplus"] as? [String: Any])?["rights"] as? Bool) ?? false
        let assoc = ((data["associator"] as? [String: Any])?["rights"] as? Bool) ?? false
        let pkg = ((data["musicPackage"] as? [String: Any])?["rights"] as? Bool) ?? false
        let assocCode = ((data["associator"] as? [String: Any])?["vipCode"] as? Int) ?? 0
        let isVip = redplus || assoc || pkg || fallbackVipType >= 11
        let baseName: String
        if redplus { baseName = "黑胶 SVIP" }
        else if assoc || fallbackVipType >= 11 || assocCode >= 100 { baseName = "黑胶 VIP" }
        else if pkg || fallbackVipType > 0 { baseName = "音乐包" }
        else { baseName = "普通用户" }
        let label = (redLvl > 0 && isVip) ? "\(baseName) Lv.\(redLvl)" : baseName
        return (isVip, label)
    }

    /// 使用系统 CoreImage 生成高清黑白二维码并输出 base64 dataURL
    nonisolated static func generateQRCodeDataUrl(from text: String) -> String? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let ctx = CIContext()
        guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        let uiImg = UIImage(cgImage: cg)
        guard let png = uiImg.pngData() else { return nil }
        return "data:image/png;base64,\(png.base64EncodedString())"
    }
}
