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

    init(credentials: KeychainCredentialStore = .shared) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 16
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
        self.credentials = credentials
    }

    // MARK: - Cookie Persistence & Normalization

    func savedCookie() -> String {
        credentials.readString(account: Self.cookieKeychainAccount, legacyDefaultsKey: Self.cookieDefaultsKey)
    }

    func saveCookie(_ raw: String) -> String {
        let norm = Self.normalizeCookie(raw)
        if norm.isEmpty {
            credentials.delete(account: Self.cookieKeychainAccount, legacyDefaultsKey: Self.cookieDefaultsKey)
        } else {
            credentials.writeString(norm, account: Self.cookieKeychainAccount, legacyDefaultsKey: Self.cookieDefaultsKey)
        }
        return norm
    }

    func clearCookie() {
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

    func pollQRLogin(key: String) async throws -> QRPollResponse {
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
            _ = saveCookie(norm)
            return QRPollResponse(ok: true, code: code, message: message, loggedIn: true, error: nil)
        }
        return QRPollResponse(ok: true, code: code, message: message, loggedIn: false, error: nil)
    }

    func verifyAccount(rawCookie: String? = nil) async -> NetEaseAccountInfo {
        let norm = Self.normalizeCookie(rawCookie ?? savedCookie())
        guard Self.hasMusicU(norm) else {
            return .empty
        }
        async let acctTask = try? fetchJSON("https://music.163.com/api/nuser/account/get", cookie: norm, timeout: 8)
        async let vipTask = try? fetchJSON("https://music.163.com/api/music-vip-membership/front/vip/info", cookie: norm, timeout: 8)
        let acctJson = await acctTask
        let vipJson = await vipTask

        guard let json = acctJson else {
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
        guard uid > 0 else {
            return NetEaseAccountInfo(
                loggedIn: false, uid: 0, nickname: "", avatarUrl: "",
                isVip: false, vipLabel: "", message: "Cookie 已过期或无效，请重新扫码登录或粘贴最新 MUSIC_U"
            )
        }
        let nickname = (profile?["nickname"] as? String) ?? (account?["userName"] as? String) ?? "网易云用户"
        let avatarUrl = Self.upgradeCover((profile?["avatarUrl"] as? String) ?? "", dim: 160)
        let vipType = (profile?["vipType"] as? Int) ?? (account?["vipType"] as? Int) ?? 0
        let vip = Self.parseVipInfo(vipJson ?? [:], fallbackVipType: vipType)
        return NetEaseAccountInfo(
            loggedIn: true,
            uid: uid,
            nickname: nickname,
            avatarUrl: avatarUrl,
            isVip: vip.isVip,
            vipLabel: vip.vipLabel,
            message: "已登录：\(nickname) · \(vip.vipLabel) (UID \(uid))"
        )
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
            let hydrated = await fetchSongsDetailBatch(ids: missing, cookie: cookie)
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

    private func fetchSongsDetailBatch(ids: [String], cookie: String) async -> [TrackItem] {
        var out: [TrackItem] = []
        var idx = 0
        while idx < ids.count {
            let end = min(idx + 120, ids.count)
            let chunk = Array(ids[idx..<end])
            let cParam = "[" + chunk.map { "{\"id\":\($0)}" }.joined(separator: ",") + "]"
            if let json = try? await fetchJSON(
                "https://music.163.com/api/v3/song/detail",
                method: "POST",
                form: [("c", cParam)],
                cookie: cookie
            ),
            let songs = json["songs"] as? [[String: Any]] {
                out.append(contentsOf: songs.compactMap { Self.parseSong($0) })
            }
            idx = end
        }
        return out
    }

    func searchCatalog(query: String) async -> CatalogSearchBucket {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return CatalogSearchBucket(songs: [], playlists: [], albums: [], artists: []) }
        let cookie = savedCookie()

        async let sTask = try? fetchJSON("https://music.163.com/api/cloudsearch/pc", method: "POST", form: [("s", q), ("type", "1"), ("limit", "20"), ("offset", "0")], cookie: cookie)
        async let pTask = try? fetchJSON("https://music.163.com/api/cloudsearch/pc", method: "POST", form: [("s", q), ("type", "1000"), ("limit", "10"), ("offset", "0")], cookie: cookie)
        async let alTask = try? fetchJSON("https://music.163.com/api/cloudsearch/pc", method: "POST", form: [("s", q), ("type", "10"), ("limit", "10"), ("offset", "0")], cookie: cookie)
        async let arTask = try? fetchJSON("https://music.163.com/api/cloudsearch/pc", method: "POST", form: [("s", q), ("type", "100"), ("limit", "8"), ("offset", "0")], cookie: cookie)

        let rSongs = await sTask
        let rPlaylists = await pTask
        let rAlbums = await alTask
        let rArtists = await arTask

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
        return CatalogSearchBucket(songs: songs, playlists: playlists, albums: albums, artists: artists)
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
                let first = dataArr.first,
                let rawUrl = first["url"] as? String,
                rawUrl.hasPrefix("http") else { continue }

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
        let al = (v["al"] as? [String: Any]) ?? (v["album"] as? [String: Any]) ?? [:]
        let album = ((al["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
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
            traits: traits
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
