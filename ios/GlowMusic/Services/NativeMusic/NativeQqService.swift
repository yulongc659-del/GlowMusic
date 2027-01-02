import Foundation

/// 拦截 302 重定向以精确捕获 QQ 登录 Set-Cookie 与 OAuth Location 授权码
private final class NoRedirectSessionDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// 纯 Swift 手机端 QQ 音乐全功能直连服务（1:1 移植 server/qqService.mjs）：
/// 支持手机 QQ / 微信扫码登录、Cookie 校验、主页精选与巅峰榜、歌单/专辑/艺人/榜单详情、全站搜索与无损音频流直连解析。
actor NativeQqService {
    static let shared = NativeQqService()

    private static let referer = "https://y.qq.com/"
    private static let musicuURL = "https://u.y.qq.com/cgi-bin/musicu.fcg"
    private static let publicSearchHosts = ["shc6.y.qq.com", "shc.y.qq.com"]
    private static let placeholderAlbumMid = "00000000000000"
    private static let defaultUA =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    private static let cookieDefaultsKey = "glowmusic.nativeQqCookie.v1"
    private static let cookieKeychainAccount = "qq.cookie.v1"

    private let session: URLSession
    private let manualRedirectSession: URLSession
    private let redirectDelegate = NoRedirectSessionDelegate()
    private let credentials: KeychainCredentialStore

    private struct QrSession {
        var mode: String // "qq" | "wx"
        var uuid: String
        var qrsig: String
        var createdAt: Date
    }
    private var qrSessions: [String: QrSession] = [:]

    init(credentials: KeychainCredentialStore = .shared, session: URLSession? = nil) {
        if let session {
            self.session = session
            self.manualRedirectSession = session
        } else {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.httpShouldSetCookies = false
            cfg.httpCookieAcceptPolicy = .never
            cfg.timeoutIntervalForRequest = 10
            cfg.timeoutIntervalForResource = 16
            cfg.waitsForConnectivity = false
            self.session = URLSession(configuration: cfg)
            self.manualRedirectSession = URLSession(configuration: cfg, delegate: redirectDelegate, delegateQueue: nil)
        }
        self.credentials = credentials
    }

    // MARK: - Cookie Persistence & Field Parsing

    func savedCookie() -> String {
        credentials.readString(account: Self.cookieKeychainAccount, legacyDefaultsKey: Self.cookieDefaultsKey)
    }

    func saveCookie(_ raw: String) -> String {
        let cleaned = Self.sanitizeRawCookie(raw)
        if cleaned.isEmpty {
            credentials.delete(account: Self.cookieKeychainAccount, legacyDefaultsKey: Self.cookieDefaultsKey)
        } else {
            credentials.writeString(cleaned, account: Self.cookieKeychainAccount, legacyDefaultsKey: Self.cookieDefaultsKey)
        }
        return cleaned
    }

    func clearCookie() {
        credentials.delete(account: Self.cookieKeychainAccount, legacyDefaultsKey: Self.cookieDefaultsKey)
    }

    struct CookieFields {
        var uin: String = ""
        var keyst: String = ""
        var tmeLoginType: String = ""
    }

    static func sanitizeRawCookie(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "; ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("cookie:") {
            s = String(s.dropFirst("cookie:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    static func parseCookieFields(_ raw: String) -> CookieFields {
        let cleanedRaw = sanitizeRawCookie(raw)
        var f = CookieFields()
        var foundWxUin = false
        for seg in cleanedRaw.split(separator: ";") {
            guard let eq = seg.firstIndex(of: "=") else { continue }
            let k = String(seg[..<eq]).trimmingCharacters(in: .whitespaces).lowercased()
            let v = String(seg[seg.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if ["musicid", "uin", "p_uin", "wxuin", "qqmusic_uin", "o_cookie"].contains(k) {
                let cleaned = v.replacingOccurrences(of: #"^[oO]+|^0+"#, with: "", options: .regularExpression)
                if !cleaned.isEmpty && cleaned.allSatisfy(\.isNumber) {
                    if f.uin.isEmpty || k == "musicid" || k == "wxuin" {
                        f.uin = cleaned
                        if k == "wxuin" { foundWxUin = true }
                    }
                }
            } else if ["qm_keyst", "qqmusic_key", "musickey", "music_key"].contains(k) && !v.isEmpty {
                f.keyst = v
            } else if k == "tmelogintype" && !v.isEmpty {
                f.tmeLoginType = v
            }
        }
        // 浏览器手动复制的 y.qq.com Cookie 常缺少 tmeLoginType，根据 key 前缀自动推断（W_X_=微信 1，Q_H_L_=QQ 2）
        if f.tmeLoginType.isEmpty && !f.keyst.isEmpty {
            if f.keyst.hasPrefix("W_X_") || foundWxUin {
                f.tmeLoginType = "1"
            } else {
                f.tmeLoginType = "2"
            }
        }
        return f
    }

    /// 补齐规范化的 QQ 音乐鉴权 Cookie 字段，并将 uin=o<数字> 规范化为纯数字 uin，确保手动粘贴的浏览器 Cookie 与扫码凭证都能被 musicu / vkey 识别
    static func normalizedCookieHeader(_ raw: String) -> String {
        let cleaned = sanitizeRawCookie(raw)
        guard !cleaned.isEmpty else { return "" }
        let fields = parseCookieFields(cleaned)
        guard !fields.uin.isEmpty || !fields.keyst.isEmpty else { return cleaned }

        var pairs: [String] = []
        var hasUin = false
        var hasMusicId = false
        var hasKeyst = false
        var hasQqMusicKey = false
        var hasLoginType = false
        for seg in cleaned.split(separator: ";") {
            let trimmedSeg = seg.trimmingCharacters(in: .whitespaces)
            guard let eq = trimmedSeg.firstIndex(of: "=") else { continue }
            let origKey = String(trimmedSeg[..<eq]).trimmingCharacters(in: .whitespaces)
            let lowerKey = origKey.lowercased()
            let val = String(trimmedSeg[trimmedSeg.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if lowerKey == "uin" && !fields.uin.isEmpty {
                pairs.append("uin=\(fields.uin)")
                hasUin = true
            } else {
                pairs.append("\(origKey)=\(val)")
                if lowerKey == "musicid" { hasMusicId = true }
                if lowerKey == "qm_keyst" { hasKeyst = true }
                if lowerKey == "qqmusic_key" { hasQqMusicKey = true }
                if lowerKey == "tmelogintype" { hasLoginType = true }
            }
        }
        if !fields.uin.isEmpty {
            if !hasUin { pairs.append("uin=\(fields.uin)") }
            if !hasMusicId { pairs.append("musicid=\(fields.uin)") }
        }
        if !fields.keyst.isEmpty {
            if !hasKeyst { pairs.append("qm_keyst=\(fields.keyst)") }
            if !hasQqMusicKey { pairs.append("qqmusic_key=\(fields.keyst)") }
        }
        if !fields.tmeLoginType.isEmpty && !hasLoginType {
            pairs.append("tmeLoginType=\(fields.tmeLoginType)")
        }
        return pairs.joined(separator: "; ")
    }

    // MARK: - QQ & WeChat QR Login

    func startQRLogin(mode: String) async throws -> QRStartResponse {
        cleanupSessions()
        let normMode = (mode == "wx") ? "wx" : "qq"
        let key = "qqqr-\(normMode)-\(UUID().uuidString.prefix(12))"

        if normMode == "wx" {
            let redirect = "https://y.qq.com/portal/wx_redirect.html?login_type=2&surl=https://y.qq.com/"
                .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            let pageUrl = "https://open.weixin.qq.com/connect/qrconnect?appid=wx48db31d50e334801&redirect_uri=\(redirect)&response_type=code&scope=snsapi_login&state=STATE&href=https://y.qq.com/mediastyle/music_v17/src/css/popup_wechat.css#wechat_redirect"
            guard let url = URL(string: pageUrl) else { throw URLError(.badURL) }
            var req = URLRequest(url: url, timeoutInterval: 8)
            req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
            let (htmlData, resp) = try await session.data(for: req)
            guard (resp as? HTTPURLResponse)?.statusCode == 200,
                  let html = String(data: htmlData, encoding: .utf8),
                  let regex = try? NSRegularExpression(pattern: #"/connect/qrcode/([A-Za-z0-9_-]+)"#),
                  let m = regex.firstMatch(in: html, range: NSRange(location: 0, length: (html as NSString).length)) else {
                return QRStartResponse(ok: false, error: "未能解析微信登录二维码标识")
            }
            let uuid = (html as NSString).substring(with: m.range(at: 1))
            guard let imgURL = URL(string: "https://open.weixin.qq.com/connect/qrcode/\(uuid)") else {
                throw URLError(.badURL)
            }
            var imgReq = URLRequest(url: imgURL, timeoutInterval: 8)
            imgReq.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
            imgReq.setValue("https://open.weixin.qq.com/", forHTTPHeaderField: "Referer")
            let (imgData, imgResp) = try await session.data(for: imgReq)
            guard (imgResp as? HTTPURLResponse)?.statusCode == 200 else {
                return QRStartResponse(ok: false, error: "拉取微信二维码图片失败")
            }
            let dataUrl = "data:image/jpeg;base64,\(imgData.base64EncodedString())"
            qrSessions[key] = QrSession(mode: "wx", uuid: uuid, qrsig: "", createdAt: Date())
            return QRStartResponse(
                ok: true, unikey: nil, key: key, mode: "wx",
                qrUrl: nil, qrDataUrl: dataUrl,
                message: "请使用微信扫一扫登录 QQ 音乐（可保存图片到相册扫码）", error: nil
            )
        }

        // QQ App QR login via ptlogin2
        let rand = Double.random(in: 0..<1)
        guard let qqUrl = URL(string: "https://ssl.ptlogin2.qq.com/ptqrshow?appid=716027609&e=2&l=M&s=3&d=72&v=4&t=\(rand)&daid=383&pt_3rd_aid=100497308") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: qqUrl, timeoutInterval: 8)
        req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
        req.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
        let (imgData, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            return QRStartResponse(ok: false, error: "QQ 登录二维码请求失败")
        }
        let cookies = Self.extractResponseCookies(http, url: qqUrl)
        guard let qrsig = cookies["qrsig"], !qrsig.isEmpty else {
            return QRStartResponse(ok: false, error: "未获取到 QQ 登录 qrsig 凭证")
        }
        let dataUrl = "data:image/png;base64,\(imgData.base64EncodedString())"
        qrSessions[key] = QrSession(mode: "qq", uuid: "", qrsig: qrsig, createdAt: Date())
        return QRStartResponse(
            ok: true, unikey: nil, key: key, mode: "qq",
            qrUrl: nil, qrDataUrl: dataUrl,
            message: "请使用手机 QQ 扫一扫登录 QQ 音乐（可保存图片到相册扫码）", error: nil
        )
    }

    func pollQRLogin(key: String) async throws -> (QRPollResponse, String?) {
        cleanupSessions()
        guard let sess = qrSessions[key] else {
            return (QRPollResponse(ok: true, code: 800, message: "二维码会话已失效，请重新生成", loggedIn: false, error: nil), nil)
        }

        if sess.mode == "wx" {
            let ts = Int64(Date().timeIntervalSince1970 * 1000)
            guard let url = URL(string: "https://lp.open.weixin.qq.com/connect/l/qrconnect?uuid=\(sess.uuid)&_=\(ts)") else {
                throw URLError(.badURL)
            }
            var req = URLRequest(url: url, timeoutInterval: 4)
            req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
            req.setValue("https://open.weixin.qq.com/", forHTTPHeaderField: "Referer")
            let text: String
            do {
                let (data, _) = try await session.data(for: req)
                text = String(data: data, encoding: .utf8) ?? ""
            } catch {
                return (QRPollResponse(ok: true, code: 801, message: "等待微信扫码…", loggedIn: false, error: nil), nil)
            }
            let errCode = Self.firstGroupInt(in: text, pattern: #"wx_errcode\s*=\s*(\d+)"#) ?? 408
            let wxCode = Self.firstGroupString(in: text, pattern: #"wx_code\s*=\s*'([^']*)'"#) ?? ""

            if errCode == 408 { return (QRPollResponse(ok: true, code: 801, message: "等待微信扫码…", loggedIn: false, error: nil), nil) }
            if errCode == 404 { return (QRPollResponse(ok: true, code: 802, message: "已扫码，请在微信点击确认登录", loggedIn: false, error: nil), nil) }
            if [402, 403, 500].contains(errCode) {
                qrSessions.removeValue(forKey: key)
                return (QRPollResponse(ok: true, code: 800, message: "微信二维码已过期或已取消，请重新获取", loggedIn: false, error: nil), nil)
            }
            if errCode == 405 && !wxCode.isEmpty {
                qrSessions.removeValue(forKey: key)
                let exchBody: [String: Any] = [
                    "comm": ["ct": 11, "cv": 13050008, "tmeAppID": "qqmusic", "tmeLoginType": "1"],
                    "req": [
                        "module": "music.login.LoginServer",
                        "method": "Login",
                        "param": ["code": wxCode, "strAppid": "wx48db31d50e334801"],
                    ],
                ]
                let exch = try await rawPostJSON(Self.musicuURL, body: exchBody)
                let loginData = ((exch["req"] as? [String: Any])?["data"] as? [String: Any]) ?? [:]
                let cookie = Self.buildCookieFromLoginData(loginData, loginType: "1")
                if cookie.isEmpty {
                    return (QRPollResponse(ok: true, code: 800, message: "微信授权成功，但换取 QQ 音乐凭证失败", loggedIn: false, error: nil), nil)
                }
                return (QRPollResponse(ok: true, code: 803, message: "微信扫码登录成功！", loggedIn: true, error: nil), cookie)
            }
            return (QRPollResponse(ok: true, code: 801, message: "等待微信扫码…", loggedIn: false, error: nil), nil)
        }

        // QQ App poll
        let ptqrtoken = Self.calcPtQrToken(sess.qrsig)
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        var comp = URLComponents(string: "https://ssl.ptlogin2.qq.com/ptqrlogin")!
        comp.queryItems = [
            URLQueryItem(name: "u1", value: "https://graph.qq.com/oauth2.0/login_jump"),
            URLQueryItem(name: "ptqrtoken", value: "\(ptqrtoken)"),
            URLQueryItem(name: "ptredirect", value: "0"),
            URLQueryItem(name: "h", value: "1"),
            URLQueryItem(name: "t", value: "1"),
            URLQueryItem(name: "g", value: "1"),
            URLQueryItem(name: "from_ui", value: "1"),
            URLQueryItem(name: "ptlang", value: "2052"),
            URLQueryItem(name: "action", value: "0-0-\(ts)"),
            URLQueryItem(name: "js_ver", value: "20102616"),
            URLQueryItem(name: "js_type", value: "1"),
            URLQueryItem(name: "login_sig", value: ""),
            URLQueryItem(name: "pt_uistyle", value: "40"),
            URLQueryItem(name: "aid", value: "716027609"),
            URLQueryItem(name: "daid", value: "383"),
            URLQueryItem(name: "pt_3rd_aid", value: "100497308"),
            URLQueryItem(name: "has_onekey", value: "1"),
        ]
        guard let pollURL = comp.url else { throw URLError(.badURL) }
        var req = URLRequest(url: pollURL, timeoutInterval: 8)
        req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
        req.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
        req.setValue("qrsig=\(sess.qrsig)", forHTTPHeaderField: "Cookie")

        let (data, resp) = try await session.data(for: req)
        let body = String(data: data, encoding: .utf8) ?? ""
        // 腾讯 ptqrlogin 返回如 ptuiCB('66','0','','0','二维码未失效。', '')，第 6 个参数逗号后带空格，必须允许 \s*
        guard let regex = try? NSRegularExpression(pattern: #"ptuiCB\(\s*'([^']*)'\s*,\s*'([^']*)'\s*,\s*'([^']*)'\s*,\s*'([^']*)'\s*,\s*'([^']*)'\s*,\s*'([^']*)'\s*\)"#),
              let m = regex.firstMatch(in: body, range: NSRange(location: 0, length: (body as NSString).length)) else {
            return (QRPollResponse(ok: true, code: 801, message: "等待手机 QQ 扫码…", loggedIn: false, error: nil), nil)
        }
        let ns = body as NSString
        let status = ns.substring(with: m.range(at: 1))
        let sigxUrl = ns.substring(with: m.range(at: 3))
        let msg = ns.substring(with: m.range(at: 5))

        if status == "66" { return (QRPollResponse(ok: true, code: 801, message: "请打开手机 QQ 扫一扫", loggedIn: false, error: nil), nil) }
        if status == "67" { return (QRPollResponse(ok: true, code: 802, message: "已扫码，请在手机 QQ 点击确认登录", loggedIn: false, error: nil), nil) }
        if status == "65" || status == "68" {
            qrSessions.removeValue(forKey: key)
            return (QRPollResponse(ok: true, code: 800, message: msg.isEmpty ? "QQ 二维码已过期，请重新生成" : msg, loggedIn: false, error: nil), nil)
        }

        if status == "0", let sigURL = URL(string: sigxUrl) {
            qrSessions.removeValue(forKey: key)
            var jar: [String: String] = [:]
            if let http = resp as? HTTPURLResponse {
                for (k, v) in Self.extractResponseCookies(http, url: pollURL) { jar[k] = v }
            }

            // Step 1: check_sig without auto-redirect to capture p_skey / skey / uin
            var sigReq = URLRequest(url: sigURL, timeoutInterval: 8)
            sigReq.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
            sigReq.setValue("https://xui.ptlogin2.qq.com/", forHTTPHeaderField: "Referer")
            if !jar.isEmpty {
                sigReq.setValue(jar.map { "\($0.key)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
            }
            let (_, sigResp) = try await manualRedirectSession.data(for: sigReq)
            if let sigHttp = sigResp as? HTTPURLResponse {
                for (k, v) in Self.extractResponseCookies(sigHttp, url: sigURL) { jar[k] = v }
            }
            let pSkey = jar["p_skey"] ?? jar["skey"] ?? ""
            let fallbackUin = (jar["uin"] ?? jar["p_uin"] ?? "")
                .replacingOccurrences(of: #"^[oO]+|^0+"#, with: "", options: .regularExpression)
            guard !pSkey.isEmpty else {
                return (QRPollResponse(ok: true, code: 800, message: "QQ 授权未返回 p_skey，请重试或改用微信扫码", loggedIn: false, error: nil), nil)
            }

            // Step 2: graph.qq.com/oauth2.0/authorize without auto-redirect to capture Location code
            // 注意：旧回调 qq_redirect.html 已被腾讯下线返回 error=100010，必须使用官方白名单回调 wx_redirect.html?login_type=1&surl=https://y.qq.com/
            let gTk = Self.calcGtk(pSkey)
            let jarHeader = jar.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
            let qqOAuthRedirect = "https://y.qq.com/portal/wx_redirect.html?login_type=1&surl=https://y.qq.com/"
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            let encodedRedirect = qqOAuthRedirect.addingPercentEncoding(withAllowedCharacters: allowed) ?? qqOAuthRedirect
            guard let authURL = URL(string: "https://graph.qq.com/oauth2.0/authorize") else { throw URLError(.badURL) }
            var authReq = URLRequest(url: authURL, timeoutInterval: 8)
            authReq.httpMethod = "POST"
            authReq.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
            authReq.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            authReq.setValue(jarHeader, forHTTPHeaderField: "Cookie")
            authReq.setValue(
                "https://graph.qq.com/oauth2.0/show?which=Login&display=pc&response_type=code&client_id=100497308&redirect_uri=\(encodedRedirect)&state=state&scope=get_user_info",
                forHTTPHeaderField: "Referer"
            )
            let formPairs: [(String, String)] = [
                ("response_type", "code"), ("client_id", "100497308"),
                ("redirect_uri", qqOAuthRedirect),
                ("scope", "get_user_info"), ("state", "state"), ("switch", ""),
                ("from_ptlogin", "1"), ("src", "1"), ("update_auth", "1"),
                ("openapi", "1010_1030"), ("g_tk", "\(gTk)"),
                ("auth_time", "\(Int64(Date().timeIntervalSince1970 * 1000))"),
                ("ui", UUID().uuidString.uppercased()),
            ]
            authReq.httpBody = Data(formPairs.map { k, v in
                let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
                let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
                return "\(ek)=\(ev)"
            }.joined(separator: "&").utf8)

            let (_, authResp) = try await manualRedirectSession.data(for: authReq)
            let loc = (authResp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location") ?? ""
            var oauthCode = ""
            if let locURL = URL(string: loc), let c = URLComponents(url: locURL, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "code" })?.value {
                oauthCode = c
            } else if let c = Self.firstGroupString(in: loc, pattern: #"[?&]code=([^&]+)"#) {
                oauthCode = c.removingPercentEncoding ?? c
            }
            guard !oauthCode.isEmpty else {
                let errCode = Self.firstGroupString(in: loc, pattern: #"[?&]error=([^&]+)"#)
                let detail = errCode.map { "（error=\($0)）" } ?? ""
                return (QRPollResponse(ok: true, code: 800, message: "未能换取 QQ 互联授权码\(detail)，请重试或改用微信扫码", loggedIn: false, error: nil), nil)
            }

            // Step 3: Exchange OAuth code for QQ Music musicid + musickey
            let exchBody: [String: Any] = [
                "comm": ["g_tk": 5381, "platform": "yqq", "ct": 24, "cv": 0, "tmeAppID": "qqmusic", "tmeLoginType": "2"],
                "req": [
                    "module": "QQConnectLogin.LoginServer",
                    "method": "QQLogin",
                    "param": ["code": oauthCode],
                ],
            ]
            let exch = try await rawPostJSON(Self.musicuURL, body: exchBody)
            let reqObj = (exch["req"] as? [String: Any]) ?? [:]
            let loginData = (reqObj["data"] as? [String: Any]) ?? [:]
            let cookie = Self.buildCookieFromLoginData(loginData, loginType: "2", fallbackUin: fallbackUin)
            if cookie.isEmpty {
                let rc = reqObj["code"].map { "\($0)" } ?? "unknown"
                return (QRPollResponse(ok: true, code: 800, message: "QQ 授权成功，但换取 QQ 音乐凭证失败（code=\(rc)）", loggedIn: false, error: nil), nil)
            }
            return (QRPollResponse(ok: true, code: 803, message: "手机 QQ 扫码登录成功！", loggedIn: true, error: nil), cookie)
        }

        return (QRPollResponse(ok: true, code: 801, message: msg.isEmpty ? "等待扫码…" : msg, loggedIn: false, error: nil), nil)
    }

    func verifyAccount(rawCookie: String? = nil) async -> QQAccountInfo {
        let trimmed = Self.sanitizeRawCookie(rawCookie ?? savedCookie())
        guard !trimmed.isEmpty else { return .empty }
        let fields = Self.parseCookieFields(trimmed)
        guard !fields.uin.isEmpty else {
            return QQAccountInfo(
                loggedIn: false, uin: "", nickname: "", avatarUrl: "", hasKey: false,
                message: "未从 Cookie 中解析到 uin / wxuin，请改用上方扫码登录或从浏览器 Network 请求头复制完整 Cookie"
            )
        }
        let hasKey = !fields.keyst.isEmpty
        let normCookie = Self.normalizedCookieHeader(trimmed)
        let urlStr = "https://c.y.qq.com/rsc/fcgi-bin/fcg_get_profile_homepage.fcg?cid=205360838&userid=\(fields.uin)&reqfrom=1&format=json"
        guard let url = URL(string: urlStr) else { return .empty }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
        req.setValue(Self.referer, forHTTPHeaderField: "Referer")
        req.setValue(normCookie, forHTTPHeaderField: "Cookie")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            let msg = hasKey
                ? "QQ \(fields.uin)（主页拉取超时，已保留本地鉴权凭证）"
                : "Cookie 缺少 qm_keyst / qqmusic_key（该字段为 HttpOnly，请改用上方扫码登录或从 Network 请求头复制完整 Cookie）"
            return QQAccountInfo(
                loggedIn: hasKey, uin: fields.uin, nickname: fields.uin, avatarUrl: "",
                hasKey: hasKey, message: msg
            )
        }
        let creator = ((json["data"] as? [String: Any])?["creator"] as? [String: Any]) ?? [:]
        let nick = (creator["nick"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fields.uin
        let avatar = Self.upgradeHttps((creator["headpic"] as? String) ?? "")
        // 主页接口无需鉴权即可读到昵称；若缺少 qm_keyst / qqmusic_key 无法播放付费曲目，绝不能误报「登录成功」
        let loggedIn = hasKey
        let msg = hasKey
            ? "已连接：\(nick) (QQ \(fields.uin) · 已携带鉴权 Key)"
            : "已识别账号 \(nick)，但缺少 qm_keyst（HttpOnly 字段），请改用上方扫码登录或从抓包请求头复制完整 Cookie"
        return QQAccountInfo(loggedIn: loggedIn, uin: fields.uin, nickname: nick, avatarUrl: avatar, hasKey: hasKey, message: msg)
    }

    // MARK: - Home / Detail / Search

    func fetchHome() async -> [CatalogShelf] {
        let cookie = savedCookie()
        let body: [String: Any] = [
            "rec_square": ["module": "music.playlist.PlaylistSquare", "method": "GetRecommendFeed", "param": ["From": 0, "Size": 12]],
            "toplist_all": ["module": "musicToplist.ToplistInfoServer", "method": "GetAll", "param": [String: Any]()],
            "hot_songs": ["module": "musicToplist.ToplistInfoServer", "method": "GetDetail", "param": ["topId": 26, "offset": 0, "num": 12]],
            "new_albums": ["module": "newalbum.NewAlbumServer", "method": "get_new_album_info", "param": ["area": 1, "sin": 0, "num": 12]],
        ]
        guard let json = try? await qqMusicu(body, cookie: cookie) else { return [] }
        var shelves: [CatalogShelf] = []

        if let list = ((json["rec_square"] as? [String: Any])?["data"] as? [String: Any])?["List"] as? [[String: Any]] {
            let items = list.prefix(12).compactMap { entry -> CatalogCard? in
                guard let basic = (entry["Playlist"] as? [String: Any])?["basic"] as? [String: Any],
                      let tid = basic["tid"] else { return nil }
                let id = "\(tid)"
                guard !id.isEmpty else { return nil }
                let nick = ((basic["creator"] as? [String: Any])?["nick"] as? String) ?? "QQ 音乐达人"
                let cover = (basic["cover"] as? [String: Any])
                let pic = (cover?["default_url"] as? String) ?? (cover?["medium_url"] as? String) ?? ""
                return CatalogCard(
                    id: id, kind: "qq-playlist", backend: "qq",
                    title: NativeLyricsCrypto.decodeEntities((basic["title"] as? String) ?? ""),
                    subtitle: "by \(NativeLyricsCrypto.decodeEntities(nick))",
                    description: nil, badge: "精选歌单",
                    artworkUrl: Self.upgradeHttps(pic),
                    trackCount: nil, appleMusicUrl: nil
                )
            }
            if !items.isEmpty {
                shelves.append(CatalogShelf(
                    id: "qq-rec-playlists", title: "QQ 音乐 · 为你推荐歌单", subtitle: "广场高赞精选歌单",
                    layout: "hero", items: items, tracks: nil
                ))
            }
        }

        if let list = ((json["hot_songs"] as? [String: Any])?["data"] as? [String: Any])?["songInfoList"] as? [[String: Any]] {
            let tracks = list.prefix(12).compactMap { Self.parseSong($0) }
            if !tracks.isEmpty {
                shelves.append(CatalogShelf(
                    id: "qq-hot-songs", title: "巅峰热歌榜精选", subtitle: "手机直连播放并匹配 QRC 逐字歌词",
                    layout: "tracks", items: nil, tracks: tracks
                ))
            }
        }

        if let groups = ((json["toplist_all"] as? [String: Any])?["data"] as? [String: Any])?["group"] as? [[String: Any]] {
            var charts: [CatalogCard] = []
            for group in groups {
                for item in (group["toplist"] as? [[String: Any]]) ?? [] {
                    guard let topId = item["topId"] else { continue }
                    let pic = (item["frontPicUrl"] as? String) ?? (item["headPicUrl"] as? String) ?? ""
                    let sub = (item["updateTips"] as? String) ?? (item["period"] as? String) ?? "巅峰榜"
                    charts.append(CatalogCard(
                        id: "\(topId)", kind: "qq-toplist", backend: "qq",
                        title: NativeLyricsCrypto.decodeEntities((item["title"] as? String) ?? ""),
                        subtitle: NativeLyricsCrypto.decodeEntities(sub),
                        description: nil, badge: "巅峰榜",
                        artworkUrl: Self.upgradeHttps(pic),
                        trackCount: nil, appleMusicUrl: nil
                    ))
                    if charts.count >= 12 { break }
                }
                if charts.count >= 12 { break }
            }
            if !charts.isEmpty {
                shelves.append(CatalogShelf(
                    id: "qq-toplists", title: "QQ 音乐巅峰榜", subtitle: "热歌榜 · 新歌榜 · 飙升榜 · 流行指数榜",
                    layout: "cards", items: charts, tracks: nil
                ))
            }
        }

        if let list = ((json["new_albums"] as? [String: Any])?["data"] as? [String: Any])?["albums"] as? [[String: Any]] {
            let items = list.prefix(12).compactMap { item -> CatalogCard? in
                let mid = ((item["mid"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !mid.isEmpty else { return nil }
                let singers = ((item["singers"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }.joined(separator: " / ")
                return CatalogCard(
                    id: mid, kind: "qq-album", backend: "qq",
                    title: NativeLyricsCrypto.decodeEntities((item["name"] as? String) ?? ""),
                    subtitle: NativeLyricsCrypto.decodeEntities(singers.isEmpty ? "QQ 音乐新碟" : singers),
                    description: nil, badge: "新碟",
                    artworkUrl: Self.albumCover(mid),
                    trackCount: nil, appleMusicUrl: nil
                )
            }
            if !items.isEmpty {
                shelves.append(CatalogShelf(
                    id: "qq-new-albums", title: "新碟首发", subtitle: "QQ 音乐最新发行专辑",
                    layout: "cards", items: items, tracks: nil
                ))
            }
        }

        return shelves
    }

    func searchCatalog(query: String, scope: SearchEntityScope = .all) async -> CatalogSearchBucket {
        await searchCatalogWithStatus(query: query, scope: scope).bucket
    }

    func searchCatalogWithStatus(query: String, scope: SearchEntityScope = .all) async -> CatalogSearchSourceUpdate {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            return CatalogSearchSourceUpdate(
                platform: .qq,
                bucket: CatalogSearchBucket(songs: [], playlists: [], albums: [], artists: []),
                succeeded: true,
                errorMessage: nil
            )
        }
        let cookie = savedCookie()
        let deadline = Date().addingTimeInterval(8.0)

        var songs: [TrackItem] = []
        var artists: [CatalogCard] = []
        var albums: [CatalogCard] = []
        var playlists: [CatalogCard] = []
        var anySuccess = false
        var firstError: String?

        // 仅在存在已登录 Cookie 时先尝试桌面端 musicu 聚合搜索（仅拼装本次 scope 需要的子请求，不浪费非展示实体）
        if !cookie.isEmpty {
            var body: [String: Any] = [
                "s_song": ["module": "music.search.SearchCgiService", "method": "DoSearchForQQMusicDesktop", "param": ["query": q, "search_type": 0, "num_per_page": 20, "page_num": 1, "grp": 1]],
            ]
            if scope.includesArtists {
                body["s_art"] = ["module": "music.search.SearchCgiService", "method": "DoSearchForQQMusicDesktop", "param": ["query": q, "search_type": 1, "num_per_page": 8, "page_num": 1]]
            }
            if scope.includesAlbums {
                body["s_alb"] = ["module": "music.search.SearchCgiService", "method": "DoSearchForQQMusicDesktop", "param": ["query": q, "search_type": 2, "num_per_page": 10, "page_num": 1, "grp": 1]]
            }
            if scope.includesPlaylists {
                body["s_pl"] = ["module": "music.search.SearchCgiService", "method": "DoSearchForQQMusicDesktop", "param": ["query": q, "search_type": 3, "num_per_page": 10, "page_num": 1]]
            }
            do {
                let json = try await qqMusicu(body, cookie: cookie, timeout: 5)
                anySuccess = true
                songs = Self.parseSearchSongsPayload(json)
                if scope.includesArtists { artists = Self.parseSearchArtistsPayload(json) }
                if scope.includesAlbums { albums = Self.parseSearchAlbumsPayload(json) }
                if scope.includesPlaylists { playlists = Self.parseSearchPlaylistsPayload(json) }
            } catch {
                if error is CancellationError {
                    return CatalogSearchSourceUpdate(platform: .qq, bucket: CatalogSearchBucket(songs: [], playlists: [], albums: [], artists: []), succeeded: false, errorMessage: nil)
                }
                firstError = error.localizedDescription
            }
        }

        // 仅对本次 scope 需要且尚未拿到的分桶并发拉取 shc6/shc 公开通道；在创建 async let 前冻结不可变快照消除并发捕获警告
        let needSongs = scope.includesSongs && songs.isEmpty
        let needArtists = scope.includesArtists && artists.isEmpty
        let needAlbums = scope.includesAlbums && albums.isEmpty
        let needPlaylists = scope.includesPlaylists && playlists.isEmpty

        if needSongs || needArtists || needAlbums || needPlaylists {
            let existingSongs = songs
            let existingArtists = artists
            let existingAlbums = albums
            let existingPlaylists = playlists

            async let pubSongs: (items: [TrackItem], succeeded: Bool, error: String?) = needSongs
                ? fetchPublicSearchSongs(query: q, deadline: deadline)
                : (existingSongs, true, nil)
            async let pubArtists: (items: [CatalogCard], succeeded: Bool, error: String?) = needArtists
                ? fetchPublicSearchArtists(query: q, deadline: deadline)
                : (existingArtists, true, nil)
            async let pubAlbums: (items: [CatalogCard], succeeded: Bool, error: String?) = needAlbums
                ? fetchPublicSearchAlbums(query: q, deadline: deadline)
                : (existingAlbums, true, nil)
            async let pubPlaylists: (items: [CatalogCard], succeeded: Bool, error: String?) = needPlaylists
                ? fetchPublicSearchPlaylists(query: q, deadline: deadline)
                : (existingPlaylists, true, nil)

            let (rSongs, rArtists, rAlbums, rPlaylists) = await (pubSongs, pubArtists, pubAlbums, pubPlaylists)
            if needSongs {
                songs = rSongs.items
                if rSongs.succeeded { anySuccess = true } else if firstError == nil { firstError = rSongs.error }
            }
            if needArtists {
                artists = rArtists.items
                if rArtists.succeeded { anySuccess = true } else if firstError == nil { firstError = rArtists.error }
            }
            if needAlbums {
                albums = rAlbums.items
                if rAlbums.succeeded { anySuccess = true } else if firstError == nil { firstError = rAlbums.error }
            }
            if needPlaylists {
                playlists = rPlaylists.items
                if rPlaylists.succeeded { anySuccess = true } else if firstError == nil { firstError = rPlaylists.error }
            }
        }

        return CatalogSearchSourceUpdate(
            platform: .qq,
            bucket: CatalogSearchBucket(songs: songs, playlists: playlists, albums: albums, artists: artists),
            succeeded: anySuccess,
            errorMessage: anySuccess ? nil : (firstError ?? "QQ 音乐搜索请求失败")
        )
    }

    private func fetchPublicSearchSongs(query q: String, deadline: Date) async -> (items: [TrackItem], succeeded: Bool, error: String?) {
        var urls: [URL] = []
        for host in Self.publicSearchHosts {
            if let u = Self.buildSearchURL(host: host, path: "/soso/fcgi-bin/client_search_cp", query: [
                ("new_json", "1"), ("p", "1"), ("n", "20"), ("w", q),
                ("format", "json"), ("inCharset", "utf8"), ("outCharset", "utf-8"),
            ]) {
                urls.append(u)
            }
        }
        if let legacy = Self.buildSearchURL(host: Self.publicSearchHosts[0], path: "/soso/fcgi-bin/search_for_qq_cp", query: [
            ("format", "json"), ("p", "1"), ("n", "20"), ("w", q),
            ("inCharset", "utf8"), ("outCharset", "utf-8"),
        ]) {
            urls.append(legacy)
        }
        var lastError: String?
        for url in urls {
            if Task.isCancelled { return ([], false, nil) }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0.3 { break }
            switch await fetchPublicJSONResult(url: url, timeout: min(4.5, remaining)) {
            case .success(let obj):
                let parsed = Self.parseSearchSongsPayload(obj)
                // 正常返回有效 JSON（code == 0 且无命中）属于确认无匹配，不再把其余镜像顺序打满
                if !parsed.isEmpty || ((obj["code"] as? Int) ?? 0) == 0 {
                    return (parsed, true, nil)
                }
            case .failure(let err):
                if err is CancellationError { return ([], false, nil) }
                lastError = err.localizedDescription
            }
        }
        return ([], false, lastError)
    }

    private func fetchPublicSearchArtists(query q: String, deadline: Date) async -> (items: [CatalogCard], succeeded: Bool, error: String?) {
        var lastError: String?
        var confirmedValidResponse = false
        for host in Self.publicSearchHosts {
            if Task.isCancelled { return ([], false, nil) }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0.3 { break }
            guard let url = Self.buildSearchURL(host: host, path: "/soso/fcgi-bin/client_search_cp", query: [
                ("new_json", "1"), ("t", "9"), ("p", "1"), ("n", "8"), ("w", q),
                ("format", "json"), ("inCharset", "utf8"), ("outCharset", "utf-8"),
            ]) else { continue }
            switch await fetchPublicJSONResult(url: url, timeout: min(4.5, remaining)) {
            case .success(let obj):
                confirmedValidResponse = true
                let parsed = Self.parseSearchArtistsPayload(obj)
                if !parsed.isEmpty { return (parsed, true, nil) }
                // 首选公开主机已正常返回有效 JSON，若无艺人匹配直接尝试一次轻量 smartbox 联想即可，不必重试第二镜像
                break
            case .failure(let err):
                if err is CancellationError { return ([], false, nil) }
                lastError = err.localizedDescription
            }
            if confirmedValidResponse { break }
        }
        // 二级兜底：smartbox_new.fcg 艺人联想接口（仅在预算内执行）
        let remaining = deadline.timeIntervalSinceNow
        if !Task.isCancelled, remaining > 0.3,
           let smartURL = Self.buildSearchURL(host: "c.y.qq.com", path: "/splcloud/fcgi-bin/smartbox_new.fcg", query: [
               ("format", "json"), ("inCharset", "utf8"), ("outCharset", "utf-8"), ("key", q),
           ]) {
            switch await fetchPublicJSONResult(url: smartURL, timeout: min(3.5, remaining)) {
            case .success(let obj):
                return (Self.parseSearchArtistsPayload(obj), true, nil)
            case .failure(let err):
                if !confirmedValidResponse { lastError = err.localizedDescription }
            }
        }
        return ([], confirmedValidResponse, confirmedValidResponse ? nil : lastError)
    }

    private func fetchPublicSearchAlbums(query q: String, deadline: Date) async -> (items: [CatalogCard], succeeded: Bool, error: String?) {
        var lastError: String?
        for host in Self.publicSearchHosts {
            if Task.isCancelled { return ([], false, nil) }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0.3 { break }
            guard let url = Self.buildSearchURL(host: host, path: "/soso/fcgi-bin/client_search_cp", query: [
                ("new_json", "1"), ("t", "8"), ("p", "1"), ("n", "10"), ("w", q),
                ("format", "json"), ("inCharset", "utf8"), ("outCharset", "utf-8"),
            ]) else { continue }
            switch await fetchPublicJSONResult(url: url, timeout: min(4.5, remaining)) {
            case .success(let obj):
                let parsed = Self.parseSearchAlbumsPayload(obj)
                if !parsed.isEmpty || ((obj["code"] as? Int) ?? 0) == 0 {
                    return (parsed, true, nil)
                }
            case .failure(let err):
                if err is CancellationError { return ([], false, nil) }
                lastError = err.localizedDescription
            }
        }
        return ([], false, lastError)
    }

    private func fetchPublicSearchPlaylists(query q: String, deadline: Date) async -> (items: [CatalogCard], succeeded: Bool, error: String?) {
        var lastError: String?
        for host in Self.publicSearchHosts {
            if Task.isCancelled { return ([], false, nil) }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0.3 { break }
            guard let url = Self.buildSearchURL(host: host, path: "/soso/fcgi-bin/client_music_search_songlist", query: [
                ("remoteplace", "txt.yqq.playlist"),
                ("query", q),
                ("page_no", "0"),
                ("num_per_page", "10"),
                ("inCharset", "utf8"),
                ("outCharset", "utf-8"),
                ("format", "json"),
            ]) else { continue }
            switch await fetchPublicJSONResult(url: url, timeout: min(4.5, remaining)) {
            case .success(let obj):
                let parsed = Self.parseSearchPlaylistsPayload(obj)
                if !parsed.isEmpty || ((obj["code"] as? Int) ?? 0) == 0 {
                    return (parsed, true, nil)
                }
            case .failure(let err):
                if err is CancellationError { return ([], false, nil) }
                lastError = err.localizedDescription
            }
        }
        return ([], false, lastError)
    }

    private func fetchPublicJSONResult(url: URL, timeout: TimeInterval = 5) async -> Result<[String: Any], Error> {
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
        req.setValue(Self.referer, forHTTPHeaderField: "Referer")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else {
                return .failure(URLError(.badServerResponse))
            }
            guard (200...299).contains(http.statusCode) else {
                return .failure(NSError(domain: "GlowMusic", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "QQ 搜索返回 HTTP \(http.statusCode)"]))
            }
            guard let obj = Self.decodeQQJSONObject(from: data) else {
                return .failure(URLError(.cannotParseResponse))
            }
            return .success(obj)
        } catch {
            return .failure(error)
        }
    }

    private func fetchPublicJSON(url: URL, timeout: TimeInterval = 6) async -> [String: Any]? {
        try? await fetchPublicJSONResult(url: url, timeout: timeout).get()
    }

    private static func buildSearchURL(host: String, path: String, query: [(String, String)]) -> URL? {
        var comp = URLComponents()
        comp.scheme = "https"
        comp.host = host
        comp.path = path
        comp.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        return comp.url
    }

    static func decodeQQJSONObject(from data: Data) -> [String: Any]? {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return obj
        }
        guard var text = NativeLyricsCrypto.decodeTextUTF8OrGBK(data)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        // 兼容偶发 JSONP 包装 callback({...})
        if !text.hasPrefix("{"),
           let open = text.firstIndex(of: "("),
           let close = text.lastIndex(of: ")"),
           open < close {
            text = String(text[text.index(after: open)..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let utf8 = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: utf8) as? [String: Any]
    }

    private static func cleanSearchText(_ raw: String) -> String {
        let stripped = raw.replacingOccurrences(of: #"</?em>"#, with: "", options: [.regularExpression, .caseInsensitive])
        return NativeLyricsCrypto.decodeEntities(stripped).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func parseSearchSongsPayload(_ root: [String: Any]) -> [TrackItem] {
        let list =
            ((((root["s_song"] as? [String: Any])?["data"] as? [String: Any])?["body"] as? [String: Any])?["song"] as? [String: Any])?["list"] as? [[String: Any]]
            ?? ((root["data"] as? [String: Any])?["song"] as? [String: Any])?["list"] as? [[String: Any]]
            ?? []
        return list.compactMap { Self.parseSong($0) }
    }

    static func parseSearchArtistsPayload(_ root: [String: Any]) -> [CatalogCard] {
        let list =
            ((((root["s_art"] as? [String: Any])?["data"] as? [String: Any])?["body"] as? [String: Any])?["singer"] as? [String: Any])?["list"] as? [[String: Any]]
            ?? ((root["data"] as? [String: Any])?["singer"] as? [String: Any])?["list"] as? [[String: Any]]
            ?? ((root["data"] as? [String: Any])?["singer"] as? [String: Any])?["itemlist"] as? [[String: Any]]
            ?? []
        var seen = Set<String>()
        return list.compactMap { v -> CatalogCard? in
            let mid = ((v["singerMID"] as? String) ?? (v["singerMid"] as? String) ?? (v["singer_mid"] as? String) ?? (v["mid"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !mid.isEmpty, seen.insert(mid).inserted else { return nil }
            let pic = Self.upgradeHttps((v["singerPic"] as? String) ?? (v["singer_pic"] as? String) ?? (v["pic"] as? String) ?? "")
            let name = Self.cleanSearchText((v["singerName"] as? String) ?? (v["singer_name"] as? String) ?? (v["name"] as? String) ?? "")
            guard !name.isEmpty else { return nil }
            return CatalogCard(
                id: mid, kind: "qq-artist", backend: "qq",
                title: name,
                subtitle: "QQ 音乐艺人", description: nil, badge: "艺人",
                artworkUrl: pic.isEmpty ? "https://y.gtimg.cn/music/photo_new/T001R300x300M000\(mid).jpg" : pic,
                trackCount: nil, appleMusicUrl: nil
            )
        }
    }

    static func parseSearchAlbumsPayload(_ root: [String: Any]) -> [CatalogCard] {
        let list =
            ((((root["s_alb"] as? [String: Any])?["data"] as? [String: Any])?["body"] as? [String: Any])?["album"] as? [String: Any])?["list"] as? [[String: Any]]
            ?? ((root["data"] as? [String: Any])?["album"] as? [String: Any])?["list"] as? [[String: Any]]
            ?? ((root["data"] as? [String: Any])?["album"] as? [String: Any])?["itemlist"] as? [[String: Any]]
            ?? []
        var seen = Set<String>()
        return list.compactMap { v -> CatalogCard? in
            let mid = ((v["albumMID"] as? String) ?? (v["mid"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !mid.isEmpty, seen.insert(mid).inserted else { return nil }
            let pic = Self.upgradeHttps((v["albumPic"] as? String) ?? (v["pic"] as? String) ?? "")
            let title = Self.cleanSearchText((v["albumName"] as? String) ?? (v["name"] as? String) ?? "")
            guard !title.isEmpty else { return nil }
            let singer = Self.cleanSearchText((v["singerName"] as? String) ?? (v["singer"] as? String) ?? "")
            return CatalogCard(
                id: mid, kind: "qq-album", backend: "qq",
                title: title,
                subtitle: singer.isEmpty ? "QQ 音乐专辑" : singer,
                description: nil, badge: "专辑",
                artworkUrl: pic.isEmpty ? Self.albumCover(mid) : pic,
                trackCount: nil, appleMusicUrl: nil
            )
        }
    }

    static func parseSearchPlaylistsPayload(_ root: [String: Any]) -> [CatalogCard] {
        let list =
            ((((root["s_pl"] as? [String: Any])?["data"] as? [String: Any])?["body"] as? [String: Any])?["songlist"] as? [String: Any])?["list"] as? [[String: Any]]
            ?? (root["data"] as? [String: Any])?["list"] as? [[String: Any]]
            ?? []
        var seen = Set<String>()
        return list.compactMap { v -> CatalogCard? in
            guard let idVal = v["dissid"] else { return nil }
            let id = "\(idVal)".trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, seen.insert(id).inserted else { return nil }
            let title = Self.cleanSearchText((v["dissname"] as? String) ?? "")
            guard !title.isEmpty else { return nil }
            let creator = Self.cleanSearchText(((v["creator"] as? [String: Any])?["name"] as? String) ?? "")
            return CatalogCard(
                id: id, kind: "qq-playlist", backend: "qq",
                title: title,
                subtitle: creator.isEmpty ? "QQ 歌单" : creator,
                description: nil, badge: "歌单",
                artworkUrl: Self.upgradeHttps((v["imgurl"] as? String) ?? ""),
                trackCount: nil, appleMusicUrl: nil
            )
        }
    }

    func fetchDetail(kind: String, id: String, titleHint: String = "") async throws -> CatalogDetail {
        let cookie = savedCookie()

        if kind == "qq-toplist" {
            let topId = Int(id) ?? 26
            let json = try await qqMusicu([
                "top": ["module": "musicToplist.ToplistInfoServer", "method": "GetDetail", "param": ["topId": topId, "offset": 0, "num": 60]],
            ], cookie: cookie)
            let topData = ((json["top"] as? [String: Any])?["data"] as? [String: Any]) ?? [:]
            let meta = (topData["data"] as? [String: Any]) ?? [:]
            let tracks = ((topData["songInfoList"] as? [[String: Any]]) ?? []).compactMap { Self.parseSong($0) }
            let pic = (meta["frontPicUrl"] as? String) ?? (meta["headPicUrl"] as? String) ?? ""
            return CatalogDetail(
                id: id, kind: "qq-toplist", backend: "qq",
                title: NativeLyricsCrypto.decodeEntities((meta["title"] as? String) ?? (titleHint.isEmpty ? "QQ 巅峰榜" : titleHint)),
                subtitle: NativeLyricsCrypto.decodeEntities((meta["titleDetail"] as? String) ?? "QQ 音乐巅峰榜"),
                description: NativeLyricsCrypto.decodeEntities((meta["intro"] as? String) ?? ""),
                artworkUrl: Self.upgradeHttps(pic), tracks: tracks
            )
        }

        if kind == "qq-album" {
            let json = try await qqMusicu([
                "info": ["module": "music.musichallAlbum.AlbumInfoServer", "method": "GetAlbumDetail", "param": ["albumMid": id]],
                "songs": ["module": "music.musichallAlbum.AlbumSongList", "method": "GetAlbumSongList", "param": ["albumMid": id, "begin": 0, "num": 80]],
            ], cookie: cookie)
            let infoData = ((json["info"] as? [String: Any])?["data"] as? [String: Any]) ?? [:]
            let basic = (infoData["basicInfo"] as? [String: Any]) ?? [:]
            let art = Self.albumCover(id)
            let singers = (((infoData["singer"] as? [String: Any])?["singerList"] as? [[String: Any]]) ?? [])
                .compactMap { $0["name"] as? String }.joined(separator: " / ")
            let list = (((json["songs"] as? [String: Any])?["data"] as? [String: Any])?["songList"] as? [[String: Any]]) ?? []
            let tracks = list.compactMap { Self.parseSong(($0["songInfo"] as? [String: Any]) ?? $0, fallbackArt: art) }
            return CatalogDetail(
                id: id, kind: "qq-album", backend: "qq",
                title: NativeLyricsCrypto.decodeEntities((basic["albumName"] as? String) ?? (titleHint.isEmpty ? "QQ 音乐专辑" : titleHint)),
                subtitle: NativeLyricsCrypto.decodeEntities(singers.isEmpty ? "QQ 音乐专辑" : singers),
                description: NativeLyricsCrypto.decodeEntities((basic["desc"] as? String) ?? ""),
                artworkUrl: art, tracks: tracks
            )
        }

        if kind == "qq-artist" {
            let json = try await qqMusicu([
                "songs": ["module": "musichall.song_list_server", "method": "GetSingerSongList", "param": ["singerMid": id, "begin": 0, "num": 50, "order": 1]],
            ], cookie: cookie)
            let list = (((json["songs"] as? [String: Any])?["data"] as? [String: Any])?["songList"] as? [[String: Any]]) ?? []
            let tracks = list.compactMap { Self.parseSong(($0["songInfo"] as? [String: Any]) ?? $0) }
            return CatalogDetail(
                id: id, kind: "qq-artist", backend: "qq",
                title: titleHint.isEmpty ? "QQ 音乐艺人" : titleHint,
                subtitle: "QQ 音乐艺人 · \(tracks.count) 首热门歌曲",
                description: "",
                artworkUrl: "https://y.gtimg.cn/music/photo_new/T001R500x500M000\(id).jpg",
                tracks: tracks
            )
        }

        // qq-playlist
        let disstid = Int64(id) ?? 0
        let firstJson = try await qqMusicu([
            "pl": ["module": "music.srfDissInfo.aiDissInfo", "method": "uniform_get_Dissinfo", "param": ["disstid": disstid, "userinfo": 1, "tag": 1, "song_begin": 0, "song_num": 100]],
        ], cookie: cookie)
        let plData = ((firstJson["pl"] as? [String: Any])?["data"] as? [String: Any]) ?? [:]
        let dir = (plData["dirinfo"] as? [String: Any]) ?? [:]
        let tracks = ((plData["songlist"] as? [[String: Any]]) ?? []).compactMap { Self.parseSong($0) }
        let nick = ((dir["creator"] as? [String: Any])?["nick"] as? String) ?? "QQ 音乐歌单"
        return CatalogDetail(
            id: id, kind: "qq-playlist", backend: "qq",
            title: NativeLyricsCrypto.decodeEntities((dir["title"] as? String) ?? (titleHint.isEmpty ? "QQ 歌单" : titleHint)),
            subtitle: "\(NativeLyricsCrypto.decodeEntities(nick)) · \(tracks.count) 首歌曲",
            description: NativeLyricsCrypto.decodeEntities((dir["desc"] as? String) ?? ""),
            artworkUrl: Self.upgradeHttps((dir["picurl"] as? String) ?? ""),
            tracks: tracks
        )
    }

    // MARK: - Artist Profile, Album Profile & Account Library / Favorite Sync

    /// 轻量智能联想（对繁体/英文别名如「周杰倫」「Jay Chou」「太阳之子」匹配度极高）
    private func fetchSmartboxCards(query: String) async -> (artists: [CatalogCard], albums: [CatalogCard]) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty,
              let smartURL = Self.buildSearchURL(host: "c.y.qq.com", path: "/splcloud/fcgi-bin/smartbox_new.fcg", query: [
                  ("format", "json"), ("inCharset", "utf8"), ("outCharset", "utf-8"), ("key", q),
              ]) else {
            return ([], [])
        }
        guard case .success(let obj) = await fetchPublicJSONResult(url: smartURL, timeout: 4.5) else {
            return ([], [])
        }
        return (Self.parseSearchArtistsPayload(obj), Self.parseSearchAlbumsPayload(obj))
    }

    func fetchArtistProfile(
        mid: String,
        nameHint: String = "",
        requireReliableMatch: Bool = false
    ) async throws -> ArtistProfile {
        let cookie = savedCookie()
        var resolvedMid = mid.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedMid.isEmpty {
            let rawQ = nameHint.trimmingCharacters(in: .whitespacesAndNewlines)
            let q = NativeLyricsCrypto.convertChineseScript(rawQ, mode: .simplified, protectJapanese: false)
            if !q.isEmpty {
                let normQ = AppleCatalogService.normalizeMatchToken(rawQ)
                // 优先用轻量 smartbox_new.fcg（毫秒级命中繁简名与官方英文别名，如「周杰倫」「Jay Chou」-> 周杰伦）
                let smart = await fetchSmartboxCards(query: q)
                if let exactSmart = smart.artists.first(where: {
                    AppleCatalogService.normalizeMatchToken($0.title) == normQ
                }) {
                    resolvedMid = exactSmart.id
                } else if let firstSmart = smart.artists.first,
                          rawQ.unicodeScalars.allSatisfy({ $0.isASCII }) {
                    // 纯英文别名（如 Jay Chou）在 QQ smartbox 首位即官方对应艺人
                    resolvedMid = firstSmart.id
                }

                if resolvedMid.isEmpty {
                    let outcome = await searchCatalogWithStatus(query: q, scope: .songsAndArtists)
                    if !outcome.succeeded {
                        throw NSError(domain: "GlowMusic", code: 503, userInfo: [NSLocalizedDescriptionKey: outcome.errorMessage ?? "无法连接 QQ 音乐，请检查网络后重试"])
                    }
                    if let exact = outcome.bucket.artists?.first(where: {
                        AppleCatalogService.normalizeMatchToken($0.title) == normQ
                    }) {
                        resolvedMid = exact.id
                    } else if !requireReliableMatch, let fallback = outcome.bucket.artists?.first {
                        resolvedMid = fallback.id
                    }
                }
            }
        }
        guard !resolvedMid.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到该 QQ 音乐艺人信息"])
        }

        let json = try await qqMusicu([
            "songs": [
                "module": "musichall.song_list_server",
                "method": "GetSingerSongList",
                "param": ["singerMid": resolvedMid, "begin": 0, "num": 50, "order": 1],
            ],
            "albums": [
                "module": "music.musichallAlbum.AlbumListServer",
                "method": "GetAlbumList",
                "param": ["singerMid": resolvedMid, "begin": 0, "num": 50, "order": 0],
            ],
            "detail": [
                "module": "music.musichallSinger.SingerInfoInter",
                "method": "GetSingerDetail",
                "param": ["singer_mids": [resolvedMid], "pic": 1, "group_singer": 1, "wiki_singer": 1, "ex_singer": 1, "basic_singer": 1],
            ],
        ], cookie: cookie, webMode: true)

        let songList = (((json["songs"] as? [String: Any])?["data"] as? [String: Any])?["songList"] as? [[String: Any]]) ?? []
        let topSongs = songList.compactMap { Self.parseSong(($0["songInfo"] as? [String: Any]) ?? $0) }

        let singerInfoList = (((json["detail"] as? [String: Any])?["data"] as? [String: Any])?["singer_list"] as? [[String: Any]]) ?? []
        let singerInfo = singerInfoList.first ?? [:]
        let basicInfo = (singerInfo["basic_info"] as? [String: Any]) ?? [:]
        let exInfo = (singerInfo["ex_info"] as? [String: Any]) ?? [:]
        let picInfo = (singerInfo["pic"] as? [String: Any]) ?? [:]

        let resolvedName = NativeLyricsCrypto.decodeEntities(
            (basicInfo["name"] as? String)
                ?? (nameHint.isEmpty ? (topSongs.first?.artist ?? "QQ 音乐艺人") : nameHint)
        )
        let heroPic = Self.upgradeHttps((picInfo["pic"] as? String) ?? "")
            .replacingOccurrences(of: "T001R300x300", with: "T001R800x800")
        let finalHero = heroPic.isEmpty ? "https://y.gtimg.cn/music/photo_new/T001R800x800M000\(resolvedMid).jpg" : heroPic
        let desc = NativeLyricsCrypto.decodeEntities((exInfo["desc"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let birthPlace = NativeLyricsCrypto.decodeEntities((exInfo["birth_place"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let birthday = NativeLyricsCrypto.decodeEntities((exInfo["birthday"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let genre = NativeLyricsCrypto.decodeEntities((exInfo["genre"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let rawAlbums = (((json["albums"] as? [String: Any])?["data"] as? [String: Any])?["albumList"] as? [[String: Any]]) ?? []
        let allAlbumCards: [CatalogCard] = rawAlbums.compactMap { item -> CatalogCard? in
            let amid = ((item["albumMid"] as? String) ?? (item["album_mid"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !amid.isEmpty else { return nil }
            let name = NativeLyricsCrypto.decodeEntities((item["albumName"] as? String) ?? (item["album_name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            let pub = ((item["publishDate"] as? String) ?? (item["pub_time"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let year = pub.count >= 4 ? String(pub.prefix(4)) : nil
            let dateStr = AppleCatalogService.formatChineseDate(pub)
            let albumType = NativeLyricsCrypto.decodeEntities((item["albumType"] as? String) ?? "")
            let rawSongCount = (item["totalNum"] as? Int) ?? (item["song_count"] as? Int)
            let songCount: Int? = {
                if let c = rawSongCount, c > 0 { return c }
                if albumType.lowercased() == "single" { return 1 }
                return nil
            }()
            return CatalogCard(
                id: amid,
                kind: "qq-album",
                backend: "qq",
                title: name,
                subtitle: resolvedName,
                description: albumType.isEmpty ? nil : albumType,
                badge: albumType.isEmpty ? "专辑" : albumType,
                artworkUrl: Self.albumCover(amid),
                trackCount: songCount,
                appleMusicUrl: nil,
                releaseDate: dateStr,
                releaseYear: year,
                artistId: resolvedMid
            )
        }
        let classified = AppleCatalogService.classifyArtistReleases(allAlbumCards)

        return ArtistProfile(
            id: resolvedMid,
            backend: "qq",
            name: resolvedName,
            artworkUrl: finalHero,
            originPlace: birthPlace.isEmpty ? nil : birthPlace,
            birthDate: birthday.isEmpty ? nil : birthday,
            genre: genre.isEmpty ? nil : genre,
            biography: desc.isEmpty ? nil : desc,
            latestRelease: classified.latestRelease,
            topSongs: topSongs,
            essentialAlbums: classified.essentialAlbums,
            albums: classified.albums,
            singlesAndEPs: classified.singlesAndEPs
        )
    }

    func fetchAlbumProfile(mid: String, titleHint: String = "", artistHint: String = "") async throws -> AlbumProfile {
        let cookie = savedCookie()
        var resolvedMid = mid.trimmingCharacters(in: .whitespacesAndNewlines)
        if resolvedMid.isEmpty {
            let simpTitle = NativeLyricsCrypto.convertChineseScript(titleHint, mode: .simplified, protectJapanese: false)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let simpArtist = NativeLyricsCrypto.convertChineseScript(artistHint, mode: .simplified, protectJapanese: false)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let normTitle = AppleCatalogService.normalizeMatchToken(titleHint)
            let normArtist = AppleCatalogService.normalizeMatchToken(artistHint)

            let matchAlbum: ([CatalogCard]) -> CatalogCard? = { cards in
                cards.first(where: { card in
                    let ct = AppleCatalogService.normalizeMatchToken(card.title)
                    let ca = AppleCatalogService.normalizeMatchToken(card.subtitle)
                    let titleOk = !normTitle.isEmpty && (ct == normTitle || ct.contains(normTitle) || normTitle.contains(ct))
                    let artistOk = normArtist.isEmpty || ca == normArtist || ca.contains(normArtist) || normArtist.contains(ca)
                    return titleOk && artistOk
                }) ?? cards.first(where: { card in
                    let ct = AppleCatalogService.normalizeMatchToken(card.title)
                    return !normTitle.isEmpty && ct == normTitle
                })
            }

            if !simpTitle.isEmpty {
                let smart = await fetchSmartboxCards(query: simpTitle)
                if let hit = matchAlbum(smart.albums) {
                    resolvedMid = hit.id
                }
            }
            if resolvedMid.isEmpty {
                let q = "\(simpTitle) \(simpArtist)".trimmingCharacters(in: .whitespacesAndNewlines)
                if !q.isEmpty {
                    let outcome = await searchCatalogWithStatus(query: q, scope: .all)
                    if !outcome.succeeded {
                        throw NSError(domain: "GlowMusic", code: 503, userInfo: [NSLocalizedDescriptionKey: outcome.errorMessage ?? "无法连接 QQ 音乐，请检查网络后重试"])
                    }
                    if let hit = matchAlbum(outcome.bucket.albums ?? []) {
                        resolvedMid = hit.id
                    }
                }
            }
        }
        guard !resolvedMid.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 404, userInfo: [NSLocalizedDescriptionKey: "未找到该 QQ 音乐专辑信息"])
        }

        let json = try await qqMusicu([
            "info": ["module": "music.musichallAlbum.AlbumInfoServer", "method": "GetAlbumDetail", "param": ["albumMid": resolvedMid]],
            "songs": ["module": "music.musichallAlbum.AlbumSongList", "method": "GetAlbumSongList", "param": ["albumMid": resolvedMid, "begin": 0, "num": 100]],
        ], cookie: cookie, webMode: true)

        let infoData = ((json["info"] as? [String: Any])?["data"] as? [String: Any]) ?? [:]
        let basic = (infoData["basicInfo"] as? [String: Any]) ?? [:]
        let company = (infoData["company"] as? [String: Any]) ?? [:]
        let singerList = ((infoData["singer"] as? [String: Any])?["singerList"] as? [[String: Any]]) ?? []
        let singers = singerList.compactMap { $0["name"] as? String }.joined(separator: " / ")
        let primaryArtistId = singerList.first?["mid"] as? String
        let art = "https://y.gtimg.cn/music/photo_new/T002R800x800M000\(resolvedMid).jpg"
        let list = (((json["songs"] as? [String: Any])?["data"] as? [String: Any])?["songList"] as? [[String: Any]]) ?? []
        let tracks = list.compactMap { Self.parseSong(($0["songInfo"] as? [String: Any]) ?? $0, fallbackArt: art) }

        let pubDateRaw = ((basic["publishDate"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let releaseYear = pubDateRaw.count >= 4 ? String(pubDateRaw.prefix(4)) : nil
        let releaseDate = AppleCatalogService.formatChineseDate(pubDateRaw)
        let genre = NativeLyricsCrypto.decodeEntities((basic["genre"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let label = NativeLyricsCrypto.decodeEntities((company["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let desc = NativeLyricsCrypto.decodeEntities((basic["desc"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let isHiRes = tracks.contains { $0.traits?.contains("hi-res") == true }
        let isLossless = isHiRes || tracks.contains { $0.traits?.contains("lossless") == true }

        return AlbumProfile(
            id: resolvedMid,
            backend: "qq",
            title: NativeLyricsCrypto.decodeEntities((basic["albumName"] as? String) ?? (titleHint.isEmpty ? "QQ 音乐专辑" : titleHint)),
            artist: NativeLyricsCrypto.decodeEntities(singers.isEmpty ? (artistHint.isEmpty ? "QQ 音乐艺人" : artistHint) : singers),
            artistId: primaryArtistId,
            artworkUrl: art,
            genre: genre.isEmpty ? nil : genre,
            releaseYear: releaseYear,
            releaseDate: releaseDate,
            recordLabel: label.isEmpty ? nil : label,
            copyright: label.isEmpty ? nil : "℗ \(releaseYear ?? "") \(label)",
            editorialNotes: desc.isEmpty ? nil : desc,
            isLossless: isLossless,
            isHiRes: isHiRes,
            trackCount: max(tracks.count, (basic["totalNum"] as? Int) ?? 0),
            tracks: tracks
        )
    }

    struct QQUserLibraryPayload: Sendable {
        var likedDirId: Int
        var likedDisstid: String
        var likedTracks: [TrackItem]
        var createdPlaylists: [CatalogCard]
        var collectedPlaylists: [CatalogCard]
        var isComplete: Bool
        var isCapped: Bool
    }

    /// 读取 QQ 音乐用户「我喜欢」歌单及自建/收藏歌单
    func fetchUserLibraryOverview(
        expectedAccountKey: String? = nil,
        fallbackLikedDisstid: String? = nil
    ) async throws -> QQUserLibraryPayload {
        let cookie = savedCookie()
        let normCookie = Self.normalizedCookieHeader(cookie)
        let fields = Self.parseCookieFields(normCookie)
        try Task.checkCancellation()
        if let expectedAccountKey, fields.uin != expectedAccountKey {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "QQ 音乐账号已变更"])
        }
        guard !fields.uin.isEmpty, !fields.keyst.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "请先登录 QQ 音乐账号"])
        }

        let gtk = Self.calcGtk(fields.keyst)
        var likedDisstid = ""
        var likedDirId = 201
        var created: [CatalogCard] = []
        var collected: [CatalogCard] = []

        // 0) 优先走 musicu GetUserDissList / PlaylistBaseRead（对 64 位微信 uin 和 QQ 号同样稳定可靠）
        if let uinInt = Int64(fields.uin),
           let muRes = try? await qqMusicu([
               "req": [
                   "module": "music.musicasset.PlaylistBaseRead",
                   "method": "GetPlaylistBase",
                   "param": ["uin": uinInt, "v_dirId": [201]],
               ],
           ], cookie: normCookie, timeout: 8) {
            let mapData = (((muRes["req"] as? [String: Any])?["data"] as? [String: Any])?["map_playlist"] as? [String: Any])
                ?? (((muRes["req"] as? [String: Any])?["data"] as? [String: Any])?["v_playlist"] as? [[String: Any]])?.first
            if let entry = (mapData?["201"] as? [String: Any]) ?? mapData {
                let tid = (entry["tid"] ?? entry["disstid"]).map { "\($0)" } ?? ""
                if !tid.isEmpty && tid != "0" {
                    likedDisstid = tid
                    likedDirId = 201
                }
            }
        }

        try Task.checkCancellation()
        // 1) 通过 profile_homepage 获取系统「我喜欢」的 tid（dirid == 201）及自建歌单
        if let hpURL = Self.buildSearchURL(host: "c.y.qq.com", path: "/rsc/fcgi-bin/fcg_get_profile_homepage.fcg", query: [
            ("g_tk", "\(gtk)"), ("uin", fields.uin), ("format", "json"),
            ("inCharset", "utf-8"), ("outCharset", "utf-8"), ("notice", "0"),
            ("platform", "yqq.json"), ("needNewCode", "0"), ("cid", "205360838"),
            ("ct", "20"), ("userid", fields.uin), ("reqfrom", "1"), ("reqtype", "0"),
        ]) {
            var req = URLRequest(url: hpURL, timeoutInterval: 10)
            req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
            req.setValue(Self.referer, forHTTPHeaderField: "Referer")
            req.setValue(normCookie, forHTTPHeaderField: "Cookie")
            if let (data, resp) = try? await session.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let root = Self.decodeQQJSONObject(from: data),
               let d = root["data"] as? [String: Any] {
                if likedDisstid.isEmpty, let mymusic = d["mymusic"] as? [[String: Any]] {
                    for entry in mymusic {
                        let idStr = entry["id"].map { "\($0)" } ?? ""
                        let title = NativeLyricsCrypto.decodeEntities((entry["title"] as? String) ?? "")
                        if !idStr.isEmpty && idStr != "0" && (title.contains("喜欢") || (entry["type"] as? Int) == 1) {
                            likedDisstid = idStr
                            break
                        }
                    }
                }
                if let mydiss = (d["mydiss"] as? [String: Any])?["list"] as? [[String: Any]] {
                    for item in mydiss {
                        let tid = item["dissid"].map { "\($0)" } ?? ""
                        let dirid = (item["dirid"] as? Int) ?? 0
                        let title = NativeLyricsCrypto.decodeEntities((item["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let pic = Self.upgradeHttps((item["picurl"] as? String) ?? "")
                        let sub = NativeLyricsCrypto.decodeEntities((item["subtitle"] as? String) ?? "")
                        if dirid == 201 {
                            if likedDisstid.isEmpty && !tid.isEmpty && tid != "0" { likedDisstid = tid }
                            likedDirId = 201
                            continue
                        }
                        guard !tid.isEmpty, tid != "0", !title.isEmpty else { continue }
                        created.append(CatalogCard(
                            id: tid, kind: "qq-playlist", backend: "qq",
                            title: title, subtitle: sub.isEmpty ? "自建歌单" : sub,
                            description: nil, badge: "自建", artworkUrl: pic,
                            trackCount: nil, appleMusicUrl: nil
                        ))
                    }
                }
            }
        }

        try Task.checkCancellation()
        // 2) 兜底：通过 fcg_user_created_diss 补齐自建歌单与系统「我喜欢」
        if likedDisstid.isEmpty || created.isEmpty {
            if let createdURL = Self.buildSearchURL(host: "c.y.qq.com", path: "/rsc/fcgi-bin/fcg_user_created_diss", query: [
                ("hostuin", fields.uin), ("sin", "0"), ("size", "60"),
                ("g_tk", "\(gtk)"), ("format", "json"), ("inCharset", "utf8"),
                ("outCharset", "utf-8"), ("platform", "yqq.json"), ("needNewCode", "0"),
            ]) {
                var req = URLRequest(url: createdURL, timeoutInterval: 10)
                req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
                req.setValue(Self.referer, forHTTPHeaderField: "Referer")
                req.setValue(normCookie, forHTTPHeaderField: "Cookie")
                if let (data, resp) = try? await session.data(for: req),
                   (resp as? HTTPURLResponse)?.statusCode == 200,
                   let root = Self.decodeQQJSONObject(from: data),
                   let list = (root["data"] as? [String: Any])?["disslist"] as? [[String: Any]] {
                    for item in list {
                        let tid = item["tid"].map { "\($0)" } ?? ""
                        let dirid = (item["dirid"] as? Int) ?? 0
                        let name = NativeLyricsCrypto.decodeEntities((item["diss_name"] as? String) ?? "")
                        let count = (item["song_cnt"] as? Int) ?? 0
                        let pic = Self.upgradeHttps((item["diss_cover"] as? String) ?? "")
                        if dirid == 201 || name == "我喜欢" {
                            if likedDisstid.isEmpty && !tid.isEmpty && tid != "0" { likedDisstid = tid }
                            likedDirId = dirid > 0 ? dirid : 201
                            continue
                        }
                        guard !tid.isEmpty, tid != "0", !name.isEmpty else { continue }
                        if !created.contains(where: { $0.id == tid }) {
                            created.append(CatalogCard(
                                id: tid, kind: "qq-playlist", backend: "qq",
                                title: name, subtitle: "\(count) 首 · 自建歌单",
                                description: nil, badge: "自建", artworkUrl: pic,
                                trackCount: count, appleMusicUrl: nil
                            ))
                        }
                    }
                }
            }
        }

        try Task.checkCancellation()
        // 3) 读取收藏歌单
        if let colURL = Self.buildSearchURL(host: "c.y.qq.com", path: "/fav/fcgi-bin/fcg_get_profile_order_asset.fcg", query: [
            ("g_tk", "\(gtk)"), ("uin", fields.uin), ("format", "json"),
            ("inCharset", "utf8"), ("outCharset", "utf-8"), ("platform", "yqq.json"),
            ("needNewCode", "0"), ("cid", "205360956"), ("userid", fields.uin),
            ("reqtype", "3"), ("sin", "0"), ("ein", "50"),
        ]) {
            var req = URLRequest(url: colURL, timeoutInterval: 10)
            req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
            req.setValue(Self.referer, forHTTPHeaderField: "Referer")
            req.setValue(normCookie, forHTTPHeaderField: "Cookie")
            if let (data, resp) = try? await session.data(for: req),
               (resp as? HTTPURLResponse)?.statusCode == 200,
               let root = Self.decodeQQJSONObject(from: data),
               let list = (root["data"] as? [String: Any])?["cdlist"] as? [[String: Any]] {
                for item in list {
                    let tid = item["dissid"].map { "\($0)" } ?? ""
                    let name = NativeLyricsCrypto.decodeEntities((item["dissname"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !tid.isEmpty, tid != "0", !name.isEmpty else { continue }
                    let count = (item["songnum"] as? Int) ?? 0
                    let nick = NativeLyricsCrypto.decodeEntities((item["nickname"] as? String) ?? "")
                    let pic = Self.upgradeHttps((item["logo"] as? String) ?? "")
                    collected.append(CatalogCard(
                        id: tid, kind: "qq-playlist", backend: "qq",
                        title: name,
                        subtitle: nick.isEmpty ? "\(count) 首 · 收藏歌单" : "by \(nick) · \(count) 首",
                        description: nil, badge: "收藏", artworkUrl: pic,
                        trackCount: count, appleMusicUrl: nil
                    ))
                }
            }
        }

        // 兜底：若 c.y.qq.com 老接口短时未返回 dirid=201，则复用同账号已缓存的 likedDisstid 直连 musicu 拉全量曲目
        if likedDisstid.isEmpty,
           let cachedId = fallbackLikedDisstid?.trimmingCharacters(in: .whitespacesAndNewlines),
           let tidInt = Int64(cachedId), tidInt > 0 {
            likedDisstid = cachedId
        }

        try Task.checkCancellation()
        // 4) 拉取「我喜欢」全量曲目列表（分页读取，保留原序与重复项，取消 300 首限制，并精确记录分页完整度）
        var likedTracks: [TrackItem] = []
        var isComplete = false
        var isCapped = false
        if !likedDisstid.isEmpty, let tidInt = Int64(likedDisstid), tidInt > 0 {
            let pageRes = try await fetchPlaylistTracksPaginated(disstid: tidInt, cookie: normCookie, maxTracks: 5000)
            likedTracks = pageRes.tracks
            isComplete = pageRes.isComplete
            isCapped = pageRes.isCapped
        }

        guard (Int64(likedDisstid) ?? 0) > 0 || !created.isEmpty || !collected.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 502, userInfo: [NSLocalizedDescriptionKey: "未读取到 QQ 音乐资料库，请稍后重试"])
        }
        return QQUserLibraryPayload(
            likedDirId: likedDirId,
            likedDisstid: likedDisstid,
            likedTracks: likedTracks,
            createdPlaylists: created,
            collectedPlaylists: collected,
            isComplete: isComplete,
            isCapped: isCapped
        )
    }

    /// 写入超时只回读一页。未读完时只能确认命中，不能确认取消。
    func favoriteStatus(origin: TrackOrigin, disstid: String, accountKey: String) async throws -> RemoteFavoriteState {
        let cookie = Self.normalizedCookieHeader(savedCookie())
        let fields = Self.parseCookieFields(cookie)
        guard fields.uin == accountKey, !fields.keyst.isEmpty,
              let id = Int64(disstid), id > 0 else { return .unknown }
        let page = try await fetchPlaylistTracksPaginated(disstid: id, cookie: cookie, maxTracks: 100)
        let found = page.tracks.contains { $0.resolvedOrigin.strictKey == origin.strictKey }
        return .fromPage(found: found, complete: page.isComplete)
    }

    private func fetchPlaylistTracksPaginated(disstid: Int64, cookie: String, maxTracks: Int) async throws -> (tracks: [TrackItem], isComplete: Bool, isCapped: Bool) {
        var all: [TrackItem] = []
        var begin = 0
        var pageSize = max(1, min(300, maxTracks))
        var totalExpected: Int?
        var completedCleanly = true
        var exhausted = false
        while begin < maxTracks {
            try Task.checkCancellation()
            let requestNum = max(1, min(pageSize, maxTracks - begin))
            var usedRequestNum = requestNum
            var pageJson: [String: Any]?
            var lastPageError: Error?

            // 每页最多 3 次尝试（首轮失败时自动回退至 100/页并退避重试），减少大歌单因瞬时抖动/限流误判为残缺分页
            for attempt in 0..<3 {
                try Task.checkCancellation()
                let attemptNum = (attempt == 0) ? requestNum : min(requestNum, 100)
                let param: [String: Any] = [
                    "disstid": disstid,
                    "userinfo": begin == 0 ? 1 : 0,
                    "tag": begin == 0 ? 1 : 0,
                    "onlysonglist": begin == 0 ? 0 : 1,
                    "song_begin": begin,
                    "song_num": attemptNum,
                ]
                do {
                    let res = try await qqMusicu([
                        "pl": [
                            "module": "music.srfDissInfo.aiDissInfo",
                            "method": "uniform_get_Dissinfo",
                            "param": param,
                        ],
                    ], cookie: cookie, timeout: 12)
                    let pl = (res["pl"] as? [String: Any]) ?? [:]
                    if let code = pl["code"] as? Int, code != 0 {
                        lastPageError = NSError(domain: "GlowMusic", code: code, userInfo: [NSLocalizedDescriptionKey: "读取 QQ 音乐喜欢列表失败 (code \(code))"])
                    } else {
                        pageJson = res
                        usedRequestNum = attemptNum
                        if attempt > 0 && pageSize > 100 {
                            pageSize = 100
                        }
                        break
                    }
                } catch {
                    if error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                        throw error
                    }
                    lastPageError = error
                }
                if attempt < 2 {
                    let backoffMs: UInt64 = attempt == 0 ? 250 : 600
                    try? await Task.sleep(nanoseconds: backoffMs * 1_000_000)
                }
            }

            guard let json = pageJson else {
                if begin == 0, let err = lastPageError {
                    throw err
                }
                // 后续页多次重试仍中断：不把截断数据标记为 complete，防止误熄未覆盖曲目的红心
                completedCleanly = false
                break
            }

            let pl = (json["pl"] as? [String: Any]) ?? [:]
            let plData = (pl["data"] as? [String: Any]) ?? [:]
            let rawSongs: [[String: Any]]
            if let list = plData["songlist"] as? [[String: Any]] {
                rawSongs = list
            } else if begin > 0 {
                // 尾页越界时服务端偶发省略 songlist 字段，按自然读完处理
                exhausted = true
                break
            } else {
                throw URLError(.cannotParseResponse)
            }

            if let t = (plData["total_song_num"] as? Int) ?? ((plData["dirinfo"] as? [String: Any])?["songnum"] as? Int), t >= 0 {
                totalExpected = t
            }
            let hasMore = plData["hasmore"] as? Int
            if rawSongs.isEmpty {
                exhausted = true
                break
            }

            let parsed = rawSongs.compactMap { Self.parseSong($0) }
            all.append(contentsOf: parsed.prefix(maxTracks - all.count))
            begin += rawSongs.count
            let reachedExpected = totalExpected.map { begin >= $0 } ?? false
            if hasMore == 0 || reachedExpected || (hasMore == nil && rawSongs.count < usedRequestNum) {
                exhausted = true
                break
            }
        }
        try Task.checkCancellation()
        // 仅当真正未读到末页且触及 maxTracks 上限时标为 capped；单页内跳过极个别下架/空 mid 占位条目属正常现象，不误判为分页失败
        let capped = !exhausted && begin >= maxTracks && (totalExpected.map { begin < $0 } ?? true)
        return (all, completedCleanly && exhausted, completedCleanly && capped)
    }

    /// 同步单曲红心到 QQ 音乐系统「我喜欢」(dirId = 201)
    func setSongFavorite(track: TrackItem, like: Bool, likedDirId: Int = 201, expectedAccountKey: String? = nil) async throws -> Bool {
        let cookie = savedCookie()
        let normCookie = Self.normalizedCookieHeader(cookie)
        let fields = Self.parseCookieFields(normCookie)
        try Task.checkCancellation()
        if let expectedAccountKey, fields.uin != expectedAccountKey {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "QQ 音乐账号已变更"])
        }
        guard !fields.uin.isEmpty, !fields.keyst.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "请先登录 QQ 音乐账号"])
        }
        let songMid = track.resolvedOrigin.songID
        guard !songMid.isEmpty else {
            throw NSError(domain: "GlowMusic", code: 400, userInfo: [NSLocalizedDescriptionKey: "缺少 QQ 音乐歌曲 MID"])
        }

        // 确保有数字 songId（QQ 歌单写接口需要整型 songId，若缺失则用 songMid 反查一次）
        var numericId = Int64(track.qqSongId ?? "") ?? 0
        if numericId <= 0 {
            if let detail = try? await qqMusicu([
                "songinfo": [
                    "module": "music.pf_song_detail_svr",
                    "method": "get_song_detail_yqq",
                    "param": ["song_mid": songMid, "song_type": 0],
                ],
            ], cookie: normCookie, timeout: 6),
               let trackInfo = (((detail["songinfo"] as? [String: Any])?["data"] as? [String: Any])?["track_info"] as? [String: Any]),
               let idVal = trackInfo["id"] as? NSNumber {
                numericId = idVal.int64Value
            }
        }
        try Task.checkCancellation()
        guard numericId > 0 else {
            throw NSError(domain: "GlowMusic", code: 400, userInfo: [NSLocalizedDescriptionKey: "未能解析 QQ 音乐歌曲数字 ID"])
        }

        // 首选 musicu PlaylistDetailWrite（AddSonglist / DelSonglist）
        let method = like ? "AddSonglist" : "DelSonglist"
        let writeBody: [String: Any] = [
            "req": [
                "module": "music.musicasset.PlaylistDetailWrite",
                "method": method,
                "param": [
                    "dirId": likedDirId,
                    "v_songInfo": [
                        ["songType": 0, "songId": numericId],
                    ],
                ],
            ],
        ]
        if let res = try? await qqMusicu(writeBody, cookie: normCookie, timeout: 10),
           let reqObj = res["req"] as? [String: Any],
           let code = reqObj["code"] as? Int {
            if code == 0 {
                return true
            }
            if code == 1000 || code == 2001 || code == 401 {
                throw NSError(domain: "GlowMusic", code: 401, userInfo: [NSLocalizedDescriptionKey: "QQ 音乐登录态已过期，请重新扫码登录"])
            }
        }

        try Task.checkCancellation()
        // 兜底经典 Web 接口（适用于部分登录凭证）
        let gtk = Self.calcGtk(fields.keyst)
        let path = like
            ? "/splcloud/fcgi-bin/fcg_music_add2songdir.fcg"
            : "/qzone/fcg-bin/fcg_music_delbatchsong.fcg"
        guard let url = Self.buildSearchURL(host: "c.y.qq.com", path: path, query: [("g_tk", "\(gtk)")]) else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
        req.setValue(Self.referer, forHTTPHeaderField: "Referer")
        req.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        req.setValue(normCookie, forHTTPHeaderField: "Cookie")
        req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        let bodyStr: String
        if like {
            bodyStr = "loginUin=\(fields.uin)&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&platform=yqq.post&needNewCode=0&uin=\(fields.uin)&midlist=\(songMid)&typelist=13&dirid=\(likedDirId)&addtype=&formsender=4&source=153&r2=0&r3=1&utf8=1&g_tk=\(gtk)"
        } else {
            bodyStr = "loginUin=\(fields.uin)&hostUin=0&format=json&inCharset=utf8&outCharset=utf-8&platform=yqq.post&needNewCode=0&uin=\(fields.uin)&dirid=\(likedDirId)&ids=\(numericId)&source=103&types=3&formsender=4&flag=2&utf8=1&from=3&g_tk=\(gtk)"
        }
        req.httpBody = Data(bodyStr.utf8)
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = Self.decodeQQJSONObject(from: data) else {
            throw NSError(domain: "GlowMusic", code: 502, userInfo: [NSLocalizedDescriptionKey: "QQ 音乐收藏写入未响应"])
        }
        let code = (obj["code"] as? Int) ?? -1
        if code == 0 {
            return true
        }
        let msg = (obj["msg"] as? String) ?? "QQ 音乐拒绝写入 (code \(code))"
        throw NSError(domain: "GlowMusic", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    // MARK: - Audio Stream Resolver

    func resolveStream(rawSongMid: String, mediaMidOpt: String?, quality: QQQuality) async -> NativeNeteaseService.DirectStream? {
        let songMid = rawSongMid.replacingOccurrences(of: #"^(?:qq-song:|qq:)"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !songMid.isEmpty else { return nil }
        let mediaMid = (mediaMidOpt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? mediaMidOpt! : songMid
        let cookie = savedCookie()
        let fields = Self.parseCookieFields(cookie)
        let uinParam = fields.uin.isEmpty ? "0" : fields.uin

        let chain: [(String, String, String, Int)]
        switch quality {
        case .flac:
            chain = [("F000", "flac", "无损 FLAC", 900), ("M800", "mp3", "HQ 320k", 320), ("M500", "mp3", "标准 128k", 128), ("C400", "m4a", "M4A 标准", 96)]
        case .mp3_320:
            chain = [("M800", "mp3", "HQ 320k", 320), ("M500", "mp3", "标准 128k", 128), ("C400", "m4a", "M4A 标准", 96)]
        case .mp3_128:
            chain = [("M500", "mp3", "标准 128k", 128), ("C400", "m4a", "M4A 标准", 96)]
        case .m4a:
            chain = [("C400", "m4a", "M4A 标准", 96)]
        }

        // 1) 一次性批量查询当前画质及以下全部降级档位（压缩为 1 次往返，显著降低起播首响延迟）
        if let batchStream = await requestBatchVkeyStream(songMid: songMid, mediaMid: mediaMid, uin: uinParam, tiers: chain, cookie: cookie) {
            return batchStream
        }

        // 2) 若批量查询失败（例如收藏/歌单曲目缺失独立 media_mid，或个别节点不接受重复 songmid 批量数组）：
        //    先通过无 filename 查询探测真实 media_mid，若与 songMid 不同且需要更高音质则自动按真实 media_mid 重试高音质档位
        let probed = await requestVkeyStreamWithFilename(songMid: songMid, uin: uinParam, filename: nil, ext: "m4a", label: "M4A 试听/标准", kbps: 96, cookie: cookie)
        if let discoveredMediaMid = probed.discoveredMediaMid,
           !discoveredMediaMid.isEmpty,
           discoveredMediaMid.caseInsensitiveCompare(mediaMid) != .orderedSame,
           quality != .m4a {
            if let upgraded = await requestBatchVkeyStream(songMid: songMid, mediaMid: discoveredMediaMid, uin: uinParam, tiers: chain, cookie: cookie) {
                return upgraded
            }
        }

        // 3) 若批量无命中且用户偏好高于 M4A，再用真实 media_mid 单档兜底查询一次（规避个别节点批量拒签）
        if probed.stream == nil, let topTier = chain.first, quality != .m4a {
            let effectiveMediaMid = probed.discoveredMediaMid ?? mediaMid
            let singleFilename = "\(topTier.0)\(effectiveMediaMid).\(topTier.1)"
            if let singleHit = await requestVkeyStream(
                songMid: songMid,
                uin: uinParam,
                filename: singleFilename,
                ext: topTier.1,
                label: topTier.2,
                kbps: topTier.3,
                cookie: cookie
            ) {
                return singleHit
            }
        }

        return probed.stream
    }

    private nonisolated static func extractMediaMid(fromQQFilename filename: String) -> String? {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 8 else { return nil }
        let upper = trimmed.uppercased()
        let knownPrefixes = ["F000", "M800", "M500", "C400", "O600", "RS01", "AI00"]
        guard let prefix = knownPrefixes.first(where: { upper.hasPrefix($0) }) else { return nil }
        let afterPrefix = String(trimmed.dropFirst(prefix.count))
        guard let dot = afterPrefix.lastIndex(of: ".") else { return nil }
        let body = String(afterPrefix[..<dot])
        guard body.count >= 8, body.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return body
    }

    private func requestBatchVkeyStream(
        songMid: String,
        mediaMid: String,
        uin: String,
        tiers: [(String, String, String, Int)],
        cookie: String
    ) async -> NativeNeteaseService.DirectStream? {
        guard !tiers.isEmpty else { return nil }
        let normCookie = Self.normalizedCookieHeader(cookie)
        let fields = Self.parseCookieFields(normCookie)
        let filenames = tiers.map { "\($0.0)\(mediaMid).\($0.1)" }
        let param: [String: Any] = [
            "guid": fields.uin.isEmpty ? "542516244" : fields.uin,
            "songmid": Array(repeating: songMid, count: filenames.count),
            "songtype": Array(repeating: 0, count: filenames.count),
            "filename": filenames,
            "uin": uin,
            "loginflag": 1,
            "platform": "20",
        ]
        let reqBody: [String: Any] = [
            "req_0": ["module": "vkey.GetVkeyServer", "method": "CgiGetVkey", "param": param],
        ]

        // 优先走实测无 101404 限制的 ct=24/cv=0 通道；仅在无可用 purl 时再试一次 ct=11 通道
        let candidates: [[String: Any]] = [
            makeComm(fields: fields, webMode: true),
            makeComm(fields: fields, webMode: false),
        ]
        for comm in candidates {
            var payload = reqBody
            payload["comm"] = comm
            guard let vj = try? await rawPostJSON(Self.musicuURL, body: payload, cookie: normCookie, timeout: 8),
                  let data = (vj["req_0"] as? [String: Any])?["data"] as? [String: Any],
                  let infos = data["midurlinfo"] as? [[String: Any]],
                  !infos.isEmpty else { continue }

            let validSips = ((data["sip"] as? [String]) ?? []).filter { $0.hasPrefix("http") }
            let primarySip = validSips.first ?? "https://ws.stream.qqmusic.qq.com/"
            let backupSips = Array(validSips.dropFirst())
            var purlByFile: [String: String] = [:]
            var purlByTierPrefix: [String: String] = [:]
            for info in infos {
                let fn = ((info["filename"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let purl = ((info["purl"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !fn.isEmpty && !purl.isEmpty {
                    let lowerFn = fn.lowercased()
                    purlByFile[lowerFn] = purl
                    if lowerFn.count >= 4 {
                        let pfx = String(lowerFn.prefix(4))
                        if purlByTierPrefix[pfx] == nil {
                            purlByTierPrefix[pfx] = purl
                        }
                    }
                }
            }

            // 按音质从高到低挑选首个可用直链：支持精确 filename 与同档前缀（兼容服务端纠正真实 media_mid），
            // 同时严格禁止跨档错配（如 M500 MP3 绝不误标为 F000 FLAC）
            for (idx, tier) in tiers.enumerated() {
                let fn = filenames[idx]
                let tierPrefix = tier.0.lowercased()
                let fallbackPurl: String = {
                    guard idx < infos.count else { return "" }
                    let rowFn = ((infos[idx]["filename"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let matchesTier = rowFn.isEmpty
                        || rowFn.caseInsensitiveCompare(fn) == .orderedSame
                        || rowFn.lowercased().hasPrefix(tierPrefix)
                    guard matchesTier else { return "" }
                    return ((infos[idx]["purl"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                }()
                let purl = purlByFile[fn.lowercased()] ?? purlByTierPrefix[tierPrefix] ?? fallbackPurl
                guard !purl.isEmpty else { continue }
                let full = (purl.hasPrefix("http") ? purl : "\(primarySip)\(purl)")
                    .replacingOccurrences(of: "http://", with: "https://", options: [.anchored, .caseInsensitive])
                guard let url = URL(string: full) else { continue }
                let backups: [URL] = purl.hasPrefix("http")
                    ? []
                    : backupSips.compactMap { sip in
                        let alt = "\(sip)\(purl)".replacingOccurrences(of: "http://", with: "https://", options: [.anchored, .caseInsensitive])
                        return URL(string: alt)
                    }
                let urlExt = url.pathExtension.lowercased()
                let resolvedExt = ["flac", "mp3", "m4a", "ogg", "wav"].contains(urlExt) ? urlExt : tier.1
                var hdrs = ["User-Agent": Self.defaultUA, "Referer": Self.referer]
                if !normCookie.isEmpty { hdrs["Cookie"] = normCookie }
                return NativeNeteaseService.DirectStream(
                    url: url, ext: resolvedExt, qualityLabel: tier.2, bitrateKbps: tier.3, isTrial: false, headers: hdrs, backupUrls: backups
                )
            }
        }
        return nil
    }

    private func requestVkeyStream(
        songMid: String, uin: String, filename: String?, ext: String, label: String, kbps: Int, cookie: String
    ) async -> NativeNeteaseService.DirectStream? {
        await requestVkeyStreamWithFilename(songMid: songMid, uin: uin, filename: filename, ext: ext, label: label, kbps: kbps, cookie: cookie).stream
    }

    private func requestVkeyStreamWithFilename(
        songMid: String, uin: String, filename: String?, ext: String, label: String, kbps: Int, cookie: String
    ) async -> (stream: NativeNeteaseService.DirectStream?, discoveredMediaMid: String?) {
        let normCookie = Self.normalizedCookieHeader(cookie)
        let fields = Self.parseCookieFields(normCookie)
        var param: [String: Any] = [
            "guid": fields.uin.isEmpty ? "542516244" : fields.uin,
            "songmid": [songMid],
            "songtype": [0],
            "uin": uin,
            "loginflag": 1,
            "platform": "20",
        ]
        if let filename { param["filename"] = [filename] }
        let reqBody: [String: Any] = [
            "req_0": ["module": "vkey.GetVkeyServer", "method": "CgiGetVkey", "param": param],
        ]

        // 双通道尝试：优先使用实测无 101404 限制的 ct=24/cv=0 通道，其次兜底 qqmusic ct=11/cv=13050008 通道
        let candidates: [[String: Any]] = [
            makeComm(fields: fields, webMode: true),
            makeComm(fields: fields, webMode: false),
        ]
        var discoveredMediaMid: String?
        for comm in candidates {
            var payload = reqBody
            payload["comm"] = comm
            guard let vj = try? await rawPostJSON(Self.musicuURL, body: payload, cookie: normCookie, timeout: 8),
                  let data = (vj["req_0"] as? [String: Any])?["data"] as? [String: Any],
                  let info = (data["midurlinfo"] as? [[String: Any]])?.first else { continue }

            if discoveredMediaMid == nil, let rowFn = info["filename"] as? String {
                discoveredMediaMid = Self.extractMediaMid(fromQQFilename: rowFn)
            }
            guard let purl = (info["purl"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !purl.isEmpty else { continue }

            let validSips = ((data["sip"] as? [String]) ?? []).filter { $0.hasPrefix("http") }
            let primarySip = validSips.first ?? "https://ws.stream.qqmusic.qq.com/"
            let backupSips = Array(validSips.dropFirst())
            let full = (purl.hasPrefix("http") ? purl : "\(primarySip)\(purl)")
                .replacingOccurrences(of: "http://", with: "https://", options: [.anchored, .caseInsensitive])
            guard let url = URL(string: full) else { continue }
            let backups: [URL] = purl.hasPrefix("http")
                ? []
                : backupSips.compactMap { sip in
                    let alt = "\(sip)\(purl)".replacingOccurrences(of: "http://", with: "https://", options: [.anchored, .caseInsensitive])
                    return URL(string: alt)
                }
            var hdrs = ["User-Agent": Self.defaultUA, "Referer": Self.referer]
            if !normCookie.isEmpty { hdrs["Cookie"] = normCookie }
            let urlExt = url.pathExtension.lowercased()
            let resolvedExt = ["flac", "mp3", "m4a", "ogg", "wav"].contains(urlExt) ? urlExt : ext
            let stream = NativeNeteaseService.DirectStream(
                url: url, ext: resolvedExt, qualityLabel: label, bitrateKbps: kbps, isTrial: false, headers: hdrs, backupUrls: backups
            )
            return (stream, discoveredMediaMid)
        }
        return (nil, discoveredMediaMid)
    }

    // MARK: - Helpers

    private func makeComm(fields: CookieFields, webMode: Bool) -> [String: Any] {
        var comm: [String: Any] = webMode
            ? [
                "ct": 24, "cv": 0, "format": "json", "platform": "yqq",
                "tmeAppID": "qqmusic",
                "g_tk": fields.keyst.isEmpty ? 5381 : Int(Self.calcGtk(fields.keyst)),
            ]
            : [
                "ct": 11, "cv": 13050008, "v": 13050008,
                "os_ver": "12", "phonetype": "0", "devicelevel": "31",
                "tmeAppID": "qqmusic",
                "g_tk": fields.keyst.isEmpty ? 5381 : Int(Self.calcGtk(fields.keyst)),
            ]
        if !fields.uin.isEmpty { comm["uin"] = fields.uin }
        if !fields.keyst.isEmpty { comm["authst"] = fields.keyst }
        if !fields.tmeLoginType.isEmpty { comm["tmeLoginType"] = fields.tmeLoginType }
        return comm
    }

    private func qqMusicu(_ bodyObj: [String: Any], cookie: String, timeout: TimeInterval = 10, webMode: Bool = false) async throws -> [String: Any] {
        let normCookie = Self.normalizedCookieHeader(cookie)
        let fields = Self.parseCookieFields(normCookie)
        var payload = bodyObj
        payload["comm"] = makeComm(fields: fields, webMode: webMode)
        return try await rawPostJSON(Self.musicuURL, body: payload, cookie: normCookie, timeout: timeout)
    }

    private func rawPostJSON(_ urlString: String, body: [String: Any], cookie: String = "", timeout: TimeInterval = 10) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue(Self.defaultUA, forHTTPHeaderField: "User-Agent")
        req.setValue(Self.referer, forHTTPHeaderField: "Referer")
        req.setValue("https://y.qq.com", forHTTPHeaderField: "Origin")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.badServerResponse)
        }
        return obj
    }

    private func cleanupSessions() {
        let cutoff = Date().addingTimeInterval(-300)
        qrSessions = qrSessions.filter { $0.value.createdAt > cutoff }
    }

    private static func upgradeHttps(_ raw: String) -> String {
        let u = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty, !u.contains(placeholderAlbumMid) else { return "" }
        if u.hasPrefix("http://") { return "https://" + u.dropFirst(7) }
        if u.hasPrefix("//") { return "https:" + u }
        return u
    }

    private static func albumCover(_ albumMid: String) -> String {
        let m = albumMid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !m.isEmpty, m != placeholderAlbumMid else { return "" }
        return "https://y.gtimg.cn/music/photo_new/T002R500x500M000\(m).jpg"
    }

    private static func parseSong(_ v: [String: Any], fallbackArt: String = "") -> TrackItem? {
        let mid = ((v["mid"] as? String) ?? (v["songmid"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawTitle = (v["name"] as? String) ?? (v["title"] as? String) ?? (v["songname"] as? String) ?? ""
        let title = NativeLyricsCrypto.decodeEntities(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mid.isEmpty, !title.isEmpty else { return nil }

        let singers = (v["singer"] as? [[String: Any]]) ?? []
        let artist = singers.compactMap { s -> String? in
            let n = NativeLyricsCrypto.decodeEntities((s["name"] as? String) ?? (s["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return n.isEmpty ? nil : n
        }.joined(separator: " / ")
        let primaryArtistMid: String? = singers.first.flatMap { s in
            let m = ((s["mid"] as? String) ?? (s["pmid"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return m.isEmpty ? nil : m
        }

        let albumObj = v["album"] as? [String: Any]
        let album = NativeLyricsCrypto.decodeEntities(
            (albumObj?["name"] as? String) ?? (albumObj?["title"] as? String) ?? (v["albumname"] as? String) ?? ""
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let albumMid = (albumObj?["mid"] as? String) ?? (albumObj?["pmid"] as? String) ?? (v["albummid"] as? String) ?? (v["albumpmid"] as? String) ?? ""
        let art = albumCover(albumMid).isEmpty ? upgradeHttps(fallbackArt) : albumCover(albumMid)
        let cleanAlbumMid = (albumMid.isEmpty || albumMid == placeholderAlbumMid) ? nil : albumMid

        let fileObj = v["file"] as? [String: Any]
        let mediaMidRaw = (fileObj?["media_mid"] as? String) ?? (v["strMediaMid"] as? String) ?? mid
        let mediaMid = mediaMidRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? mid : mediaMidRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let numId = (v["id"] ?? v["songid"]).map { "\($0)" }
        let durSec = round((v["interval"] as? Double) ?? Double((v["interval"] as? Int) ?? 0))
        let discNum = (v["index_cd"] as? Int).map { $0 + 1 }
        let trackNum = (v["index_album"] as? Int).flatMap { $0 > 0 ? $0 : nil }

        var traits: [String] = []
        if ((fileObj?["size_hires"] as? Int) ?? 0) > 0 { traits.append("hi-res") }
        else if ((fileObj?["size_flac"] as? Int) ?? (v["sizeflac"] as? Int) ?? 0) > 0 { traits.append("lossless") }
        if (((v["pay"] as? [String: Any])?["pay_play"] as? Int) ?? 0) == 1 { traits.append("vip") }

        return TrackItem(
            id: "qq:\(mid)",
            rawId: mid,
            mediaMid: mediaMid,
            qqSongId: numId,
            backend: "qq",
            title: title,
            artist: artist.isEmpty ? "未知艺人" : artist,
            album: album,
            durationSec: durSec,
            artworkUrl: art,
            traits: traits,
            artistId: primaryArtistMid,
            albumId: cleanAlbumMid,
            discNumber: discNum,
            trackNumber: trackNum,
            origin: TrackOrigin(provider: "qq", namespace: "song_mid", songID: mid, storefront: nil)
        )
    }

    private static func calcPtQrToken(_ qrsig: String) -> Int32 {
        var e: Int32 = 0
        for scalar in qrsig.unicodeScalars {
            e = e &+ ((e &<< 5) &+ Int32(bitPattern: scalar.value))
        }
        return e & 0x7FFF_FFFF
    }

    private static func calcGtk(_ skey: String) -> Int32 {
        var hash: Int32 = 5381
        for scalar in skey.unicodeScalars {
            hash = hash &+ ((hash &<< 5) &+ Int32(bitPattern: scalar.value))
        }
        return hash & 0x7FFF_FFFF
    }

    private static func extractResponseCookies(_ http: HTTPURLResponse, url: URL) -> [String: String] {
        var map: [String: String] = [:]
        if let fields = http.allHeaderFields as? [String: String] {
            for c in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) {
                map[c.name] = c.value
            }
        }
        return map
    }

    private static func buildCookieFromLoginData(_ data: [String: Any], loginType: String, fallbackUin: String = "") -> String {
        let musicid = [data["musicid"], data["str_musicid"], data["uin"]]
            .compactMap { $0.map { "\($0)".trimmingCharacters(in: .whitespacesAndNewlines) } }
            .first { !$0.isEmpty } ?? fallbackUin
        let musickey = [data["musickey"], data["qm_keyst"], data["qqmusic_key"]]
            .compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        guard !musicid.isEmpty, !musickey.isEmpty else { return "" }
        var parts = [
            "uin=\(musicid)", "musicid=\(musicid)",
            "qm_keyst=\(musickey)", "qqmusic_key=\(musickey)",
            "tmeLoginType=\(loginType)",
        ]
        if let e = data["encryptUin"] as? String, !e.isEmpty { parts.append("euin=\(e)") }
        if let o = data["openid"] as? String, !o.isEmpty { parts.append("wxopenid=\(o)") }
        if let u = data["unionid"] as? String, !u.isEmpty { parts.append("wxunionid=\(u)") }
        if let r = data["refresh_key"] as? String, !r.isEmpty { parts.append("qqmusic_refresh_key=\(r)") }
        return parts.joined(separator: "; ")
    }

    private static func firstGroupString(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    private static func firstGroupInt(in text: String, pattern: String) -> Int? {
        firstGroupString(in: text, pattern: pattern).flatMap(Int.init)
    }
}
