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
        if let existing = UserDefaults.standard.string(forKey: Self.dfidDefaultsKey),
           !existing.isEmpty, existing != "-" {
            return existing
        }
        return "-"
    }

    /// 酷狗云歌单网关（cloudlist / pubsongs）强制校验真实设备 dfid；若本地尚未注册 dfid，自动向 r_register_dev 申请并持久化
    private func ensureDeviceDfid() async -> String {
        let current = deviceDfid()
        if !current.isEmpty && current != "-" {
            return current
        }
        let ts = Int64(Date().timeIntervalSince1970)
        let mid = deviceMid()
        let bodyDict: [String: Any] = [
            "mid": mid,
            "uuid": "",
            "appid": "\(Self.liteAppid)",
            "userid": loadSession()?.userid ?? "0",
        ]
        guard let rawBody = try? JSONSerialization.data(withJSONObject: bodyDict) else {
            return "-"
        }
        let b64Body = rawBody.base64EncodedString()
        var params: [String: String] = [
            "mid": mid,
            "uuid": "",
            "appid": "1014",
            "p.token": "",
            "platid": "4",
            "clientver": "0",
            "clienttime": "\(ts)",
            "userid": loadSession()?.userid ?? "0",
            "dfid": "-",
        ]
        params["signature"] = Self.signatureWeb(params, body: b64Body)
        guard let url = Self.buildURL("https://userservice.kugou.com/risk/v1/r_register_dev", params: params) else {
            return "-"
        }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(b64Body.utf8)

        if let (data, resp) = try? await session.data(for: req),
           (resp as? HTTPURLResponse)?.statusCode == 200,
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let d = json["data"] as? [String: Any],
           let newDfid = (d["dfid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !newDfid.isEmpty, newDfid != "-" {
            UserDefaults.standard.set(newDfid, forKey: Self.dfidDefaultsKey)
            if var sess = loadSession() {
                sess.dfid = newDfid
                persistSession(sess)
            }
            return newDfid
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

    func persistSession(_ sess: StoredSession) {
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

    func pollQRLogin(key: String) async throws -> (QRPollResponse, StoredSession?) {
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
            return (QRPollResponse(ok: true, code: 801, message: "等待酷狗概念版扫码…", loggedIn: false, error: nil), nil)
        }

        let status = (d["status"] as? Int) ?? Int("\(d["status"] ?? "1")") ?? 1
        switch status {
        case 0:
            return (QRPollResponse(ok: true, code: 800, message: "酷狗二维码已过期，请重新生成", loggedIn: false, error: nil), nil)
        case 1:
            return (QRPollResponse(ok: true, code: 801, message: "请使用酷狗概念版 App 扫一扫", loggedIn: false, error: nil), nil)
        case 2:
            return (QRPollResponse(ok: true, code: 802, message: "已扫码，请在酷狗概念版点击确认登录", loggedIn: false, error: nil), nil)
        case 4:
            let token = (d["token"] as? String) ?? ""
            let userid = d["userid"].map { "\($0)" } ?? ""
            let nick = (d["nickname"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "酷狗用户 \(userid)"
            let pic = Self.upgradeHttps((d["pic"] as? String) ?? "")
            guard !token.isEmpty, !userid.isEmpty else {
                return (QRPollResponse(ok: true, code: 800, message: "授权成功但未返回 token/userid，请重试", loggedIn: false, error: nil), nil)
            }
            let sess = StoredSession(token: token, userid: userid, nickname: nick, avatarUrl: pic, dfid: deviceDfid())
            return (QRPollResponse(ok: true, code: 803, message: "酷狗概念版扫码登录成功！", loggedIn: true, error: nil), sess)
        default:
            return (QRPollResponse(ok: true, code: 801, message: "等待酷狗概念版扫码…", loggedIn: false, error: nil), nil)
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

        if kind == "kg-user-playlist" {
            let gid = cleanId.hasPrefix("gid:") ? String(cleanId.dropFirst(4)) : ""
            let lid = cleanId.hasPrefix("lid:") ? (Int(cleanId.dropFirst(4)) ?? 0) : 0
            let tracks = try await fetchUserPlaylistTracks(globalCollectionId: gid, listId: lid, maxTracks: 5000)
            let art = tracks.first(where: { !$0.artworkUrl.isEmpty })?.artworkUrl ?? ""
            return CatalogDetail(
                id: cleanId,
                kind: "kg-user-playlist",
                backend: "kugou",
                title: titleHint.isEmpty ? "酷狗个人歌单" : titleHint,
                subtitle: "酷狗概念版 · \(tracks.count) 首歌曲",
                description: "",
                artworkUrl: art,
                tracks: tracks
            )
        }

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

    // MARK: - Search Catalog (Concept Edition: On-Demand Scope + Status)

    func searchCatalog(query: String, limit: Int = 20, scope: SearchEntityScope = .all) async -> CatalogSearchBucket {
        await searchCatalogWithStatus(query: query, limit: limit, scope: scope).bucket
    }

    func searchCatalogWithStatus(query: String, limit: Int = 20, scope: SearchEntityScope = .all) async -> CatalogSearchSourceUpdate {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            return CatalogSearchSourceUpdate(
                platform: .kugou,
                bucket: CatalogSearchBucket(songs: [], playlists: [], albums: [], artists: []),
                succeeded: true,
                errorMessage: nil
            )
        }

        let needPlaylists = scope.includesPlaylists
        async let songsRes = searchSongsResult(query: q, limit: limit)
        async let playlistsRes: Result<[CatalogCard], Error>? = needPlaylists
            ? searchPlaylistsResult(query: q, limit: 10)
            : nil

        let (rSongs, rPlaylists) = await (songsRes, playlistsRes)
        var anySuccess = false
        var firstError: String?

        let songs: [TrackItem]
        switch rSongs {
        case .success(let list):
            songs = list
            anySuccess = true
        case .failure(let err):
            songs = []
            firstError = firstError ?? err.localizedDescription
        }

        let playlists: [CatalogCard]
        if let rPlaylists {
            switch rPlaylists {
            case .success(let list):
                playlists = list
                anySuccess = true
            case .failure(let err):
                playlists = []
                firstError = firstError ?? err.localizedDescription
            }
        } else {
            playlists = []
        }

        return CatalogSearchSourceUpdate(
            platform: .kugou,
            bucket: CatalogSearchBucket(songs: songs, playlists: playlists, albums: [], artists: []),
            succeeded: anySuccess,
            errorMessage: anySuccess ? nil : (firstError ?? "酷狗搜索请求失败")
        )
    }

    private func searchSongs(query q: String, limit: Int) async -> [TrackItem] {
        (try? await searchSongsResult(query: q, limit: limit).get()) ?? []
    }

    private func searchSongsResult(query q: String, limit: Int) async -> Result<[TrackItem], Error> {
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
            return .failure(URLError(.badURL))
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
        req.setValue("complexsearch.kugou.com", forHTTPHeaderField: "x-router")

        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                return .failure(URLError(.badServerResponse))
            }
            guard http.statusCode == 200 else {
                return .failure(NSError(domain: "GlowMusic", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "酷狗搜歌返回 HTTP \(http.statusCode)"]))
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .failure(URLError(.cannotParseResponse))
            }
            let lists = ((json["data"] as? [String: Any])?["lists"] as? [[String: Any]]) ?? []
            return .success(lists.compactMap { Self.parseSong($0) })
        } catch {
            return .failure(error)
        }
    }

    private func searchPlaylistsResult(query q: String, limit: Int) async -> Result<[CatalogCard], Error> {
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
            return .failure(URLError(.badURL))
        }
        var req = URLRequest(url: url, timeoutInterval: 8)
        Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
        req.setValue("complexsearch.kugou.com", forHTTPHeaderField: "x-router")

        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                return .failure(URLError(.badServerResponse))
            }
            guard http.statusCode == 200 else {
                return .failure(NSError(domain: "GlowMusic", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "酷狗搜歌单返回 HTTP \(http.statusCode)"]))
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return .failure(URLError(.cannotParseResponse))
            }
            return .success(Self.parseSearchPlaylistsPayload(json))
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Artist Profile, Album Profile & Account Library / Favorite Sync

    func fetchArtistProfile(id: String, nameHint: String = "") async throws -> ArtistProfile {
        var resolvedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = nameHint.trimmingCharacters(in: .whitespacesAndNewlines)

        // 若没有酷狗歌手 ID，先通过搜歌拿到首个匹配歌曲里的歌手 ID
        if resolvedId.isEmpty || resolvedId == "0" {
            if !cleanName.isEmpty {
                let songsRes = await searchSongsResult(query: cleanName, limit: 12)
                switch songsRes {
                case .success(let songs):
                    let normQ = AppleCatalogService.normalizeMatchToken(cleanName)
                    if let hit = songs.first(where: {
                        let normArtist = AppleCatalogService.normalizeMatchToken($0.artist)
                        return !normQ.isEmpty && (normArtist == normQ || normArtist.contains(normQ)) && !($0.artistId ?? "").isEmpty
                    }) ?? songs.first(where: { !($0.artistId ?? "").isEmpty }) {
                        resolvedId = hit.artistId ?? ""
                    }
                case .failure(let err):
                    throw err
                }
            }
        }

        var topSongs: [TrackItem] = []
        var albums: [CatalogCard] = []
        var heroArt = ""
        var bio: String?
        var resolvedName = cleanName.isEmpty ? "酷狗艺人" : cleanName
        var anyGatewaySucceeded = false

        if !resolvedId.isEmpty && resolvedId != "0" {
            let finalSingerId = resolvedId
            async let infoTask = requestMobileCdnGateway(path: "/api/v3/singer/info", extraParams: ["singerid": finalSingerId])
            async let songsTask = requestMobileCdnGateway(path: "/api/v3/singer/song", extraParams: ["singerid": finalSingerId, "page": "1", "pagesize": "50", "sorttype": "2", "plat": "0", "version": "9108"])
            async let albumsTask = requestMobileCdnGateway(path: "/api/v3/singer/album", extraParams: ["singerid": finalSingerId, "page": "1", "pagesize": "40", "plat": "0", "version": "9108"])

            let (infoJson, songsJson, albumsJson) = await (infoTask, songsTask, albumsTask)
            anyGatewaySucceeded = (infoJson != nil) || (songsJson != nil) || (albumsJson != nil)
            if let infoData = infoJson?["data"] as? [String: Any] {
                if let n = infoData["singername"] as? String, !n.isEmpty { resolvedName = Self.stripHtmlTags(n) }
                let pic = Self.upgradeHttps((infoData["imgurl"] as? String) ?? "")
                if !pic.isEmpty { heroArt = pic }
                let intro = Self.stripHtmlTags((infoData["intro"] as? String) ?? "")
                if !intro.isEmpty { bio = intro }
            }
            let rawSongs = ((songsJson?["data"] as? [String: Any])?["info"] as? [[String: Any]]) ?? []
            topSongs = rawSongs.compactMap { Self.parseSong($0, fallbackArt: heroArt) }

            let rawAlbums = ((albumsJson?["data"] as? [String: Any])?["info"] as? [[String: Any]]) ?? []
            albums = rawAlbums.compactMap { item -> CatalogCard? in
                guard let aidVal = item["albumid"] else { return nil }
                let aid = "\(aidVal)"
                guard !aid.isEmpty, aid != "0" else { return nil }
                let title = Self.stripHtmlTags((item["albumname"] as? String) ?? "")
                guard !title.isEmpty else { return nil }
                let pub = ((item["publishtime"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let year = pub.count >= 4 ? String(pub.prefix(4)) : nil
                let dateStr = AppleCatalogService.formatChineseDate(pub)
                let pic = Self.upgradeHttps((item["imgurl"] as? String) ?? "")
                return CatalogCard(
                    id: aid, kind: "kg-album", backend: "kugou",
                    title: title, subtitle: resolvedName,
                    description: Self.stripHtmlTags((item["intro"] as? String) ?? ""),
                    badge: "专辑", artworkUrl: pic,
                    trackCount: item["songcount"] as? Int,
                    appleMusicUrl: nil,
                    releaseDate: dateStr,
                    releaseYear: year,
                    artistId: finalSingerId
                )
            }
        }

        if topSongs.isEmpty && !cleanName.isEmpty {
            let fallbackSongsRes = await searchSongsResult(query: cleanName, limit: 30)
            switch fallbackSongsRes {
            case .success(let list):
                topSongs = list
                anyGatewaySucceeded = true
            case .failure(let err):
                if !anyGatewaySucceeded {
                    throw err
                }
            }
        }
        guard anyGatewaySucceeded || !topSongs.isEmpty || !albums.isEmpty || bio != nil else {
            throw NSError(domain: "GlowMusic", code: 503, userInfo: [NSLocalizedDescriptionKey: "加载酷狗艺人资料失败，请稍后重试"])
        }
        let classified = AppleCatalogService.classifyArtistReleases(albums)
        if heroArt.isEmpty {
            heroArt = classified.latestRelease?.artworkUrl ?? topSongs.first?.artworkUrl ?? ""
        }

        return ArtistProfile(
            id: resolvedId.isEmpty ? cleanName : resolvedId,
            backend: "kugou",
            name: resolvedName,
            artworkUrl: heroArt,
            originPlace: nil,
            birthDate: nil,
            genre: nil,
            biography: bio,
            latestRelease: classified.latestRelease,
            topSongs: topSongs,
            essentialAlbums: classified.essentialAlbums,
            albums: classified.albums,
            singlesAndEPs: classified.singlesAndEPs
        )
    }

    func fetchAlbumProfile(id: String, titleHint: String = "", artistHint: String = "") async throws -> AlbumProfile {
        var resolvedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedId.isEmpty || resolvedId == "0" {
            let q = "\(titleHint) \(artistHint)".trimmingCharacters(in: .whitespacesAndNewlines)
            if !q.isEmpty {
                let songsRes = await searchSongsResult(query: q, limit: 10)
                switch songsRes {
                case .success(let songs):
                    let normArtist = AppleCatalogService.normalizeMatchToken(artistHint)
                    let normTitle = AppleCatalogService.normalizeMatchToken(titleHint)
                    let hit = songs.first(where: { s in
                        guard let aid = s.kugouAlbumId, !aid.isEmpty, aid != "0" else { return false }
                        let sa = AppleCatalogService.normalizeMatchToken(s.artist)
                        let st = AppleCatalogService.normalizeMatchToken(s.album)
                        let artistOk = normArtist.isEmpty || sa.contains(normArtist) || normArtist.contains(sa)
                        let titleOk = normTitle.isEmpty || st.isEmpty || st.contains(normTitle) || normTitle.contains(st)
                        return artistOk && titleOk
                    }) ?? songs.first(where: { !($0.kugouAlbumId ?? "").isEmpty && $0.kugouAlbumId != "0" })
                    if let hit {
                        resolvedId = hit.kugouAlbumId ?? ""
                    }
                case .failure(let err):
                    throw err
                }
            }
        }
        guard !resolvedId.isEmpty && resolvedId != "0" else {
            throw NSError(domain: "GlowMusic", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到该酷狗专辑信息"])
        }

        let finalAlbumId = resolvedId
        async let infoTask = requestMobileCdnGateway(path: "/api/v3/album/info", extraParams: ["albumid": finalAlbumId])
        async let songsTask = requestMobileCdnGateway(path: "/api/v3/album/song", extraParams: ["albumid": finalAlbumId, "page": "1", "pagesize": "100", "plat": "0", "version": "9108"])
        let (infoJson, songsJson) = await (infoTask, songsTask)

        guard infoJson != nil || songsJson != nil else {
            throw NSError(domain: "GlowMusic", code: 503, userInfo: [NSLocalizedDescriptionKey: "加载酷狗专辑资料失败，请检查网络后重试"])
        }

        let infoData = (infoJson?["data"] as? [String: Any]) ?? [:]
        let art = Self.upgradeHttps((infoData["imgurl"] as? String) ?? "")
        let rawSongs = ((songsJson?["data"] as? [String: Any])?["info"] as? [[String: Any]]) ?? []
        let tracks = rawSongs.compactMap { Self.parseSong($0, fallbackArt: art) }
        let title = Self.stripHtmlTags((infoData["albumname"] as? String) ?? "")
        let artist = Self.stripHtmlTags((infoData["singername"] as? String) ?? "")
        let artistId = infoData["singerid"].map { "\($0)" }
        let pub = ((infoData["publishtime"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let year = pub.count >= 4 ? String(pub.prefix(4)) : nil
        let dateStr = AppleCatalogService.formatChineseDate(pub)
        let intro = Self.stripHtmlTags((infoData["intro"] as? String) ?? "")
        let company = Self.stripHtmlTags((infoData["company"] as? String) ?? "")
        let isLossless = tracks.contains { $0.traits?.contains("lossless") == true }

        return AlbumProfile(
            id: finalAlbumId,
            backend: "kugou",
            title: title.isEmpty ? (titleHint.isEmpty ? "酷狗专辑" : titleHint) : title,
            artist: artist.isEmpty ? (artistHint.isEmpty ? "酷狗艺人" : artistHint) : artist,
            artistId: artistId,
            artworkUrl: art.isEmpty ? (tracks.first?.artworkUrl ?? "") : art,
            genre: nil,
            releaseYear: year,
            releaseDate: dateStr,
            recordLabel: company.isEmpty ? nil : company,
            copyright: company.isEmpty ? nil : "℗ \(year ?? "") \(company)",
            editorialNotes: intro.isEmpty ? nil : intro,
            isLossless: isLossless,
            isHiRes: false,
            trackCount: max(tracks.count, (infoData["songcount"] as? Int) ?? 0),
            tracks: tracks
        )
    }

    struct KugouUserLibraryPayload: Sendable {
        var likedListId: Int
        var likedListVer: Int
        var likedGlobalCollectionId: String
        var likedTracks: [TrackItem]
        var createdPlaylists: [CatalogCard]
        var collectedPlaylists: [CatalogCard]
        var isComplete: Bool
    }

    /// 读取酷狗概念版账号「我喜欢」与自建/收藏歌单
    func fetchUserLibraryOverview(expectedAccountKey: String? = nil) async throws -> KugouUserLibraryPayload {
        try Task.checkCancellation()
        guard let sess = loadSession() else {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "请先登录酷狗概念版账号"])
        }
        if let expectedAccountKey, sess.userid != expectedAccountKey {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "酷狗账号已变更"])
        }
        let ts = Int64(Date().timeIntervalSince1970)
        let mid = deviceMid()
        let dfid = await ensureDeviceDfid()
        let bodyDict: [String: Any] = [
            "userid": Int64(sess.userid) ?? 0,
            "token": sess.token,
            "total_ver": 979,
            "type": 2,
            "page": 1,
            "pagesize": 100,
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: bodyDict)
        let bodyStr = String(data: bodyData, encoding: .utf8) ?? "{}"

        var params: [String: String] = [
            "dfid": dfid,
            "mid": mid,
            "uuid": "-",
            "appid": "\(Self.liteAppid)",
            "clientver": "11430",
            "clienttime": "\(ts)",
            "userid": sess.userid,
            "token": sess.token,
        ]
        params["signature"] = Self.signatureAndroid(params, body: bodyStr)

        guard let url = Self.buildURL("https://gateway.kugou.com/v7/get_all_list", params: params) else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
        req.setValue("cloudlist.service.kugou.com", forHTTPHeaderField: "x-router")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = bodyData

        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "GlowMusic", code: 502, userInfo: [NSLocalizedDescriptionKey: "读取酷狗概念版歌单列表失败"])
        }
        let status = (json["status"] as? Int) ?? 0
        let errCode = (json["error_code"] as? Int) ?? 0
        if status == 0 && (errCode == 20018 || errCode == 20001 || errCode == 401) {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "酷狗概念版登录态已过期，请重新扫码"])
        }
        guard status == 1, let rawList = (json["data"] as? [String: Any])?["info"] as? [[String: Any]] else {
            throw URLError(.badServerResponse)
        }

        var likedListId = 2
        var likedListVer = 0
        var likedGlobalId = ""
        var created: [CatalogCard] = []
        var collected: [CatalogCard] = []

        for item in rawList {
            let name = Self.stripHtmlTags((item["name"] as? String) ?? "")
            let listid = (item["listid"] as? Int) ?? Int("\(item["listid"] ?? "0")") ?? 0
            let listVer = (item["list_ver"] as? Int) ?? Int("\(item["list_ver"] ?? "0")") ?? 0
            let source = (item["source"] as? Int) ?? 1
            let type = (item["type"] as? Int) ?? 0
            // 优先使用标准 global_collection_id，其次兜底 list_create_gid
            let globalId = ((item["global_collection_id"] as? String) ?? (item["list_create_gid"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let count = (item["count"] as? Int) ?? 0
            let pic = Self.upgradeHttps((item["pic"] as? String) ?? "")

            // 系统「我喜欢」判定：名称为“我喜欢”或（source == 1 && type == 0 && listid == 2）
            if name == "我喜欢" || (source == 1 && type == 0 && listid == 2) {
                likedListId = listid > 0 ? listid : 2
                likedListVer = listVer
                if !globalId.isEmpty { likedGlobalId = globalId }
                continue
            }
            // 过滤默认空列表 / 本地同步占位
            guard !name.isEmpty, name != "默认收藏" || count > 0 else { continue }
            let cardId = !globalId.isEmpty ? "gid:\(globalId)" : "lid:\(listid)"
            let card = CatalogCard(
                id: cardId,
                kind: "kg-user-playlist",
                backend: "kugou",
                title: name,
                subtitle: source == 2 ? "\(count) 首 · 收藏歌单" : "\(count) 首 · 自建歌单",
                description: item["intro"] as? String,
                badge: source == 2 ? "收藏" : "自建",
                artworkUrl: pic,
                trackCount: count,
                appleMusicUrl: nil
            )
            if source == 2 {
                collected.append(card)
            } else {
                created.append(card)
            }
        }

        var likedTracks: [TrackItem] = []
        var isComplete = false
        if !likedGlobalId.isEmpty || likedListId > 0 {
            let res = try await fetchUserPlaylistTracksWithStatus(
                globalCollectionId: likedGlobalId,
                listId: likedListId,
                maxTracks: 5000,
                expectedAccountKey: sess.userid
            )
            likedTracks = res.tracks
            isComplete = res.isComplete
        }

        return KugouUserLibraryPayload(
            likedListId: likedListId,
            likedListVer: likedListVer,
            likedGlobalCollectionId: likedGlobalId,
            likedTracks: likedTracks,
            createdPlaylists: created,
            collectedPlaylists: collected,
            isComplete: isComplete
        )
    }

    /// 分页读取酷狗用户歌单全量曲目（供歌单详情页复用）
    func fetchUserPlaylistTracks(
        globalCollectionId: String,
        listId: Int,
        maxTracks: Int = 5000
    ) async throws -> [TrackItem] {
        try await fetchUserPlaylistTracksWithStatus(
            globalCollectionId: globalCollectionId,
            listId: listId,
            maxTracks: maxTracks
        ).tracks
    }

    /// 分页读取酷狗用户歌单全量曲目并返回分页完整度（后续页中断或触及上限均标记 isComplete = false）
    func fetchUserPlaylistTracksWithStatus(
        globalCollectionId: String,
        listId: Int,
        maxTracks: Int = 5000,
        expectedAccountKey: String? = nil
    ) async throws -> (tracks: [TrackItem], isComplete: Bool) {
        try Task.checkCancellation()
        guard let sess = loadSession() else {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "请先登录酷狗概念版账号"])
        }
        if let expectedAccountKey, sess.userid != expectedAccountKey {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "酷狗账号已变更"])
        }
        let dfid = await ensureDeviceDfid()

        // 通道 1：优先走 pubsongs/v2/get_other_list_file_nofilt（KuGouMusicApi 实测最稳全量歌单曲目接口）
        if !globalCollectionId.isEmpty {
            if let pubRes = try await fetchUserPlaylistViaPubsongs(sess: sess, dfid: dfid, globalCollectionId: globalCollectionId, maxTracks: maxTracks) {
                return pubRes
            }
        }

        // 通道 2：走 cloudlist POST /v4/get_list_all_file（含 fileid）
        if listId > 0 {
            if let v4Res = try await fetchUserPlaylistViaCloudlistV4(sess: sess, dfid: dfid, listId: listId, maxTracks: maxTracks) {
                return v4Res
            }
        }

        // 通道 3：兜底 cloudlist GET /v4/get_list_all_file
        if listId > 0 {
            if let legacyRes = try await fetchUserPlaylistViaCloudlistLegacyGet(sess: sess, dfid: dfid, listId: listId, maxTracks: maxTracks) {
                return legacyRes
            }
        }

        throw NSError(domain: "GlowMusic", code: 502, userInfo: [NSLocalizedDescriptionKey: "读取酷狗歌单曲目失败，请重新扫码酷狗概念版后再试"])
    }

    private func fetchUserPlaylistViaCloudlistV4(
        sess: StoredSession,
        dfid: String,
        listId: Int,
        maxTracks: Int
    ) async throws -> (tracks: [TrackItem], isComplete: Bool)? {
        var all: [TrackItem] = []
        var page = 1
        let pageSize = 100
        var gotValidResponse = false
        var completedCleanly = false

        var pages = 0
        while all.count < maxTracks && pages < 60 {
            try Task.checkCancellation()
            pages += 1
            let ts = Int64(Date().timeIntervalSince1970)
            let mid = deviceMid()
            let bodyDict: [String: Any] = [
                "userid": Int64(sess.userid) ?? 0,
                "token": sess.token,
                "listid": listId,
                "page": page,
                "pagesize": pageSize,
                "type": 0,
                "need_sort": 1,
                "module": "CloudMusic",
            ]
            guard let bodyData = try? JSONSerialization.data(withJSONObject: bodyDict),
                  let bodyStr = String(data: bodyData, encoding: .utf8) else { break }

            var params: [String: String] = [
                "dfid": dfid,
                "mid": mid,
                "uuid": "-",
                "appid": "\(Self.liteAppid)",
                "clientver": "11430",
                "clienttime": "\(ts)",
                "userid": sess.userid,
                "token": sess.token,
            ]
            params["signature"] = Self.signatureAndroid(params, body: bodyStr)
            guard let url = Self.buildURL("https://gateway.kugou.com/v4/get_list_all_file", params: params) else { break }
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.httpMethod = "POST"
            Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
            req.setValue("cloudlist.service.kugou.com", forHTTPHeaderField: "x-router")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData

            guard let (data, resp) = try? await session.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  ((json["status"] as? Int) ?? 0) == 1 else {
                completedCleanly = false
                break
            }
            try Task.checkCancellation()
            guard let rawSongs = ((json["data"] as? [String: Any])?["songs"] as? [[String: Any]])
                ?? ((json["data"] as? [String: Any])?["info"] as? [[String: Any]])
                else { break }
            gotValidResponse = true
            if rawSongs.isEmpty {
                completedCleanly = true
                break
            }
            let parsed = rawSongs.compactMap { Self.parseUserPlaylistSong($0) }
            all.append(contentsOf: parsed.prefix(maxTracks - all.count))
            if rawSongs.count < pageSize {
                completedCleanly = true
                break
            }
            page += 1
        }
        try Task.checkCancellation()
        return gotValidResponse ? (all, completedCleanly && all.count < maxTracks) : nil
    }

    private func fetchUserPlaylistViaPubsongs(
        sess: StoredSession,
        dfid: String,
        globalCollectionId: String,
        maxTracks: Int
    ) async throws -> (tracks: [TrackItem], isComplete: Bool)? {
        var all: [TrackItem] = []
        var beginIdx = 0
        let pageSize = 100
        var gotValidResponse = false
        var completedCleanly = false

        var pages = 0
        while all.count < maxTracks && pages < 60 {
            try Task.checkCancellation()
            pages += 1
            let ts = Int64(Date().timeIntervalSince1970)
            let mid = deviceMid()
            var params: [String: String] = [
                "dfid": dfid,
                "mid": mid,
                "uuid": "-",
                "appid": "\(Self.liteAppid)",
                "clientver": "11430",
                "clienttime": "\(ts)",
                "userid": sess.userid,
                "token": sess.token,
                "global_collection_id": globalCollectionId,
                "begin_idx": "\(beginIdx)",
                "pagesize": "\(pageSize)",
                "plat": "1",
                "type": "1",
                "area_code": "1",
                "module": "CloudMusic",
            ]
            params["signature"] = Self.signatureAndroid(params)
            guard let url = Self.buildURL("https://gateway.kugou.com/pubsongs/v2/get_other_list_file_nofilt", params: params) else { break }

            var pageJson: [String: Any]?
            for router in ["cloudlist.service.kugou.com", "", "pubsongs.kugou.com"] {
                try Task.checkCancellation()
                var req = URLRequest(url: url, timeoutInterval: 10)
                Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
                if !router.isEmpty {
                    req.setValue(router, forHTTPHeaderField: "x-router")
                }
                if let (data, resp) = try? await session.data(for: req),
                   (resp as? HTTPURLResponse)?.statusCode == 200,
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   ((json["status"] as? Int) ?? 0) == 1 {
                    pageJson = json
                    break
                }
            }
            guard let json = pageJson else {
                completedCleanly = false
                break
            }
            try Task.checkCancellation()
            guard let rawSongs = ((json["data"] as? [String: Any])?["songs"] as? [[String: Any]])
                ?? ((json["data"] as? [String: Any])?["info"] as? [[String: Any]])
                else { break }
            gotValidResponse = true
            if rawSongs.isEmpty {
                completedCleanly = true
                break
            }
            let parsed = rawSongs.compactMap { Self.parseUserPlaylistSong($0) }
            all.append(contentsOf: parsed.prefix(maxTracks - all.count))
            if rawSongs.count < pageSize {
                completedCleanly = true
                break
            }
            beginIdx += rawSongs.count
        }
        try Task.checkCancellation()
        return gotValidResponse ? (all, completedCleanly && all.count < maxTracks) : nil
    }

    private func fetchUserPlaylistViaCloudlistLegacyGet(
        sess: StoredSession,
        dfid: String,
        listId: Int,
        maxTracks: Int
    ) async throws -> (tracks: [TrackItem], isComplete: Bool)? {
        var all: [TrackItem] = []
        var page = 1
        let pageSize = 100
        var gotValidResponse = false
        var completedCleanly = false

        var pages = 0
        while all.count < maxTracks && pages < 60 {
            try Task.checkCancellation()
            pages += 1
            let ts = Int64(Date().timeIntervalSince1970)
            let mid = deviceMid()
            var params: [String: String] = [
                "dfid": dfid,
                "mid": mid,
                "uuid": "-",
                "appid": "\(Self.liteAppid)",
                "clientver": "11430",
                "clienttime": "\(ts)",
                "userid": sess.userid,
                "token": sess.token,
                "listid": "\(listId)",
                "page": "\(page)",
                "pagesize": "\(pageSize)",
                "type": "0",
            ]
            params["signature"] = Self.signatureAndroid(params)
            guard let url = Self.buildURL("https://gateway.kugou.com/v4/get_list_all_file", params: params) else { break }
            var req = URLRequest(url: url, timeoutInterval: 10)
            Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
            req.setValue("cloudlist.service.kugou.com", forHTTPHeaderField: "x-router")

            guard let (data, resp) = try? await session.data(for: req),
                  (resp as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  ((json["status"] as? Int) ?? 0) == 1 else {
                completedCleanly = false
                break
            }
            try Task.checkCancellation()
            guard let rawSongs = ((json["data"] as? [String: Any])?["songs"] as? [[String: Any]])
                ?? ((json["data"] as? [String: Any])?["info"] as? [[String: Any]])
                else { break }
            gotValidResponse = true
            if rawSongs.isEmpty {
                completedCleanly = true
                break
            }
            let parsed = rawSongs.compactMap { Self.parseUserPlaylistSong($0) }
            all.append(contentsOf: parsed.prefix(maxTracks - all.count))
            if rawSongs.count < pageSize {
                completedCleanly = true
                break
            }
            page += 1
        }
        try Task.checkCancellation()
        return gotValidResponse ? (all, completedCleanly && all.count < maxTracks) : nil
    }

    /// 同步单曲红心到酷狗概念版「我喜欢」歌单（1:1 对齐 KuGouMusicApi 实测协议：
    /// - 加歌：POST /cloudlist.service/v6/add_song（不设 x-router，query 附 last_time / last_area=gztx，body 附 slow_upload=1 / scene / data）
    /// - 删歌：POST /v4/delete_songs（x-router: cloudlist.service.kugou.com，body 附 data: [{fileid}]）
    /// 返回 (succeeded, createdFileId)
    func setSongFavorite(
        track: TrackItem,
        like: Bool,
        likedListId: Int = 2,
        likedListVer: Int = 0,
        likedFileIdHint: String? = nil,
        expectedAccountKey: String? = nil
    ) async throws -> (ok: Bool, fileId: String?) {
        try Task.checkCancellation()
        guard let sess = loadSession() else {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "请先登录酷狗概念版账号"])
        }
        if let expectedAccountKey, sess.userid != expectedAccountKey {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "酷狗账号已变更"])
        }
        let hash = track.resolvedOrigin.songID.lowercased()
        guard !hash.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少酷狗歌曲 Hash"])
        }
        let mid = deviceMid()
        let dfid = await ensureDeviceDfid()
        try Task.checkCancellation()
        let uidInt = Int64(sess.userid) ?? 0
        let filename = "\(track.artist) - \(track.title)"
        let albumId = Int64(track.kugouAlbumId ?? track.albumId ?? "0") ?? 0
        let mixSongId = Int64(track.kugouAlbumAudioId ?? "0") ?? 0

        if like {
            let ts = Int64(Date().timeIntervalSince1970)
            let songItem: [String: Any] = [
                "number": 1,
                "name": filename,
                "hash": hash,
                "size": 0,
                "sort": 0,
                "timelen": 0,
                "bitrate": 0,
                "album_id": albumId,
                "mixsongid": mixSongId,
            ]
            let dataMap: [String: Any] = [
                "userid": uidInt,
                "token": sess.token,
                "listid": likedListId,
                "list_ver": 0,
                "type": 0,
                "slow_upload": 1,
                "scene": "false;null",
                "data": [songItem],
            ]
            let bodyData = try JSONSerialization.data(withJSONObject: dataMap)
            let bodyStr = String(data: bodyData, encoding: .utf8) ?? "{}"

            var params: [String: String] = [
                "dfid": dfid,
                "mid": mid,
                "uuid": "-",
                "appid": "\(Self.liteAppid)",
                "clientver": "11430",
                "clienttime": "\(ts)",
                "last_time": "\(ts)",
                "last_area": "gztx",
                "userid": sess.userid,
                "token": sess.token,
            ]
            params["signature"] = Self.signatureAndroid(params, body: bodyStr)

            // 严格对齐：路径带 /cloudlist.service/ 时绝不重复附加 x-router
            guard let url = Self.buildURL("https://gateway.kugou.com/cloudlist.service/v6/add_song", params: params) else {
                throw URLError(.badURL)
            }
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.httpMethod = "POST"
            Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData

            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw NSError(domain: "GlowMusic", code: 502, userInfo: [NSLocalizedDescriptionKey: "酷狗概念版网关无响应"])
            }
            let st = (json["status"] as? Int) ?? 0
            let ec = (json["error_code"] as? Int) ?? 0
            if st == 1 && ec == 0 {
                // 提取酷狗返回的新条目 fileid 供后续直接取消喜欢
                var createdFileId: String?
                if let dObj = json["data"] as? [String: Any],
                   let infoArr = (dObj["info"] as? [[String: Any]]) ?? (dObj["data"] as? [[String: Any]]),
                   let fid = infoArr.first?["fileid"] {
                    createdFileId = "\(fid)"
                } else if let arr = json["data"] as? [[String: Any]], let fid = arr.first?["fileid"] {
                    createdFileId = "\(fid)"
                }
                return (true, (Int64(createdFileId ?? "") ?? 0) > 0 ? createdFileId : nil)
            }
            if ec == 20018 || ec == 20001 || ec == 401 {
                throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "酷狗概念版登录态失效，请重新扫码"])
            }
            let msg = (json["error"] as? String) ?? (json["errmsg"] as? String) ?? "酷狗概念版同步喜欢失败 (status \(st), code \(ec))"
            throw NSError(domain: "GlowMusic", code: ec, userInfo: [NSLocalizedDescriptionKey: msg])
        } else {
            let fileIdStr = likedFileIdHint ?? ""
            guard let fileId = Int64(fileIdStr), fileId > 0 else {
                throw NSError(domain: "GlowMusic", code: 400, userInfo: [NSLocalizedDescriptionKey: "酷狗喜欢列表中未找到该曲目 fileid"])
            }
            let ts = Int64(Date().timeIntervalSince1970)
            let dataMap: [String: Any] = [
                "listid": likedListId,
                "userid": uidInt,
                "data": [["fileid": fileId]],
                "type": 0,
                "token": sess.token,
                "list_ver": 0,
            ]
            let bodyData = try JSONSerialization.data(withJSONObject: dataMap)
            let bodyStr = String(data: bodyData, encoding: .utf8) ?? "{}"

            var params: [String: String] = [
                "dfid": dfid,
                "mid": mid,
                "uuid": "-",
                "appid": "\(Self.liteAppid)",
                "clientver": "11430",
                "clienttime": "\(ts)",
                "userid": sess.userid,
                "token": sess.token,
            ]
            params["signature"] = Self.signatureAndroid(params, body: bodyStr)

            guard let url = Self.buildURL("https://gateway.kugou.com/v4/delete_songs", params: params) else {
                throw URLError(.badURL)
            }
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.httpMethod = "POST"
            Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
            req.setValue("cloudlist.service.kugou.com", forHTTPHeaderField: "x-router")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = bodyData

            let (data, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw NSError(domain: "GlowMusic", code: 502, userInfo: [NSLocalizedDescriptionKey: "酷狗概念版网关无响应"])
            }
            let st = (json["status"] as? Int) ?? 0
            let ec = (json["error_code"] as? Int) ?? 0
            if st == 1 && ec == 0 {
                return (true, nil)
            }
            if ec == 20018 || ec == 20001 || ec == 401 {
                throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "酷狗概念版登录态失效，请重新扫码"])
            }
            let msg = (json["error"] as? String) ?? (json["errmsg"] as? String) ?? "酷狗概念版取消喜欢失败 (status \(st), code \(ec))"
            throw NSError(domain: "GlowMusic", code: ec, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    private static func parseUserPlaylistSong(_ v: [String: Any]) -> TrackItem? {
        // pubsongs/v2 返回的字段名可能为 hash / name / cover / timelen / mixsongid / fileid / relate_goods
        let hash = ((v["hash"] as? String) ?? (v["FileHash"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !hash.isEmpty else { return nil }

        let rawName = stripHtmlTags((v["name"] as? String) ?? (v["filename"] as? String) ?? "")
        var title = stripHtmlTags((v["songname"] as? String) ?? (v["SongName"] as? String) ?? "")
        var artist = ""
        if let singers = v["singerinfo"] as? [[String: Any]] {
            artist = singers.compactMap { stripHtmlTags(($0["name"] as? String) ?? "") }.filter { !$0.isEmpty }.joined(separator: " / ")
        }
        if (title.isEmpty || artist.isEmpty), let sep = rawName.range(of: " - ") {
            let left = String(rawName[..<sep.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(rawName[sep.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if artist.isEmpty { artist = left.replacingOccurrences(of: "、", with: " / ") }
            if title.isEmpty { title = right }
        }
        if title.isEmpty { title = rawName }
        guard !title.isEmpty else { return nil }

        let albumInfo = v["albuminfo"] as? [String: Any]
        let album = stripHtmlTags((albumInfo?["name"] as? String) ?? (v["album_name"] as? String) ?? (v["remark"] as? String) ?? "")
        let albumId = (albumInfo?["id"] ?? v["album_id"]).map { "\($0)" }
        let singerId = ((v["singerinfo"] as? [[String: Any]])?.first?["id"]).map { "\($0)" }
        let timelen = (v["timelen"] as? Double) ?? Double((v["timelen"] as? Int) ?? 0)
        let durSec = timelen > 1000 ? round(timelen / 1000.0) : Double((v["duration"] as? Int) ?? 0)
        let cover = upgradeHttps((v["cover"] as? String) ?? ((v["trans_param"] as? [String: Any])?["union_cover"] as? String) ?? "")
        let mixSongId = (v["mixsongid"] ?? v["album_audio_id"] ?? v["audio_id"]).map { "\($0)" }
        let fileId = v["fileid"].flatMap { Int64("\($0)") }.flatMap { $0 > 0 ? String($0) : nil }

        var hqHash = ""
        var sqHash = ""
        if let goods = v["relate_goods"] as? [[String: Any]] {
            for g in goods {
                let lvl = (g["level"] as? Int) ?? 0
                let gh = ((g["hash"] as? String) ?? "").lowercased()
                if lvl == 4 && !gh.isEmpty { hqHash = gh }
                if lvl == 5 && !gh.isEmpty { sqHash = gh }
            }
        }
        if hqHash.isEmpty { hqHash = ((v["320hash"] as? String) ?? "").lowercased() }
        if sqHash.isEmpty { sqHash = ((v["sqhash"] as? String) ?? "").lowercased() }

        var traits: [String] = []
        if !sqHash.isEmpty { traits.append("lossless") }

        return TrackItem(
            id: "kugou:\(hash)",
            rawId: hash,
            backend: "kugou",
            title: title,
            artist: artist.isEmpty ? "未知艺人" : artist,
            album: album,
            durationSec: durSec,
            artworkUrl: cover,
            traits: traits,
            artistId: singerId,
            albumId: albumId,
            origin: TrackOrigin(provider: "kugou", namespace: "hash", songID: hash, storefront: nil),
            kugouFileId: fileId,
            kugouHqHash: hqHash.isEmpty ? nil : hqHash,
            kugouSqHash: sqHash.isEmpty ? nil : sqHash,
            kugouAlbumId: albumId,
            kugouAlbumAudioId: mixSongId
        )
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

    private static let unplayableExtensions: Set<String> = ["kgm", "vpr", "ogg", "ape"]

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
            "clientver": "11430",
            "clienttime": "\(ts)",
            "album_id": "\(albumId)",
            "area_code": "1",
            "hash": hash,
            "ssa_flag": "is_fromtrack",
            "version": "11430",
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

        // 合并 url 与 backupUrl（修复 url 为空数组 [] 时 `??` 漏掉 backupUrl 的问题），并把其余节点挂入 backupUrls 供运行时无缝容灾
        let primaryUrls = (json["url"] as? [String]) ?? []
        let backupUrls = (json["backupUrl"] as? [String]) ?? []
        var seen = Set<String>()
        let validUrls: [URL] = (primaryUrls + backupUrls).compactMap { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return nil }
            let lower = trimmed.lowercased()
            if lower.contains(".kgm") || lower.contains(".vpr") || lower.contains(".ogg") || lower.contains(".ape") {
                return nil
            }
            return URL(string: trimmed)
        }
        guard let streamURL = validUrls.first else { return nil }

        let extName = ((json["extName"] as? String)?.lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? defaultExt
        if Self.unplayableExtensions.contains(extName) {
            return nil
        }

        let isTrialResult = freePart || (json["hash_offset"] != nil && ((json["priv_status"] as? Int) == 0))
        return NativeNeteaseService.DirectStream(
            url: streamURL,
            ext: extName,
            qualityLabel: isTrialResult ? "概念版 试听" : "酷狗 \(label)",
            bitrateKbps: kbps,
            isTrial: isTrialResult,
            headers: ["User-Agent": Self.defaultUA],
            backupUrls: Array(validUrls.dropFirst())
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

        // 酷狗概念版的 remark 字段常含活动/推广语（如“首款动态勋章上线”），仅作为兜底且过滤推广文案
        let rawAlbumName = stripHtmlTags((v["AlbumName"] as? String) ?? "")
        let rawRemark = stripHtmlTags((v["remark"] as? String) ?? "")
        let isPromoRemark = rawRemark.contains("勋章") || rawRemark.contains("上线") || rawRemark.contains("活动") || rawRemark.contains("主题曲") || rawRemark.contains("宣传")
        let album = !rawAlbumName.isEmpty ? rawAlbumName : (isPromoRemark ? "" : rawRemark)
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
        let rawAlbumId = (v["AlbumID"] ?? v["album_id"]).map { "\($0)".trimmingCharacters(in: .whitespacesAndNewlines) }
        let albumId: String? = (rawAlbumId == nil || rawAlbumId == "" || rawAlbumId == "0") ? nil : rawAlbumId
        let mixSongId = (v["MixSongID"] ?? v["album_audio_id"] ?? v["Audioid"] ?? v["audio_id"]).map { "\($0)" }
        let singerId: String? = {
            if let authors = v["authors"] as? [[String: Any]], let firstId = authors.first?["author_id"] {
                let s = "\(firstId)"
                if !s.isEmpty && s != "0" { return s }
            }
            if let sid = v["SingerId"] ?? v["singerid"] {
                if let arr = sid as? [Any], let first = arr.first {
                    let s = "\(first)"
                    if !s.isEmpty && s != "0" { return s }
                } else {
                    let s = "\(sid)"
                    if !s.isEmpty && s != "0" { return s }
                }
            }
            return nil
        }()
        let fileId = v["fileid"].flatMap { Int64("\($0)") }.flatMap { $0 > 0 ? String($0) : nil }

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
            artistId: singerId,
            albumId: albumId,
            origin: TrackOrigin(provider: "kugou", namespace: "hash", songID: hash, storefront: nil),
            kugouFileId: fileId,
            kugouHqHash: hqHash.isEmpty ? nil : hqHash,
            kugouSqHash: sqHash.isEmpty ? nil : sqHash,
            kugouAlbumId: albumId,
            kugouAlbumAudioId: mixSongId
        )
    }
}
