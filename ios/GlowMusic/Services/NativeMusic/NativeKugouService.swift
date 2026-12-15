import CryptoKit
import Foundation

/// 纯 Swift 手机端酷狗概念版（Lite / appid=3116）原生直连服务：
/// 支持酷狗概念版扫码登录、Token/Cookie 绑定、概念版 VIP 权益查询与每日免费 VIP 领取、全站搜歌以及无损/高品音频流直连解析。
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

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 16
        cfg.waitsForConnectivity = false
        self.session = URLSession(configuration: cfg)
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
        guard let data = UserDefaults.standard.data(forKey: Self.sessionDefaultsKey),
              let decoded = try? JSONDecoder().decode(StoredSession.self, from: data),
              !decoded.token.isEmpty, !decoded.userid.isEmpty else {
            return nil
        }
        return decoded
    }

    private func persistSession(_ sess: StoredSession) {
        if let data = try? JSONEncoder().encode(sess) {
            UserDefaults.standard.set(data, forKey: Self.sessionDefaultsKey)
        }
        if !sess.dfid.isEmpty && sess.dfid != "-" {
            UserDefaults.standard.set(sess.dfid, forKey: Self.dfidDefaultsKey)
        }
    }

    func clearSession() {
        UserDefaults.standard.removeObject(forKey: Self.sessionDefaultsKey)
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
                    vipLabel = "概念版普通账号（可点下方领今日免费 VIP）"
                    msg = "已连接：\(sess.nickname) · 可领取每日免费 VIP"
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

    /// 酷狗概念版特色：一键领取今日免费 VIP（听歌领 1 天概念版 VIP + 广告时长上报双通道）
    func claimDailyConceptVip() async -> (ok: Bool, message: String) {
        guard let sess = loadSession() else {
            return (false, "请先扫码登录酷狗概念版账号")
        }
        let mid = deviceMid()
        let dfid = deviceDfid()
        let ts = Int64(Date().timeIntervalSince1970)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let today = formatter.string(from: Date())

        // 通道 1：概念版听歌领当日 VIP（youth/v1/recharge/receive_vip_listen_song）
        var p1: [String: String] = [
            "dfid": dfid,
            "mid": mid,
            "uuid": "-",
            "appid": "\(Self.liteAppid)",
            "clientver": "\(Self.liteClientver)",
            "clienttime": "\(ts)",
            "token": sess.token,
            "userid": sess.userid,
            "source_id": "90139",
            "receive_day": today,
        ]
        p1["signature"] = Self.signatureAndroid(p1)

        var lastMsg = "领取失败，请确认已在酷狗概念版 App 完成登录"
        if let url = Self.buildURL("https://gateway.kugou.com/youth/v1/recharge/receive_vip_listen_song", params: p1) {
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
            if let (data, _) = try? await session.data(for: req),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let status = (json["status"] as? Int) ?? 0
                let errCode = (json["error_code"] as? Int) ?? 0
                let errMsg = (json["error_msg"] as? String) ?? ""
                if status == 1 && errCode == 0 {
                    return (true, "已成功领取今日酷狗概念版免费 VIP！")
                }
                if !errMsg.isEmpty { lastMsg = errMsg }
            }
        }

        // 通道 2：概念版激励视频时长上报领 VIP（youth/v1/ad/play_report）
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let bodyObj: [String: Any] = [
            "ad_id": 12307537187,
            "play_end": nowMs,
            "play_start": nowMs - 30_000,
        ]
        if let bodyData = try? JSONSerialization.data(withJSONObject: bodyObj),
           let bodyStr = String(data: bodyData, encoding: .utf8) {
            var p2: [String: String] = [
                "dfid": dfid,
                "mid": mid,
                "uuid": "-",
                "appid": "\(Self.liteAppid)",
                "clientver": "\(Self.liteClientver)",
                "clienttime": "\(ts)",
                "token": sess.token,
                "userid": sess.userid,
            ]
            p2["signature"] = Self.signatureAndroid(p2, body: bodyStr)
            if let url = Self.buildURL("https://gateway.kugou.com/youth/v1/ad/play_report", params: p2) {
                var req = URLRequest(url: url, timeoutInterval: 10)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = bodyData
                Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
                if let (data, _) = try? await session.data(for: req),
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    let status = (json["status"] as? Int) ?? 0
                    let errCode = (json["error_code"] as? Int) ?? 0
                    let errMsg = (json["error_msg"] as? String) ?? ""
                    if status == 1 && errCode == 0 {
                        return (true, "已成功领取酷狗概念版免费 VIP！")
                    }
                    if !errMsg.isEmpty && lastMsg.hasPrefix("领取失败") {
                        lastMsg = errMsg
                    }
                }
            }
        }

        return (false, lastMsg)
    }

    // MARK: - Search Catalog (Concept Edition)

    func searchCatalog(query: String, limit: Int = 20) async -> CatalogSearchBucket {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return CatalogSearchBucket(songs: [], playlists: [], albums: [], artists: []) }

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
            return CatalogSearchBucket(songs: [], playlists: [], albums: [], artists: [])
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        Self.applyAndroidHeaders(&req, dfid: dfid, mid: mid, ts: ts)
        req.setValue("complexsearch.kugou.com", forHTTPHeaderField: "x-router")

        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = json["data"] as? [String: Any],
              let lists = d["lists"] as? [[String: Any]] else {
            return CatalogSearchBucket(songs: [], playlists: [], albums: [], artists: [])
        }

        let songs = lists.compactMap { Self.parseSong($0) }
        return CatalogSearchBucket(songs: songs, playlists: [], albums: [], artists: [])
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

        // 1. 优先尝试完整音频（登录酷狗概念版 VIP 或免费曲目可直接解出无损 / 320k）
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

        let urls = (json["url"] as? [String]) ?? (json["backupUrl"] as? [String]) ?? []
        guard let firstRaw = urls.first(where: { !$0.isEmpty }),
              let streamURL = URL(string: firstRaw) else {
            return nil
        }

        let extName = ((json["extName"] as? String)?.lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? defaultExt
        let isTrialResult = freePart || (json["hash_offset"] != nil && ((json["priv_status"] as? Int) == 0))
        return NativeNeteaseService.DirectStream(
            url: streamURL,
            ext: extName,
            qualityLabel: isTrialResult ? "概念版 试听" : "酷狗 \(label)",
            bitrateKbps: kbps,
            isTrial: isTrialResult,
            headers: ["User-Agent": Self.defaultUA]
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

    private static func parseSong(_ v: [String: Any]) -> TrackItem? {
        let hash = ((v["FileHash"] as? String) ?? (v["hash"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let rawTitle = (v["SongName"] as? String) ?? (v["OriSongName"] as? String) ?? ""
        let title = stripHtmlTags(rawTitle)
        guard !hash.isEmpty, !title.isEmpty else { return nil }

        let artistRaw = (v["SingerName"] as? String) ?? ""
        let artist = stripHtmlTags(artistRaw).replacingOccurrences(of: "、", with: " / ")
        let album = stripHtmlTags((v["AlbumName"] as? String) ?? "")
        let durSec = Double((v["Duration"] as? Int) ?? Int("\(v["Duration"] ?? "0")") ?? 0)
        let img = upgradeHttps((v["Image"] as? String) ?? "")

        let hqHash = ((v["HQFileHash"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let sqHash = ((v["SQFileHash"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let albumId = v["AlbumID"].map { "\($0)" }
        let mixSongId = (v["MixSongID"] ?? v["Audioid"]).map { "\($0)" }

        var traits: [String] = []
        if !sqHash.isEmpty { traits.append("lossless") }
        let priv = (v["Privilege"] as? Int) ?? (v["AlbumPrivilege"] as? Int) ?? 0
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
