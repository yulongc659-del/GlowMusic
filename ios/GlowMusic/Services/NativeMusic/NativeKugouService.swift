import CryptoKit
import Foundation

/// 纯 Swift 手机端酷狗概念版（Lite / appid=3116）原生直连服务：
/// 支持酷狗概念版扫码登录、Token/Cookie 绑定、账号与 VIP 状态查询、全站搜歌以及无损/高品音频流直连解析。
actor NativeKugouService {
    static let shared = NativeKugouService()

    private static let liteAppid = 3116
    private static let liteClientver = 11440
    private static let srcAppid = 2919
    private static let liteSalt = "LnT6xpN3khm36zse0QzvmgTZ3waWdRSA"
    private static let webSalt = "NVPh5oo715z5DIWAeQlhMDsWXXQV4hwt"
    private static let liteSignKeySalt = "185672dd44712f60bb1736df5a377e82"
    private static let defaultUA = "Android15-1070-11083-46-0-DiscoveryDRADProtocol-wifi"

    private static let sessionDefaultsKey = "glowmusic.nativeKugouSession.v1"
    private static let sessionKeychainAccount = "kugou.session.v1"
    private static let midDefaultsKey = "glowmusic.nativeKugouMid.v1"
    private static let dfidDefaultsKey = "glowmusic.nativeKugouDfid.v1"

    struct StoredSession: Codable {
        var token: String
        var userid: String
        var nickname: String
        var avatarUrl: String
        var dfid: String
    }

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

    // MARK: - Device Identity & Credential Persistence

    private func deviceMid() -> String {
        if let existing = UserDefaults.standard.string(forKey: Self.midDefaultsKey), !existing.isEmpty {
            return existing
        }
        // 生成稳定的 31 位十进制设备 MID，避免每次请求漂移触发风控
        var digits = String(Int.random(in: 1...9))
        for _ in 0..<30 {
            digits.append(String(Int.random(in: 0...9)))
        }
        UserDefaults.standard.set(digits, forKey: Self.midDefaultsKey)
        return digits
    }

    private func deviceDfid() -> String {
        if let sess = loadSession(), !sess.dfid.isEmpty, sess.dfid != "-" {
            return sess.dfid
        }
        if let existing = UserDefaults.standard.string(forKey: Self.dfidDefaultsKey), !existing.isEmpty {
            return existing
        }
        return "-"
    }

    func loadSession() -> StoredSession? {
        guard let data = credentials.readData(account: Self.sessionKeychainAccount, legacyDefaultsKey: Self.sessionDefaultsKey),
              let decoded = try? JSONDecoder().decode(StoredSession.self, from: data),
              !decoded.token.isEmpty, !decoded.userid.isEmpty else {
            return nil
        }
        return decoded
    }

    private func persistSession(_ sess: StoredSession) {
        if let data = try? JSONEncoder().encode(sess) {
            credentials.writeData(data, account: Self.sessionKeychainAccount, legacyDefaultsKey: Self.sessionDefaultsKey)
        }
        if !sess.dfid.isEmpty && sess.dfid != "-" {
            UserDefaults.standard.set(sess.dfid, forKey: Self.dfidDefaultsKey)
        }
    }

    func clearSession() {
        credentials.delete(account: Self.sessionKeychainAccount, legacyDefaultsKey: Self.sessionDefaultsKey)
    }

    /// 解析手动输入的酷狗概念版凭证（支持 `token=...; userid=...` / `t=...; uid=...` / JSON）
    func saveManualCredentials(_ raw: String) -> StoredSession? {
        let trimmed = raw
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "; ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clearSession()
            return nil
        }

        var token = ""
        var userid = ""
        var nickname = ""
        var avatar = ""
        var dfid = deviceDfid()

        // 支持直接粘贴 JSON 对象（如 KuGouMusicApi 响应）
        if trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let inner = (obj["data"] as? [String: Any]) ?? obj
            token = (inner["token"] as? String) ?? ""
            if let uid = inner["userid"] { userid = "\(uid)" }
            nickname = (inner["nickname"] as? String) ?? (inner["username"] as? String) ?? ""
            avatar = (inner["pic"] as? String) ?? ""
            if let d = inner["dfid"] as? String, !d.isEmpty { dfid = d }
        } else {
            var cleaned = trimmed
            if cleaned.lowercased().hasPrefix("cookie:") {
                cleaned = String(cleaned.dropFirst("cookie:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            for seg in cleaned.split(separator: ";") {
                guard let eq = seg.firstIndex(of: "=") else { continue }
                let k = String(seg[..<eq]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(seg[seg.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                if ["token", "t", "kugou_api_token"].contains(k) && !v.isEmpty {
                    token = v
                } else if ["userid", "uid", "kugou_userid"].contains(k) && !v.isEmpty && v != "0" {
                    userid = v
                } else if k == "dfid" && !v.isEmpty {
                    dfid = v
                } else if ["nickname", "username"].contains(k) && !v.isEmpty {
                    nickname = v
                }
            }
        }

        guard !token.isEmpty, !userid.isEmpty else { return nil }
        let sess = StoredSession(
            token: token,
            userid: userid,
            nickname: nickname.isEmpty ? "酷狗概念版用户 \(userid)" : nickname,
            avatarUrl: Self.upgradeHttps(avatar),
            dfid: dfid
        )
        persistSession(sess)
        return sess
    }

    // MARK: - Kugou Concept QR Login

    func startQRLogin() async throws -> QRStartResponse {
        let ts = Int64(Date().timeIntervalSince1970)
        let mid = deviceMid()
        var params: [String: String] = [
            "dfid": "-",
            "mid": mid,
            "uuid": "-",
            "appid": "1001",
            "clientver": "\(Self.liteClientver)",
            "clienttime": "\(ts)",
            "type": "1",
            "plat": "4",
            "srcappid": "\(Self.srcAppid)",
            "qrcode_txt": "https://h5.kugou.com/apps/loginQRCode/html/index.html?appid=\(Self.liteAppid)&",
        ]
        params["signature"] = Self.signatureWeb(params)

        guard let url = Self.buildURL("https://login-user.kugou.com/v2/qrcode", params: params) else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = json["data"] as? [String: Any],
              let qrcode = d["qrcode"] as? String, !qrcode.isEmpty,
              let img = d["qrcode_img"] as? String, !img.isEmpty else {
            return QRStartResponse(ok: false, error: "酷狗概念版二维码生成失败，请稍后重试")
        }
        let qrUrl = "https://h5.kugou.com/apps/loginQRCode/html/index.html?appid=\(Self.liteAppid)&qrcode=\(qrcode)"
        return QRStartResponse(
            ok: true,
            unikey: qrcode,
            key: qrcode,
            mode: "kugou",
            qrUrl: qrUrl,
            qrDataUrl: img,
            message: "请使用「酷狗概念版」App 扫一扫登录（可保存图片到相册扫码）",
            error: nil
        )
    }

    func pollQRLogin(key: String) async throws -> QRPollResponse {
        let ts = Int64(Date().timeIntervalSince1970)
        let mid = deviceMid()
        var params: [String: String] = [
            "dfid": "-",
            "mid": mid,
            "uuid": "-",
            "plat": "4",
            "appid": "\(Self.liteAppid)",
            "clientver": "\(Self.liteClientver)",
            "clienttime": "\(ts)",
            "srcappid": "\(Self.srcAppid)",
            "qrcode": key,
        ]
        params["signature"] = Self.signatureWeb(params)

        guard let url = Self.buildURL("https://login-user.kugou.com/v2/get_userinfo_qrcode", params: params) else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = json["data"] as? [String: Any] else {
            return QRPollResponse(ok: true, code: 801, message: "等待酷狗概念版扫码…", loggedIn: false, error: nil)
        }

        let status = (d["status"] as? Int) ?? Int("\(d["status"] ?? "1")") ?? 1
        switch status {
        case 0:
            return QRPollResponse(ok: true, code: 800, message: "酷狗二维码已过期，请重新生成", loggedIn: false, error: nil)
        case 1:
            return QRPollResponse(ok: true, code: 801, message: "请使用酷狗概念版 App 扫一扫", loggedIn: false, error: nil)
        case 2:
            return QRPollResponse(ok: true, code: 802, message: "已扫码，请在酷狗概念版点击确认登录", loggedIn: false, error: nil)
        case 4:
            let token = (d["token"] as? String) ?? ""
            let userid = d["userid"].map { "\($0)" } ?? ""
            let nick = (d["nickname"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "酷狗用户 \(userid)"
            let pic = Self.upgradeHttps((d["pic"] as? String) ?? "")
            guard !token.isEmpty, !userid.isEmpty else {
                return QRPollResponse(ok: true, code: 800, message: "授权成功但未返回 token/userid，请重试", loggedIn: false, error: nil)
            }
            let sess = StoredSession(token: token, userid: userid, nickname: nick, avatarUrl: pic, dfid: deviceDfid())
            persistSession(sess)
            return QRPollResponse(ok: true, code: 803, message: "酷狗概念版扫码登录成功！", loggedIn: true, error: nil)
        default:
            return QRPollResponse(ok: true, code: 801, message: "等待酷狗概念版扫码…", loggedIn: false, error: nil)
        }
    }

    // MARK: - Account Status & Concept Daily Free VIP Claim

    func verifyAccount() async -> KugouAccountInfo {
        guard let sess = loadSession() else { return .empty }
        let ts = Int64(Date().timeIntervalSince1970)
        let mid = deviceMid()
        let dfid = deviceDfid()
        var params: [String: String] = [
            "dfid": dfid,
            "mid": mid,
            "uuid": "-",
            "appid": "\(Self.liteAppid)",
            "clientver": "\(Self.liteClientver)",
            "clienttime": "\(ts)",
            "token": sess.token,
            "userid": sess.userid,
            "busi_type": "concept",
        ]
        params["signature"] = Self.signatureAndroid(params)

        var isVip = false
        var vipLabel = "已登录 · 概念版普通账号"
        var msg = "已连接：\(sess.nickname) (UID \(sess.userid))"

        if let url = Self.buildURL("https://kugouvip.kugou.com/v1/get_union_vip", params: params) {
            var req = URLRequest(url: url, timeoutInterval: 8)
            Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
            if let (data, resp) = try? await session.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let d = json["data"] as? [String: Any] {
                let isVipInt = (d["is_vip"] as? Int) ?? 0
                let vipType = (d["vip_type"] as? Int) ?? 0
                let busiList = (d["busi_vip"] as? [[String: Any]]) ?? []
                let activeConcept = busiList.first { (($0["is_vip"] as? Int) ?? 0) == 1 }
                if isVipInt == 1 || vipType > 0 || activeConcept != nil {
                    isVip = true
                    let endTime = (activeConcept?["vip_end_time"] as? String)
                        ?? (d["vip_end_time"] as? String)
                        ?? (d["roam_end_time"] as? String)
                        ?? ""
                    let shortDate = String(endTime.prefix(10))
                    vipLabel = shortDate.isEmpty ? "概念版 VIP 生效中" : "概念版 VIP（至 \(shortDate)）"
                    msg = "已连接：\(sess.nickname) · \(vipLabel)"
                } else {
                    vipLabel = "概念版普通账号"
                    msg = "已连接：\(sess.nickname) (UID \(sess.userid))"
                }
            }
        }

        return KugouAccountInfo(
            loggedIn: true,
            userid: sess.userid,
            nickname: sess.nickname,
            avatarUrl: sess.avatarUrl,
            isVip: isVip,
            vipLabel: vipLabel,
            message: msg
        )
    }

    // MARK: - Home Shelves (Curated Playlists, Official Charts & TOP500)

    func fetchHome() async -> [CatalogShelf] {
        async let playlistsTask = fetchRecommendedPlaylists(limit: 16)
        async let ranksTask = fetchOfficialRankCards(limit: 12)
        async let hotTracksTask = fetchRankSongs(rankId: "8888", limit: 12)

        let (playlists, ranks, hotTracks) = await (playlistsTask, ranksTask, hotTracksTask)
        var shelves: [CatalogShelf] = []

        if !playlists.isEmpty {
            shelves.append(CatalogShelf(
                id: "kg-rec-playlists",
                title: "酷狗音乐 · 为你推荐歌单",
                subtitle: "精选热门歌单 · 手机直连播放",
                layout: "hero",
                items: playlists,
                tracks: nil
            ))
        }

        if !hotTracks.isEmpty {
            shelves.append(CatalogShelf(
                id: "kg-hot-songs",
                title: "酷狗 TOP500 热歌精选",
                subtitle: "实时热歌榜单 · 支持 KRC 逐字歌词",
                layout: "tracks",
                items: nil,
                tracks: hotTracks
            ))
        }

        if !ranks.isEmpty {
            shelves.append(CatalogShelf(
                id: "kg-toplists",
                title: "酷狗官方排行榜",
                subtitle: "TOP500 · 飙升榜 · 内地榜 · 新歌榜",
                layout: "cards",
                items: ranks,
                tracks: nil
            ))
        }

        return shelves
    }

    private func fetchRecommendedPlaylists(limit: Int) async -> [CatalogCard] {
        guard let url = URL(string: "https://m.kugou.com/plist/index&json=true") else { return [] }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        return Array(Self.parseHomePlaylistsPayload(json).prefix(limit))
    }

    private func fetchOfficialRankCards(limit: Int) async -> [CatalogCard] {
        if let json = await requestMobileCdnGateway(
            path: "/api/v3/rank/list",
            extraParams: [
                "plat": "0",
                "showtype": "2",
                "parentid": "0",
                "apiver": "6",
                "area_code": "1",
                "withsong": "0",
                "version": "9108",
            ]
        ) {
            let cards = Self.parseRankListPayload(json)
            if !cards.isEmpty {
                return Array(cards.prefix(limit))
            }
        }
        // 二级兜底：m.kugou.com 官方榜单列表
        if let url = URL(string: "https://m.kugou.com/rank/list&json=true") {
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            if let (data, resp) = try? await session.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return Array(Self.parseRankListPayload(json).prefix(limit))
            }
        }
        return []
    }

    private func fetchRankSongs(rankId: String, limit: Int) async -> [TrackItem] {
        if let json = await requestMobileCdnGateway(
            path: "/api/v3/rank/song",
            extraParams: [
                "ranktype": "1",
                "plat": "0",
                "pagesize": "\(limit)",
                "area_code": "1",
                "page": "1",
                "rankid": rankId,
                "with_res_tag": "0",
                "version": "9108",
            ]
        ),
        let list = (json["data"] as? [String: Any])?["info"] as? [[String: Any]] {
            let parsed = list.compactMap { Self.parseSong($0) }
            if !parsed.isEmpty { return parsed }
        }
        if let url = URL(string: "https://m.kugou.com/rank/info/?rankid=\(rankId)&page=1&json=true") {
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            if let (data, resp) = try? await session.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let list = (json["songs"] as? [String: Any])?["list"] as? [[String: Any]] {
                return list.compactMap { Self.parseSong($0) }
            }
        }
        return []
    }

    func fetchDetail(kind: String, id: String, titleHint: String = "") async throws -> CatalogDetail {
        let cleanId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { throw URLError(.badURL) }

        if kind == "kg-toplist" || kind == "kugou-toplist" {
            let tracks = await fetchRankSongs(rankId: cleanId, limit: 60)
            let art = tracks.first(where: { !$0.artworkUrl.isEmpty })?.artworkUrl ?? ""
            return CatalogDetail(
                id: cleanId,
                kind: "kg-toplist",
                backend: "kugou",
                title: titleHint.isEmpty ? "酷狗官方榜" : titleHint,
                subtitle: "酷狗官方排行榜 · \(tracks.count) 首歌曲",
                description: "",
                artworkUrl: art,
                tracks: tracks
            )
        }

        // kg-playlist: 并发拉取歌单元信息（m.kugou）与完整曲目列表（gateway special/song，含 320/SQ hash）
        async let metaTask: [String: Any]? = {
            guard let url = URL(string: "https://m.kugou.com/plist/list/\(cleanId)?json=true") else { return nil }
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
            guard let (data, resp) = try? await self.session.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return obj
        }()

        async let gwSongsTask = requestMobileCdnGateway(
            path: "/api/v3/special/song",
            extraParams: [
                "specialid": cleanId,
                "page": "1",
                "pagesize": "80",
                "plat": "0",
                "version": "9108",
            ]
        )

        let (metaJson, gwSongsJson) = await (metaTask, gwSongsTask)
        let infoList = ((metaJson?["info"] as? [String: Any])?["list"] as? [String: Any]) ?? [:]
        let rawTitle = Self.stripHtmlTags((infoList["specialname"] as? String) ?? "")
        let title = rawTitle.isEmpty ? (titleHint.isEmpty ? "酷狗歌单" : titleHint) : rawTitle
        let creator = Self.stripHtmlTags((infoList["nickname"] as? String) ?? (infoList["username"] as? String) ?? "")
        let intro = Self.stripHtmlTags((infoList["intro"] as? String) ?? "")
        let cover = Self.upgradeHttps((infoList["imgurl"] as? String) ?? "")

        var rawSongs = ((gwSongsJson?["data"] as? [String: Any])?["info"] as? [[String: Any]]) ?? []
        if rawSongs.isEmpty {
            rawSongs = (((metaJson?["list"] as? [String: Any])?["list"] as? [String: Any])?["info"] as? [[String: Any]]) ?? []
        }
        let tracks = rawSongs.compactMap { Self.parseSong($0, fallbackArt: cover) }
        let finalCover = cover.isEmpty ? (tracks.first(where: { !$0.artworkUrl.isEmpty })?.artworkUrl ?? "") : cover
        let subtitle = creator.isEmpty ? "酷狗精选歌单 · \(tracks.count) 首歌曲" : "by \(creator) · \(tracks.count) 首歌曲"

        return CatalogDetail(
            id: cleanId,
            kind: "kg-playlist",
            backend: "kugou",
            title: title,
            subtitle: subtitle,
            description: intro,
            artworkUrl: finalCover,
            tracks: tracks
        )
    }

    private func requestMobileCdnGateway(path: String, extraParams: [String: String]) async -> [String: Any]? {
        let ts = Int64(Date().timeIntervalSince1970)
        let mid = deviceMid()
        let dfid = deviceDfid()
        var params = extraParams
        params["dfid"] = dfid
        params["mid"] = mid
        params["uuid"] = "-"
        params["appid"] = "\(Self.liteAppid)"
        params["clientver"] = "\(Self.liteClientver)"
        params["clienttime"] = "\(ts)"
        params["signature"] = Self.signatureAndroid(params)

        guard let url = Self.buildURL("https://gateway.kugou.com\(path)", params: params) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
        req.setValue("mobilecdn.kugou.com", forHTTPHeaderField: "x-router")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json
    }

    // MARK: - Search Catalog (Concept Edition: Songs + Playlists)

    func searchCatalog(query: String, limit: Int = 20) async -> CatalogSearchBucket {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return CatalogSearchBucket(songs: [], playlists: [], albums: [], artists: []) }

        async let songsTask = searchSongs(query: q, limit: limit)
        async let playlistsTask = searchPlaylists(query: q, limit: 10)
        let (songs, playlists) = await (songsTask, playlistsTask)
        return CatalogSearchBucket(songs: songs, playlists: playlists, albums: [], artists: [])
    }

    private func searchSongs(query q: String, limit: Int) async -> [TrackItem] {
        let ts = Int64(Date().timeIntervalSince1970)
        let mid = deviceMid()
        let dfid = deviceDfid()
        let sess = loadSession()
        var params: [String: String] = [
            "dfid": dfid,
            "mid": mid,
            "uuid": "-",
            "appid": "\(Self.liteAppid)",
            "clientver": "201",
            "clienttime": "\(ts)",
            "keyword": q,
            "page": "1",
            "pagesize": "\(limit)",
            "platform": "AndroidFilter",
            "iscorrection": "1",
            "privilegefilter": "0",
            "area_code": "1",
            "dopicfull": "1",
        ]
        if let sess {
            params["token"] = sess.token
            params["userid"] = sess.userid
        }
        params["signature"] = Self.signatureAndroid(params)

        guard let url = Self.buildURL("https://gateway.kugou.com/v2/search/song", params: params) else {
            return []
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
        req.setValue("complexsearch.kugou.com", forHTTPHeaderField: "x-router")

        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = json["data"] as? [String: Any],
              let lists = d["lists"] as? [[String: Any]] else {
            return []
        }

        return lists.compactMap { Self.parseSong($0) }
    }

    private func searchPlaylists(query q: String, limit: Int) async -> [CatalogCard] {
        let ts = Int64(Date().timeIntervalSince1970)
        let mid = deviceMid()
        let dfid = deviceDfid()
        let sess = loadSession()
        var params: [String: String] = [
            "dfid": dfid,
            "mid": mid,
            "uuid": "-",
            "appid": "\(Self.liteAppid)",
            "clientver": "\(Self.liteClientver)",
            "clienttime": "\(ts)",
            "keyword": q,
            "page": "1",
            "pagesize": "\(limit)",
            "platform": "AndroidFilter",
            "iscorrection": "1",
            "area_code": "1",
        ]
        if let sess {
            params["token"] = sess.token
            params["userid"] = sess.userid
        }
        params["signature"] = Self.signatureAndroid(params)

        guard let url = Self.buildURL("https://gateway.kugou.com/v1/search/special", params: params) else {
            return []
        }
        var req = URLRequest(url: url, timeoutInterval: 8)
        Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
        req.setValue("complexsearch.kugou.com", forHTTPHeaderField: "x-router")

        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        return Self.parseSearchPlaylistsPayload(json)
    }

    // MARK: - Audio Stream Resolver (v5/url)

    func resolveStream(track: TrackItem, quality: KugouQuality) async -> NativeNeteaseService.DirectStream? {
        let stdHash = track.rawId
            .replacingOccurrences(of: #"^kugou:"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !stdHash.isEmpty else { return nil }

        let hqHash = (track.kugouHqHash ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sqHash = (track.kugouSqHash ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let albumId = Int64(track.kugouAlbumId ?? "") ?? 0
        let audioId = Int64(track.kugouAlbumAudioId ?? "") ?? 0

        var candidates: [(qualityParam: String, hash: String, ext: String, label: String, kbps: Int)] = []
        switch quality {
        case .flac:
            if !sqHash.isEmpty { candidates.append(("flac", sqHash, "flac", "无损 FLAC", 900)) }
            if !hqHash.isEmpty { candidates.append(("320", hqHash, "mp3", "HQ 320k", 320)) }
            candidates.append(("128", stdHash, "mp3", "标准 128k", 128))
        case .mp3_320:
            if !hqHash.isEmpty { candidates.append(("320", hqHash, "mp3", "HQ 320k", 320)) }
            candidates.append(("128", stdHash, "mp3", "标准 128k", 128))
        case .mp3_128:
            candidates.append(("128", stdHash, "mp3", "标准 128k", 128))
        }

        // 1. 优先尝试完整音频（逐档探测可播 CDN + 校验真实音频魔数，自动跳过加密/损坏/403 节点）
        for c in candidates {
            if let stream = await requestV5Url(
                hash: c.hash,
                qualityParam: c.qualityParam,
                albumId: albumId,
                albumAudioId: audioId,
                freePart: false,
                defaultExt: c.ext,
                label: c.label,
                kbps: c.kbps
            ) {
                return stream
            }
        }

        // 2. 若未登录或该曲目需要概念版 VIP，自动降级至 60 秒试听流（标注 isTrial = true）
        return await requestV5Url(
            hash: stdHash,
            qualityParam: "128",
            albumId: albumId,
            albumAudioId: audioId,
            freePart: true,
            defaultExt: "mp3",
            label: "概念版 试听",
            kbps: 128
        )
    }

    private static let playableAudioExtensions: Set<String> = ["mp3", "flac", "m4a", "aac", "wav"]

    /// 极速 16 字节 Range 预检：过滤酷狗偶发返回的 403/HTML 报错页、.kgm/.vpr 加密包或 .ogg 不可播容器，并修正真实容器扩展名
    private func probePlayableAudioURL(_ url: URL, headers: [String: String], fallbackExt: String) async -> (ok: Bool, detectedExt: String) {
        var req = URLRequest(url: url, timeoutInterval: 4.5)
        req.httpMethod = "GET"
        req.setValue("bytes=0-15", forHTTPHeaderField: "Range")
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        guard let (data, resp) = try? await session.data(for: req),
              let http = resp as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              data.count >= 4 else {
            return (false, fallbackExt)
        }
        let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        if ct.contains("text/html") || ct.contains("application/json") || ct.contains("text/plain") || ct.contains("xml") {
            return (false, fallbackExt)
        }

        let b = [UInt8](data.prefix(12))
        // 拒绝酷狗加密格式 KGM (7C D5 32 EB) / VPR (05 28 BC 96)、Ogg (OggS) 以及文本/HTML 报错页
        if b.count >= 4 {
            if b[0] == 0x7C && b[1] == 0xD5 && b[2] == 0x32 && b[3] == 0xEB { return (false, fallbackExt) }
            if b[0] == 0x05 && b[1] == 0x28 && b[2] == 0xBC && b[3] == 0x96 { return (false, fallbackExt) }
            if b[0] == 0x4F && b[1] == 0x67 && b[2] == 0x67 && b[3] == 0x53 { return (false, fallbackExt) } // OggS
            if b[0] == 0x3C || b[0] == 0x7B { return (false, fallbackExt) } // '<' HTML / '{' JSON
            // 识别真实无损 / MP3 / M4A / WAV 容器魔数，修复酷狗 extName 与实际内容不符导致 AVPlayer 报错
            if b[0] == 0x66 && b[1] == 0x4C && b[2] == 0x61 && b[3] == 0x43 { return (true, "flac") } // fLaC
            if b[0] == 0x49 && b[1] == 0x44 && b[2] == 0x33 { return (true, "mp3") } // ID3
            if b[0] == 0xFF && (b[1] & 0xE0) == 0xE0 { return (true, "mp3") } // MPEG sync
            if b.count >= 8 && b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70 { return (true, "m4a") } // ftyp
            if b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 { return (true, "wav") } // RIFF
        }
        return (true, fallbackExt)
    }

    private func requestV5Url(
        hash: String,
        qualityParam: String,
        albumId: Int64,
        albumAudioId: Int64,
        freePart: Bool,
        defaultExt: String,
        label: String,
        kbps: Int
    ) async -> NativeNeteaseService.DirectStream? {
        let ts = Int64(Date().timeIntervalSince1970)
        let mid = deviceMid()
        let dfid = deviceDfid()
        let sess = loadSession()
        let uidStr = sess?.userid ?? "0"

        var params: [String: String] = [
            "dfid": dfid,
            "mid": mid,
            "uuid": "-",
            "appid": "\(Self.liteAppid)",
            "clientver": "\(Self.liteClientver)",
            "clienttime": "\(ts)",
            "album_id": "\(albumId)",
            "area_code": "1",
            "hash": hash,
            "ssa_flag": "is_fromtrack",
            "version": "\(Self.liteClientver)",
            "page_id": "967177915",
            "quality": qualityParam,
            "album_audio_id": "\(albumAudioId)",
            "behavior": "play",
            "pid": "411",
            "cmd": "26",
            "pidversion": "3001",
            "IsFreePart": freePart ? "1" : "0",
            "ppage_id": "356753938,823673182,967485191",
            "cdnBackup": "1",
            "module": "",
        ]
        if let sess {
            params["token"] = sess.token
            params["userid"] = sess.userid
        }
        params["key"] = Self.signKey(hash: hash, mid: mid, userid: uidStr)
        params["signature"] = Self.signatureAndroid(params)

        guard let url = Self.buildURL("https://gateway.kugou.com/v5/url", params: params) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 10)
        Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
        req.setValue("trackercdn.kugou.com", forHTTPHeaderField: "x-router")

        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        // 合并 url 与 backupUrl（修复 url 为空数组 [] 时 `??` 漏掉 backupUrl 的问题）
        let primaryUrls = (json["url"] as? [String]) ?? []
        let backupUrls = (json["backupUrl"] as? [String]) ?? []
        var seen = Set<String>()
        let candidateUrls = (primaryUrls + backupUrls)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !candidateUrls.isEmpty else { return nil }

        let reportedExt = ((json["extName"] as? String)?.lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? defaultExt
        if !Self.playableAudioExtensions.contains(reportedExt) {
            // 酷狗偶发返回 .ogg / .kgm / .vpr / .ape 等 iOS AVPlayer 不支持格式，跳过让上层降档
            return nil
        }

        let headers = ["User-Agent": Self.defaultUA]
        var verifiedURL: URL?
        var verifiedExt = reportedExt

        for raw in candidateUrls {
            let lower = raw.lowercased()
            if lower.contains(".kgm") || lower.contains(".vpr") || lower.contains(".ogg") || lower.contains(".ape") {
                continue
            }
            guard let u = URL(string: raw) else { continue }
            let probe = await probePlayableAudioURL(u, headers: headers, fallbackExt: reportedExt)
            if probe.ok {
                verifiedURL = u
                verifiedExt = probe.detectedExt
                break
            }
        }
        guard let streamURL = verifiedURL else { return nil }

        let isTrialResult = freePart || (json["hash_offset"] != nil && ((json["priv_status"] as? Int) == 0))
        return NativeNeteaseService.DirectStream(
            url: streamURL,
            ext: verifiedExt,
            qualityLabel: isTrialResult ? "概念版 试听" : "酷狗 \(label)",
            bitrateKbps: kbps,
            isTrial: isTrialResult,
            headers: headers
        )
    }

    // MARK: - Helpers & Signing

    private static func md5Hex(_ input: String) -> String {
        let digest = Insecure.MD5.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func signatureAndroid(_ params: [String: String], body: String = "") -> String {
        let joined = params.keys.sorted().map { "\($0)=\(params[$0] ?? "")" }.joined()
        return md5Hex("\(liteSalt)\(joined)\(body)\(liteSalt)")
    }

    private static func signatureWeb(_ params: [String: String], body: String = "") -> String {
        let joined = params.keys.sorted().map { "\($0)=\(params[$0] ?? "")" }.joined()
        return md5Hex("\(webSalt)\(joined)\(body)\(webSalt)")
    }

    private static func signKey(hash: String, mid: String, userid: String) -> String {
        md5Hex("\(hash)\(liteSignKeySalt)\(liteAppid)\(mid)\(userid)")
    }

    private static func applyAndroidHeaders(_ req: inout URLRequest, dfid: String, mid: String, ts: Int64) {
        req.setValue(defaultUA, forHTTPHeaderField: "User-Agent")
        req.setValue(dfid, forHTTPHeaderField: "dfid")
        req.setValue(mid, forHTTPHeaderField: "mid")
        req.setValue("\(ts)", forHTTPHeaderField: "clienttime")
        req.setValue("1", forHTTPHeaderField: "kg-rc")
        req.setValue("5d816a0", forHTTPHeaderField: "kg-thash")
        req.setValue("1", forHTTPHeaderField: "kg-rec")
        req.setValue("B9EDA08A64250DEFFBCADDEE00F8F25F", forHTTPHeaderField: "kg-rf")
    }

    private static func buildURL(_ base: String, params: [String: String]) -> URL? {
        var comp = URLComponents(string: base)
        comp?.queryItems = params.keys.sorted().map { URLQueryItem(name: $0, value: params[$0]) }
        return comp?.url
    }

    private static func upgradeHttps(_ raw: String) -> String {
        let u = raw
            .replacingOccurrences(of: "{size}", with: "480")
            .replacingOccurrences(of: "/custom/150/", with: "/custom/400/")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty else { return "" }
        if u.hasPrefix("http://") { return "https://" + u.dropFirst(7) }
        if u.hasPrefix("//") { return "https:" + u }
        return u
    }

    private static func stripHtmlTags(_ s: String) -> String {
        NativeLyricsCrypto.decodeEntities(
            s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        ).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parseHomePlaylistsPayload(_ json: [String: Any]) -> [CatalogCard] {
        let info = (((json["plist"] as? [String: Any])?["list"] as? [String: Any])?["info"] as? [[String: Any]])
            ?? ((json["data"] as? [String: Any])?["info"] as? [[String: Any]])
            ?? []
        var seen = Set<String>()
        return info.compactMap { item -> CatalogCard? in
            guard let idVal = item["specialid"] else { return nil }
            let id = "\(idVal)".trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id != "0", seen.insert(id).inserted else { return nil }
            let title = stripHtmlTags((item["specialname"] as? String) ?? "")
            guard !title.isEmpty else { return nil }
            let nick = stripHtmlTags((item["nickname"] as? String) ?? (item["username"] as? String) ?? "")
            let intro = stripHtmlTags((item["intro"] as? String) ?? "")
            let songCount = (item["songcount"] as? Int) ?? (item["song_count"] as? Int) ?? Int("\(item["songcount"] ?? "")")
            let playCount = (item["playcount"] as? Int64) ?? Int64("\(item["playcount"] ?? "")") ?? 0
            let subtitle: String
            if !nick.isEmpty {
                subtitle = "by \(nick)"
            } else if playCount >= 10_000 {
                let wan = Double(playCount) / 10_000.0
                subtitle = String(format: "%.1f 万播放 · 酷狗歌单", wan)
            } else if !intro.isEmpty {
                subtitle = intro
            } else {
                subtitle = "酷狗精选歌单"
            }
            let art = upgradeHttps((item["imgurl"] as? String) ?? (item["img"] as? String) ?? "")
            return CatalogCard(
                id: id,
                kind: "kg-playlist",
                backend: "kugou",
                title: title,
                subtitle: subtitle,
                description: intro.isEmpty ? nil : intro,
                badge: "酷狗歌单",
                artworkUrl: art,
                trackCount: songCount,
                appleMusicUrl: nil
            )
        }
    }

    static func parseSearchPlaylistsPayload(_ json: [String: Any]) -> [CatalogCard] {
        let lists = ((json["data"] as? [String: Any])?["lists"] as? [[String: Any]])
            ?? ((json["data"] as? [String: Any])?["info"] as? [[String: Any]])
            ?? []
        var seen = Set<String>()
        return lists.compactMap { item -> CatalogCard? in
            guard let idVal = item["specialid"] else { return nil }
            let id = "\(idVal)".trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id != "0", seen.insert(id).inserted else { return nil }
            let title = stripHtmlTags((item["specialname"] as? String) ?? "")
            guard !title.isEmpty else { return nil }
            let nick = stripHtmlTags((item["nickname"] as? String) ?? (item["username"] as? String) ?? "")
            let songCount = (item["song_count"] as? Int) ?? (item["songcount"] as? Int) ?? Int("\(item["song_count"] ?? "")")
            let subtitle = nick.isEmpty ? "酷狗歌单" : "by \(nick)"
            let art = upgradeHttps((item["imgurl"] as? String) ?? (item["img"] as? String) ?? "")
            return CatalogCard(
                id: id,
                kind: "kg-playlist",
                backend: "kugou",
                title: title,
                subtitle: subtitle,
                description: nil,
                badge: "酷狗歌单",
                artworkUrl: art,
                trackCount: songCount,
                appleMusicUrl: nil
            )
        }
    }

    static func parseRankListPayload(_ json: [String: Any]) -> [CatalogCard] {
        let list = ((json["data"] as? [String: Any])?["info"] as? [[String: Any]])
            ?? ((json["rank"] as? [String: Any])?["list"] as? [[String: Any]])
            ?? []
        var seen = Set<String>()
        return list.compactMap { item -> CatalogCard? in
            guard let idVal = item["rankid"] else { return nil }
            let id = "\(idVal)".trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id != "0", seen.insert(id).inserted else { return nil }
            let rawName = stripHtmlTags((item["rankname"] as? String) ?? "")
            guard !rawName.isEmpty else { return nil }
            let title = rawName.hasPrefix("酷狗") ? rawName : "酷狗 \(rawName)"
            let freq = stripHtmlTags((item["update_frequency"] as? String) ?? "")
            let art = upgradeHttps(
                (item["imgurl"] as? String)
                    ?? (item["banner_9"] as? String)
                    ?? (item["album_img_9"] as? String)
                    ?? ""
            )
            return CatalogCard(
                id: id,
                kind: "kg-toplist",
                backend: "kugou",
                title: title,
                subtitle: freq.isEmpty ? "酷狗官方榜" : "酷狗官方 · \(freq)更新",
                description: nil,
                badge: "酷狗榜",
                artworkUrl: art,
                trackCount: nil,
                appleMusicUrl: nil
            )
        }
    }

    static func parseSong(_ v: [String: Any], fallbackArt: String = "") -> TrackItem? {
        let hash = ((v["FileHash"] as? String) ?? (v["hash"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !hash.isEmpty else { return nil }

        let filename = stripHtmlTags((v["filename"] as? String) ?? "")
        var title = stripHtmlTags((v["SongName"] as? String) ?? (v["OriSongName"] as? String) ?? (v["songname"] as? String) ?? "")
        var artist = stripHtmlTags((v["SingerName"] as? String) ?? "").replacingOccurrences(of: "、", with: " / ")

        if artist.isEmpty, let authors = v["authors"] as? [[String: Any]] {
            artist = authors.compactMap {
                let n = stripHtmlTags(($0["author_name"] as? String) ?? ($0["name"] as? String) ?? "")
                return n.isEmpty ? nil : n
            }.joined(separator: " / ")
        }
        if (title.isEmpty || artist.isEmpty), let sep = filename.range(of: " - ") {
            let left = String(filename[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(filename[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if artist.isEmpty { artist = left.replacingOccurrences(of: "、", with: " / ") }
            if title.isEmpty { title = right }
        }
        if title.isEmpty { title = filename }
        guard !title.isEmpty else { return nil }

        let album = stripHtmlTags((v["AlbumName"] as? String) ?? (v["remark"] as? String) ?? "")
        let durSec = Double(
            (v["Duration"] as? Int)
                ?? (v["duration"] as? Int)
                ?? Int("\(v["Duration"] ?? v["duration"] ?? "0")")
                ?? 0
        )
        let transParam = v["trans_param"] as? [String: Any]
        let rawImg = (v["Image"] as? String)
            ?? (v["album_sizable_cover"] as? String)
            ?? (transParam?["union_cover"] as? String)
            ?? fallbackArt
        let img = upgradeHttps(rawImg)

        let hqHash = ((v["HQFileHash"] as? String) ?? (v["320hash"] as? String) ?? (v["hash_high"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let sqHash = ((v["SQFileHash"] as? String) ?? (v["sqhash"] as? String) ?? (v["hash_super"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let albumId = (v["AlbumID"] ?? v["album_id"]).map { "\($0)" }
        let mixSongId = (v["MixSongID"] ?? v["album_audio_id"] ?? v["Audioid"] ?? v["audio_id"]).map { "\($0)" }

        var traits: [String] = []
        if !sqHash.isEmpty { traits.append("lossless") }
        let priv = (v["Privilege"] as? Int) ?? (v["privilege"] as? Int) ?? (v["AlbumPrivilege"] as? Int) ?? 0
        if priv >= 8 { traits.append("vip") }

        return TrackItem(
            id: "kugou:\(hash)",
            rawId: hash,
            backend: "kugou",
            title: title,
            artist: artist.isEmpty ? "未知艺人" : artist,
            album: album,
            durationSec: durSec,
            artworkUrl: img,
            traits: traits,
            kugouHqHash: hqHash.isEmpty ? nil : hqHash,
            kugouSqHash: sqHash.isEmpty ? nil : sqHash,
            kugouAlbumId: albumId,
            kugouAlbumAudioId: mixSongId
        )
    }
}
