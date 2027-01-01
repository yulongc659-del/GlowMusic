import AVFoundation
import Darwin
import Foundation
import MediaToolbox
import XCTest

final class MusicProfileAndSyncTests: XCTestCase {

    // MARK: - Helpers & Mock Providers

    private func makeTempDir(_ name: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glowmusic-sync-tests-\(name)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeTestDefaults(_ suffix: String) -> UserDefaults {
        let suite = "com.glowmusic.tests.sync.\(suffix).\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        ud.removePersistentDomain(forName: suite)
        return ud
    }

    private final class MockAccountLibraryProvider: AccountLibraryProvider, @unchecked Sendable {
        let lock = NSLock()
        var handler: ((AccountScope) async throws -> PlatformLibrarySnapshot)?
        private(set) var callCount: Int = 0

        private func beginFetch() -> ((AccountScope) async throws -> PlatformLibrarySnapshot)? {
            lock.withLock {
                callCount += 1
                return handler
            }
        }

        func fetchSnapshot(for scope: AccountScope) async throws -> PlatformLibrarySnapshot {
            let h = beginFetch()
            guard let h else {
                return PlatformLibrarySnapshot.empty(provider: scope.provider, accountKey: scope.accountKey, generation: scope.generation)
            }
            return try await h(scope)
        }
    }

    private final class MockFavoriteSyncProvider: FavoriteSyncProvider, @unchecked Sendable {
        struct WriteCall: Sendable {
            let desired: Bool
            let songID: String
            let accountKey: String
            let generation: UInt64
        }

        let lock = NSLock()
        var caps: LibraryCapabilities = .full
        var statusHandler: ((TrackOrigin, AccountScope) async throws -> RemoteFavoriteState)?
        var setHandler: ((Bool, TrackItem, TrackOrigin, AccountScope) async throws -> FavoriteWriteReceipt)?
        private(set) var writes: [WriteCall] = []
        private(set) var activeInFlight: Int = 0
        private(set) var maxConcurrentInFlight: Int = 0

        private func readCapabilities() -> LibraryCapabilities {
            lock.withLock { caps }
        }

        private func readStatusHandler() -> ((TrackOrigin, AccountScope) async throws -> RemoteFavoriteState)? {
            lock.withLock { statusHandler }
        }

        private func recordWriteStart(
            desired: Bool,
            origin: TrackOrigin,
            scope: AccountScope
        ) -> ((Bool, TrackItem, TrackOrigin, AccountScope) async throws -> FavoriteWriteReceipt)? {
            lock.withLock {
                writes.append(WriteCall(desired: desired, songID: origin.songID, accountKey: scope.accountKey, generation: scope.generation))
                activeInFlight += 1
                maxConcurrentInFlight = max(maxConcurrentInFlight, activeInFlight)
                return setHandler
            }
        }

        private func recordWriteEnd() {
            lock.withLock {
                activeInFlight -= 1
            }
        }

        func capabilities(in scope: AccountScope) async -> LibraryCapabilities {
            readCapabilities()
        }

        func status(of origin: TrackOrigin, in scope: AccountScope) async throws -> RemoteFavoriteState {
            let h = readStatusHandler()
            return try await h?(origin, scope) ?? .unknown
        }

        func setFavorite(
            _ desired: Bool,
            track: TrackItem,
            origin: TrackOrigin,
            in scope: AccountScope
        ) async throws -> FavoriteWriteReceipt {
            let h = recordWriteStart(desired: desired, origin: origin, scope: scope)
            defer { recordWriteEnd() }
            if let h {
                return try await h(desired, track, origin, scope)
            }
            return .confirmed
        }
    }

    // MARK: - C02: Multi-disc Album Parsing (Skip Collection Row & Keep Unplayable Entries)

    func testC02_AppleAlbumParserPreservesMultiDiscOrderAndSkipsCollectionRow() {
        let rows: [[String: Any]] = [
            [
                "wrapperType": "collection",
                "collectionId": 99001,
                "collectionName": "我很忙 (Deluxe)",
                "artistId": 300117,
                "artistName": "周杰伦",
                "primaryGenreName": "国语流行",
                "releaseDate": "2007-11-02T08:00:00Z",
                "trackCount": 4,
                "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg",
            ],
            [
                "wrapperType": "track",
                "kind": "song",
                "trackId": 1001,
                "trackName": "牛仔很忙",
                "artistId": 300117,
                "artistName": "周杰伦",
                "collectionId": 99001,
                "collectionName": "我很忙 (Deluxe)",
                "discNumber": 1,
                "trackNumber": 1,
                "trackTimeMillis": 166_000,
                "isStreamable": true,
            ],
            [
                "wrapperType": "track",
                "kind": "song",
                "trackId": 1002,
                "trackName": "彩虹",
                "artistId": 300117,
                "artistName": "周杰伦",
                "collectionId": 99001,
                "collectionName": "我很忙 (Deluxe)",
                "discNumber": 1,
                "trackNumber": 2,
                "trackTimeMillis": 264_000,
                "isStreamable": false,
            ],
            [
                "wrapperType": "track",
                "kind": "song",
                "trackId": 2001,
                "trackName": "青花瓷 (Bonus)",
                "artistId": 300117,
                "artistName": "周杰伦",
                "collectionId": 99001,
                "collectionName": "我很忙 (Deluxe)",
                "discNumber": 2,
                "trackNumber": 1,
                "trackTimeMillis": 239_000,
                "isStreamable": true,
            ],
        ]

        let profile = AppleCatalogService.parseAlbumProfile(fromLookupRows: rows, fallbackId: "99001", storefront: "cn")
        XCTAssertEqual(profile.title, "我很忙 (Deluxe)")
        XCTAssertEqual(profile.artist, "周杰伦")
        XCTAssertEqual(profile.releaseYear, "2007")
        XCTAssertEqual(profile.releaseDate, "2007年11月2日")
        XCTAssertEqual(profile.tracks.count, 3, "不应把 collection 根对象算作首曲")
        XCTAssertEqual(profile.tracks[0].title, "牛仔很忙")
        XCTAssertEqual(profile.tracks[0].durationSec, 166, accuracy: 0.5)
        XCTAssertEqual(profile.tracks[1].isPlayable, false, "不可播占位曲目应保留原位与状态")
        XCTAssertEqual(profile.tracks[2].discNumber, 2)
        XCTAssertEqual(profile.tracks[2].trackNumber, 1, "第二碟曲号应从 1 开始并保持原序")
    }

    // MARK: - C03: Strict Favorite Matching & Non-Writable Origins

    @MainActor
    func testC03_StrictFavoriteMatchingKeepsStudioAndLiveSeparateAndBlocksNonWritableOrigins() {
        let dir = makeTempDir("c03")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = LibraryStore(storageDirectory: dir)

        let studio = TrackItem(
            id: "ne:186016",
            rawId: "186016",
            backend: "netease",
            title: "晴天",
            artist: "周杰伦",
            album: "叶惠美",
            origin: TrackOrigin(provider: "netease", namespace: "song_id", songID: "186016", storefront: nil)
        )
        let live = TrackItem(
            id: "ne:999888",
            rawId: "999888",
            backend: "netease",
            title: "晴天",
            artist: "周杰伦",
            album: "2004 无与伦比演唱会",
            origin: TrackOrigin(provider: "netease", namespace: "song_id", songID: "999888", storefront: nil)
        )

        library.setLocalFavorite(true, track: studio)
        XCTAssertTrue(library.isFavorite(studio))
        XCTAssertFalse(library.isFavorite(live), "同名录音室版与 Live 版具有不同原曲 ID，不得合并误判")

        library.setLocalFavorite(true, track: live)
        XCTAssertEqual(library.favorites.count, 2)

        // smtc / itunes 前缀 / local 均不得直接作为远端红心写入 ID
        let smtcTrack = TrackItem(id: "smtc:0|晴天|周杰伦", rawId: "smtc:0|晴天|周杰伦", backend: "smtc", title: "晴天", artist: "周杰伦")
        let itunesPrefixOrigin = TrackOrigin(provider: "netease", namespace: "song_id", songID: "itunes:12345", storefront: nil)
        let localTrack = TrackItem(id: "demo:1", rawId: "demo:1", backend: "local", title: "演示曲", artist: "Glow")

        XCTAssertFalse(smtcTrack.resolvedOrigin.isStrictRemoteWritable)
        XCTAssertFalse(itunesPrefixOrigin.isStrictRemoteWritable)
        XCTAssertFalse(localTrack.resolvedOrigin.isStrictRemoteWritable)
        XCTAssertTrue(studio.resolvedOrigin.isStrictRemoteWritable)
    }

    // MARK: - F01: Fixed Origin Routing Only Writes Original Provider

    @MainActor
    func testF01_FavoriteSyncOnlyTargetsOriginalProviderDespiteCrossPlatformMetadata() async {
        let dir = makeTempDir("f01")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = LibraryStore(storageDirectory: dir)
        let mirror = LibraryMirrorStore(providers: [:], storageDirectory: dir.appendingPathComponent("mirrors"))
        _ = mirror.updateAccount(platform: .netease, accountKey: "10001")
        _ = mirror.updateAccount(platform: .qq, accountKey: "20002")
        _ = mirror.updateAccount(platform: .kugou, accountKey: "30003")

        let neMock = MockFavoriteSyncProvider()
        let qqMock = MockFavoriteSyncProvider()
        let kgMock = MockFavoriteSyncProvider()

        let coord = FavoriteCoordinator(
            library: library,
            mirrorStore: mirror,
            providers: [.netease: neMock, .qq: qqMock, .kugou: kgMock],
            defaults: makeTestDefaults("f01"),
            maxRetries: 0,
            retryBaseDelayNs: 1_000_000
        )

        // 网易云选歌，携带原曲固定 origin，即使补充了 appleMusicUrl 或 qqSongId 也只能写回网易云
        let track = TrackItem(
            id: "ne:5271858",
            rawId: "5271858",
            qqSongId: "999999",
            backend: "netease",
            title: "青花瓷",
            artist: "周杰伦",
            album: "我很忙",
            appleMusicUrl: "https://music.apple.com/song/123",
            origin: TrackOrigin(provider: "netease", namespace: "song_id", songID: "5271858", storefront: nil)
        )

        coord.setFavorite(true, for: track)
        await coord.waitUntilIdle()

        XCTAssertEqual(neMock.writes.count, 1)
        XCTAssertEqual(neMock.writes.first?.songID, "5271858")
        XCTAssertEqual(neMock.writes.first?.desired, true)
        XCTAssertEqual(qqMock.writes.count, 0, "QQ 音乐不应收到网易云歌曲的写入")
        XCTAssertEqual(kgMock.writes.count, 0, "酷狗不应收到网易云歌曲的写入")
    }

    // MARK: - F02: Rapid Like -> Unlike -> Like Coalescing & Single In-Flight

    @MainActor
    func testF02_RapidToggleCoalescesAndSerializesInFlightPerOrigin() async {
        let dir = makeTempDir("f02")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = LibraryStore(storageDirectory: dir)
        let mirror = LibraryMirrorStore(providers: [:], storageDirectory: dir.appendingPathComponent("mirrors"))
        _ = mirror.updateAccount(platform: .netease, accountKey: "10001")

        let neMock = MockFavoriteSyncProvider()
        neMock.setHandler = { _, _, _, _ in
            try? await Task.sleep(nanoseconds: 60_000_000)
            return .confirmed
        }

        let coord = FavoriteCoordinator(
            library: library,
            mirrorStore: mirror,
            providers: [.netease: neMock],
            defaults: makeTestDefaults("f02"),
            maxRetries: 0,
            retryBaseDelayNs: 1_000_000
        )

        let track = TrackItem(id: "ne:123456", rawId: "123456", backend: "netease", title: "稻香", artist: "周杰伦")
        coord.setFavorite(true, for: track)
        coord.setFavorite(false, for: track)
        coord.setFavorite(true, for: track)

        await coord.waitUntilIdle()

        XCTAssertLessThanOrEqual(neMock.maxConcurrentInFlight, 1, "同曲目在途请求不得超过 1 个")
        XCTAssertEqual(neMock.writes.last?.desired, true, "最终远端目标必须收敛为 true")
        XCTAssertTrue(library.isFavorite(track))
        XCTAssertEqual(coord.syncRecord(for: track).remoteState, .liked)
    }

    // MARK: - F04: Add-Only Capability Respects Local Unlike Without Faking Remote Removal

    @MainActor
    func testF04_AddOnlyProviderDoesNotFakeRemoteRemovalOnLocalUnlike() async {
        let dir = makeTempDir("f04")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = LibraryStore(storageDirectory: dir)
        let mirror = LibraryMirrorStore(providers: [:], storageDirectory: dir.appendingPathComponent("mirrors"))
        _ = mirror.updateAccount(platform: .qq, accountKey: "20002")

        let qqMock = MockFavoriteSyncProvider()
        qqMock.caps = LibraryCapabilities(
            readFavorite: true,
            listFavorites: true,
            addFavorite: true,
            removeFavorite: false,
            listPlaylists: true,
            listEntries: true
        )

        let coord = FavoriteCoordinator(
            library: library,
            mirrorStore: mirror,
            providers: [.qq: qqMock],
            defaults: makeTestDefaults("f04"),
            maxRetries: 0,
            retryBaseDelayNs: 1_000_000
        )

        let track = TrackItem(id: "qq:0039MnYb0qxYhV", rawId: "0039MnYb0qxYhV", qqSongId: "449205", backend: "qq", title: "晴天", artist: "周杰伦")
        coord.setFavorite(true, for: track)
        await coord.waitUntilIdle()
        XCTAssertEqual(qqMock.writes.count, 1)
        XCTAssertEqual(coord.syncRecord(for: track).remoteState, .liked)

        // 用户取消喜欢：本地取消生效，但因平台 removeFavorite=false 绝不调用远端删除，远端仍保留真实 liked 状态
        coord.setFavorite(false, for: track)
        await coord.waitUntilIdle()
        XCTAssertFalse(library.isFavorite(track))
        XCTAssertEqual(qqMock.writes.count, 1, "不支持取消时不应发送任何远端删除请求")
        XCTAssertEqual(coord.syncRecord(for: track).remoteState, .liked, "不得将本地取消误报为远端已取消")
    }

    // MARK: - F05: Timeout Readback Reconciliation & Account Switch Isolation

    @MainActor
    func testF05_TimeoutChecksRemoteStatusFirstAndAccountSwitchCancelsOldQueue() async {
        let dir = makeTempDir("f05")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = LibraryStore(storageDirectory: dir)
        let mirror = LibraryMirrorStore(providers: [:], storageDirectory: dir.appendingPathComponent("mirrors"))
        _ = mirror.updateAccount(platform: .netease, accountKey: "accountA")

        let neMock = MockFavoriteSyncProvider()
        neMock.setHandler = { _, _, _, _ in
            throw URLError(.timedOut)
        }
        neMock.statusHandler = { _, _ in
            // 模拟服务器其实已经执行成功
            return .liked
        }

        let coord = FavoriteCoordinator(
            library: library,
            mirrorStore: mirror,
            providers: [.netease: neMock],
            defaults: makeTestDefaults("f05"),
            maxRetries: 2,
            retryBaseDelayNs: 1_000_000
        )

        let track = TrackItem(id: "ne:777777", rawId: "777777", backend: "netease", title: "七里香", artist: "周杰伦")
        coord.setFavorite(true, for: track)
        await coord.waitUntilIdle()

        XCTAssertEqual(neMock.writes.count, 1, "超时回读已确认生效后应停止重试，避免重复写")
        XCTAssertEqual(coord.syncRecord(for: track).remoteState, .liked)

        // 账号切换隔离：在途请求期间从 accountA 切到 accountB，绝不把 A 的操作写到 B
        neMock.setHandler = { _, _, _, _ in
            try? await Task.sleep(nanoseconds: 80_000_000)
            return .confirmed
        }
        let track2 = TrackItem(id: "ne:888888", rawId: "888888", backend: "netease", title: "发如雪", artist: "周杰伦")
        coord.setFavorite(true, for: track2)
        coord.cancelPendingTasks(for: .netease)
        _ = mirror.updateAccount(platform: .netease, accountKey: "accountB")
        await coord.waitUntilIdle()

        XCTAssertFalse(neMock.writes.contains(where: { $0.accountKey == "accountB" }), "账号 A 的任务绝不能提交到账号 B")
    }

    // MARK: - L01 & L04: Snapshot Preservation on Refresh Error & Logout Isolation

    @MainActor
    func testL01AndL04_MirrorPreservesSnapshotOnErrorAndIsolatesOnLogout() async {
        let dir = makeTempDir("l01l04")
        defer { try? FileManager.default.removeItem(at: dir) }

        let mockLib = MockAccountLibraryProvider()
        let t1 = TrackItem(id: "ne:101", rawId: "101", backend: "netease", title: "歌曲A", artist: "歌手1")
        let t2 = TrackItem(id: "ne:101", rawId: "101", backend: "netease", title: "歌曲A", artist: "歌手1") // 重复项
        let t3 = TrackItem(id: "ne:102", rawId: "102", backend: "netease", title: "歌曲B", artist: "歌手2")

        mockLib.handler = { scope in
            PlatformLibrarySnapshot(
                provider: "netease",
                accountKey: scope.accountKey,
                generation: scope.generation,
                snapshotVersion: 1,
                likedContainerId: "pl-liked",
                likedDirId: nil,
                likedTracks: [t1, t2, t3],
                createdPlaylists: [],
                collectedPlaylists: [],
                likedSongKeys: [t1.resolvedOrigin.strictKey, t3.resolvedOrigin.strictKey],
                kugouFileIdByHash: [:],
                coverage: .complete,
                lastSyncedAt: Date().timeIntervalSince1970
            )
        }

        let mirror = LibraryMirrorStore(providers: [.netease: mockLib], storageDirectory: dir)
        _ = mirror.updateAccount(platform: .netease, accountKey: "userA")
        await mirror.refresh(platform: .netease, force: true)

        XCTAssertEqual(mirror.snapshot(for: .netease)?.likedTracks.count, 3, "应保留歌单原序与重复曲目")

        // L01: 第二次刷新失败时，必须保留旧完整快照而不被清空
        mockLib.handler = { _ in throw URLError(.networkConnectionLost) }
        await mirror.refresh(platform: .netease, force: true)
        XCTAssertEqual(mirror.snapshot(for: .netease)?.likedTracks.count, 3, "刷新失败时必须保留上一份完整快照")
        XCTAssertNotNil(mirror.errorMessage(for: .netease))

        // L04: 退出账号后，旧账号镜像彻底不可见
        _ = mirror.updateAccount(platform: .netease, accountKey: nil)
        XCTAssertNil(mirror.snapshot(for: .netease))
        XCTAssertNil(mirror.activeScope(for: .netease))
    }
}

// MARK: - v4.1 Audit Performance & Correctness Regression Suite

private final class AuditMockURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (statusCode: Int, data: Data, delaySec: TimeInterval)

    private static let lock = NSLock()
    private static var handlers: [String: Handler] = [:]
    private static var recordedURLs: [String: [String]] = [:]

    static func register(token: String, handler: @escaping Handler) {
        lock.lock()
        handlers[token] = handler
        recordedURLs[token] = []
        lock.unlock()
    }

    static func unregister(token: String) {
        lock.lock()
        handlers.removeValue(forKey: token)
        recordedURLs.removeValue(forKey: token)
        lock.unlock()
    }

    static func urls(for token: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedURLs[token] ?? []
    }

    static func makeSession(token: String) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [AuditMockURLProtocol.self]
        cfg.httpAdditionalHeaders = ["X-Audit-Mock-Token": token]
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        return URLSession(configuration: cfg)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.value(forHTTPHeaderField: "X-Audit-Mock-Token") != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let token = request.value(forHTTPHeaderField: "X-Audit-Mock-Token") else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        Self.lock.lock()
        let handler = Self.handlers[token]
        if let urlStr = request.url?.absoluteString {
            Self.recordedURLs[token, default: []].append(urlStr)
        }
        Self.lock.unlock()

        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let res = try handler(self.request)
                if res.delaySec > 0 {
                    Thread.sleep(forTimeInterval: res.delaySec)
                }
                guard let url = self.request.url else {
                    self.client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                let contentType: String = {
                    if let q = url.query, q.contains("ct=text_plain") {
                        return "text/plain"
                    }
                    switch url.pathExtension.lowercased() {
                    case "flac": return "audio/flac"
                    case "mp3": return "audio/mpeg"
                    case "m4a": return "audio/mp4"
                    default: return "application/json"
                    }
                }()
                guard let http = HTTPURLResponse(url: url, statusCode: res.statusCode, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": contentType]) else {
                    self.client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                    return
                }
                self.client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: res.data)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {}
}

final class AuditV4PerformanceAndSyncTests: XCTestCase {

    private final class EmptyCredentialBackend: CredentialBackend, @unchecked Sendable {
        func readData(service: String, account: String) -> Data? { nil }
        @discardableResult func writeData(_ data: Data, service: String, account: String) -> Bool { true }
        @discardableResult func deleteData(service: String, account: String) -> Bool { true }
    }

    private func makeIsolatedCredentials(_ suffix: String) -> KeychainCredentialStore {
        let suite = "com.glowmusic.tests.auditv4.cred.\(suffix).\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        ud.removePersistentDomain(forName: suite)
        return KeychainCredentialStore(
            service: "com.glowmusic.tests.kc.\(suffix).\(UUID().uuidString)",
            backend: EmptyCredentialBackend(),
            legacyDefaults: ud
        )
    }

    private func makeMockHub(token: String) -> NativeMusicHub {
        let session = AuditMockURLProtocol.makeSession(token: token)
        let cred = makeIsolatedCredentials(token)
        return NativeMusicHub(
            netease: NativeNeteaseService(credentials: cred, session: session),
            qq: NativeQqService(credentials: cred, session: session),
            kugou: NativeKugouService(credentials: cred, session: session),
            apple: AppleCatalogService(session: session)
        )
    }

    private func jsonData(_ obj: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    // MARK: - V4-01: On-Demand Search Scope & Progressive Non-Blocking Delivery

    func testV4_01_OnDemandSearchSkipsUnusedEntitiesAndStreamsFastSourceFirst() async {
        let token = "v4-01-\(UUID().uuidString)"
        defer { AuditMockURLProtocol.unregister(token: token) }

        AuditMockURLProtocol.register(token: token) { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("music.163.com/api/cloudsearch/pc") {
                let body = req.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                if body.contains("type=100") {
                    return (200, self.jsonData(["result": ["artists": [["id": 6452, "name": "周杰伦", "albumSize": 20]]]]), 0.01)
                }
                return (200, self.jsonData(["result": ["songs": [["id": 186016, "name": "晴天", "dt": 269000, "ar": [["id": 6452, "name": "周杰伦"]], "al": ["id": 18905, "name": "叶惠美"]]]]]), 0.01)
            }
            if url.contains("gateway.kugou.com/v2/search/song") {
                return (200, self.jsonData(["data": ["lists": [["FileHash": "ABCDEF0123456789ABCDEF0123456789", "SongName": "晴天", "SingerName": "周杰伦", "AlbumName": "叶惠美", "Duration": 269]]]]), 0.01)
            }
            if url.contains("y.qq.com") {
                return (200, self.jsonData(["code": 0, "data": ["song": ["list": []], "zhida": [:]]]), 0.01)
            }
            if url.contains("itunes.apple.com/search") {
                // 刻意让 Apple 慢 350ms，验证快平台不会被慢平台阻塞
                return (200, self.jsonData(["results": [["wrapperType": "track", "kind": "song", "trackId": 9991, "trackName": "Sunny Day", "artistName": "Jay Chou", "collectionName": "Yeh Hui-Mei", "trackTimeMillis": 269000]]]), 0.35)
            }
            return (200, Data("{}".utf8), 0)
        }

        let hub = makeMockHub(token: token)
        let start = CFAbsoluteTimeGetCurrent()
        var firstYieldMs: Double?
        var updates: [CatalogSearchSourceUpdate] = []

        for await update in hub.searchCatalogProgressive(
            platforms: [.all],
            query: "晴天",
            storefront: .cn,
            scope: .songsAndArtists
        ) {
            if firstYieldMs == nil {
                firstYieldMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            }
            updates.append(update)
        }

        let urls = AuditMockURLProtocol.urls(for: token)
        XCTAssertEqual(updates.count, 4, "全平台应逐个产出 4 个平台增量")
        XCTAssertNotNil(firstYieldMs)
        XCTAssertLessThan(firstYieldMs ?? 999, 200, "首个快平台结果必须在慢平台(350ms)到达前先交付")
        XCTAssertFalse(urls.contains(where: { $0.contains("entity=album") }), "songsAndArtists 范围绝不应发 Apple 专辑请求")
        XCTAssertFalse(urls.contains(where: { $0.contains("v1/search/special") }), "songsAndArtists 范围绝不应发酷狗歌单请求")
        XCTAssertFalse(urls.contains(where: { $0.contains("client_music_search_songlist") }), "songsAndArtists 范围绝不应发 QQ 歌单请求")
        XCTAssertFalse(urls.contains(where: { $0.contains("&t=8") || $0.contains("?t=8") }), "songsAndArtists 范围绝不应发 QQ 专辑请求")
        XCTAssertLessThanOrEqual(urls.count, 8, "游客按需搜索总请求数应显著低于旧版 13-19 次")

        // 断网时应明确报告 succeeded == false，绝不伪装为确认空结果
        let offlineToken = "v4-01-offline-\(UUID().uuidString)"
        defer { AuditMockURLProtocol.unregister(token: offlineToken) }
        AuditMockURLProtocol.register(token: offlineToken) { _ in throw URLError(.notConnectedToInternet) }
        let offlineHub = makeMockHub(token: offlineToken)
        var offlineUpdates: [CatalogSearchSourceUpdate] = []
        for await u in offlineHub.searchCatalogProgressive(platforms: [.netease, .itunes], query: "晴天", storefront: .cn, scope: .songsAndArtists) {
            offlineUpdates.append(u)
        }
        XCTAssertEqual(offlineUpdates.count, 2)
        XCTAssertTrue(offlineUpdates.allSatisfy { !$0.succeeded }, "全部断网时必须标记 succeeded == false 以便前端展示重试")
    }

    // MARK: - V4-02: Primary Profile Returns Immediately & Lightweight Artist Enrichment

    func testV4_02_PrimaryArtistAndAlbumReturnImmediatelyWithoutWaitingForAppleEnrichment() async throws {
        let token = "v4-02-\(UUID().uuidString)"
        defer { AuditMockURLProtocol.unregister(token: token) }

        AuditMockURLProtocol.register(token: token) { req in
            let url = req.url?.absoluteString ?? ""
            if url.contains("music.163.com/api/v1/artist/6452") {
                return (200, self.jsonData([
                    "artist": ["id": 6452, "name": "周杰伦", "picUrl": "https://p1.music.126.net/jay.jpg"],
                    "hotSongs": [["id": 186016, "name": "晴天", "dt": 269000, "ar": [["id": 6452, "name": "周杰伦"]], "al": ["id": 18905, "name": "叶惠美"]]],
                ]), 0.02)
            }
            if url.contains("music.163.com/api/artist/albums/6452") {
                return (200, self.jsonData(["hotAlbums": [["id": 18905, "name": "叶惠美", "size": 11, "publishTime": 1059580800000]]]), 0.02)
            }
            if url.contains("music.163.com/api/artist/desc") {
                return (200, self.jsonData(["briefDesc": "华语流行歌手"]), 0.02)
            }
            if url.contains("music.163.com/api/v1/album/18905") {
                return (200, self.jsonData([
                    "album": ["id": 18905, "name": "叶惠美", "size": 1, "subType": "录音室版", "artist": ["id": 6452, "name": "周杰伦"]],
                    "songs": [["id": 186016, "name": "晴天", "dt": 269000, "ar": [["id": 6452, "name": "周杰伦"]], "al": ["id": 18905, "name": "叶惠美"]]],
                ]), 0.02)
            }
            if url.contains("itunes.apple.com/search") && url.contains("entity=musicArtist") {
                return (200, self.jsonData(["results": [["artistId": 300117, "artistName": "周杰伦", "primaryGenreName": "国语流行"]]]), 0.35)
            }
            if url.contains("itunes.apple.com/search") && url.contains("entity=album") {
                // 故意返回一个同名但不同艺人的错配项，验证严格匹配不会误混入
                return (200, self.jsonData(["results": [["collectionName": "叶惠美", "artistName": "TotallyDifferentArtist", "primaryGenreName": "Metal", "releaseDate": "1999-01-01T00:00:00Z"]]]), 0.02)
            }
            return (200, Data("{}".utf8), 0.35)
        }

        let hub = makeMockHub(token: token)
        let t0 = CFAbsoluteTimeGetCurrent()
        let artist = try await hub.fetchArtistProfile(backend: "netease", id: "6452", nameHint: "周杰伦", storefront: .cn)
        let primaryMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000

        XCTAssertEqual(artist.name, "周杰伦")
        XCTAssertEqual(artist.topSongs.count, 1)
        XCTAssertLessThan(primaryMs, 200, "主平台艺人正文返回不应等待 350ms 的 Apple 补全")
        XCTAssertFalse(AuditMockURLProtocol.urls(for: token).contains(where: { $0.contains("itunes.apple.com") }), "首屏主平台正文阶段不应等待任何 Apple 请求")

        // 后台轻量补全流派：仅允许发 1 次 musicArtist 搜索，禁止 lookup 专辑/歌曲
        let enriched = await hub.enrichArtistMetadata(for: artist, storefront: .cn)
        XCTAssertEqual(enriched?.genre, "国语流行")
        let urlsAfterEnrich = AuditMockURLProtocol.urls(for: token)
        XCTAssertFalse(urlsAfterEnrich.contains(where: { $0.contains("itunes.apple.com/lookup") }), "已有头像时补流派绝不应发起 Apple lookup")

        // 网易云专辑不应把发行类型 "录音室版" 当作 genre，且 Apple 错配艺人不得混入流派
        let album = try await hub.fetchAlbumProfile(backend: "netease", id: "18905", titleHint: "叶惠美", artistHint: "周杰伦", storefront: .cn)
        XCTAssertNil(album.genre, "不应将网易云发行类型 subType 误标为音乐流派")
        let enrichedAlbum = await hub.enrichAlbumMetadata(for: album, storefront: .cn)
        XCTAssertNil(enrichedAlbum, "艺人名不匹配的 Apple 候选绝不能混入错误流派或年份")
    }

    // MARK: - V4-03: Prefetch Dedup, Same-Title Album Isolation & Offline Retry

    @MainActor
    func testV4_03_PrefetchDedupSameTitleIsolationAndOfflineRetry() async throws {
        let token = "v4-03-\(UUID().uuidString)"
        defer { AuditMockURLProtocol.unregister(token: token) }

        final class OfflineSwitch: @unchecked Sendable {
            let lock = NSLock()
            var offline = false
            func set(_ v: Bool) { lock.lock(); offline = v; lock.unlock() }
            func get() -> Bool { lock.lock(); defer { lock.unlock() }; return offline }
        }
        let netSwitch = OfflineSwitch()

        AuditMockURLProtocol.register(token: token) { req in
            if netSwitch.get() {
                throw URLError(.notConnectedToInternet)
            }
            let url = req.url?.absoluteString ?? ""
            if url.contains("itunes.apple.com/lookup") && url.contains("id=555001") {
                return (200, self.jsonData(["results": [
                    ["wrapperType": "collection", "collectionId": 555001, "collectionName": "DedupAlbum", "artistName": "ArtistDedup"],
                    ["wrapperType": "track", "kind": "song", "trackId": 1, "trackName": "Song1", "artistName": "ArtistDedup", "collectionName": "DedupAlbum", "trackTimeMillis": 200000],
                ]]), 0.14)
            }
            if url.contains("itunes.apple.com/search") && url.contains("entity=album") {
                if url.contains("ArtistA") {
                    return (200, self.jsonData(["results": [["collectionId": 7001, "collectionName": "Home", "artistName": "ArtistA"]]]), 0.01)
                }
                if url.contains("ArtistB") {
                    return (200, self.jsonData(["results": [["collectionId": 7002, "collectionName": "Home", "artistName": "ArtistB"]]]), 0.01)
                }
            }
            if url.contains("itunes.apple.com/lookup") && url.contains("id=7001") {
                return (200, self.jsonData(["results": [
                    ["wrapperType": "collection", "collectionId": 7001, "collectionName": "Home", "artistName": "ArtistA"],
                    ["wrapperType": "track", "kind": "song", "trackId": 71, "trackName": "Home A", "artistName": "ArtistA", "collectionName": "Home", "trackTimeMillis": 180000],
                ]]), 0.01)
            }
            if url.contains("itunes.apple.com/lookup") && url.contains("id=7002") {
                return (200, self.jsonData(["results": [
                    ["wrapperType": "collection", "collectionId": 7002, "collectionName": "Home", "artistName": "ArtistB"],
                    ["wrapperType": "track", "kind": "song", "trackId": 72, "trackName": "Home B", "artistName": "ArtistB", "collectionName": "Home", "trackTimeMillis": 190000],
                ]]), 0.01)
            }
            if url.contains("music.163.com/api/v1/artist/8888") {
                return (200, self.jsonData([
                    "artist": ["id": 8888, "name": "RecoveredArtist"],
                    "hotSongs": [["id": 9001, "name": "RecoveredSong", "dt": 210000, "ar": [["id": 8888, "name": "RecoveredArtist"]], "al": ["id": 1, "name": "Alb"]]],
                ]), 0.01)
            }
            return (200, self.jsonData(["hotAlbums": [], "briefDesc": ""]), 0.01)
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("v4-03-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = PlayerStore(
            library: LibraryStore(storageDirectory: tempDir),
            mirrorStore: LibraryMirrorStore(providers: [:], storageDirectory: tempDir.appendingPathComponent("mirrors")),
            defaults: UserDefaults(suiteName: "com.glowmusic.tests.v403.\(UUID().uuidString)")!,
            musicHub: makeMockHub(token: token)
        )

        // (a) 预取与进入页面间隔 25ms 并发请求同一专辑，只能发 1 次底层 Apple lookup
        let firstTask = Task { try await store.fetchAlbumProfile(backend: "itunes", id: "555001", titleHint: "DedupAlbum", artistHint: "ArtistDedup") }
        try? await Task.sleep(nanoseconds: 25_000_000)
        let secondTask = Task { try await store.fetchAlbumProfile(backend: "itunes", id: "555001", titleHint: "DedupAlbum", artistHint: "ArtistDedup") }
        let (a1, a2) = try await (firstTask.value, secondTask.value)
        XCTAssertEqual(a1.id, "555001")
        XCTAssertEqual(a2.id, "555001")
        let lookup555Count = AuditMockURLProtocol.urls(for: token).filter { $0.contains("id=555001") }.count
        XCTAssertEqual(lookup555Count, 1, "预取与进页并发进入同一专辑应合并为 1 次底层请求")

        // (b) 无 ID 的同名专辑（以及酷狗占位 "0"）必须按艺人隔离，绝不串页
        XCTAssertNil(PlayerStore.normalizedCatalogEntityID("0", backend: "kugou"), "占位 0 不得视为有效实体 ID")
        let homeA = try await store.fetchAlbumProfile(backend: "itunes", id: "", titleHint: "Home", artistHint: "ArtistA")
        let homeB = try await store.fetchAlbumProfile(backend: "itunes", id: "", titleHint: "Home", artistHint: "ArtistB")
        XCTAssertEqual(homeA.artist, "ArtistA")
        XCTAssertEqual(homeB.artist, "ArtistB", "ArtistB 的《Home》绝不能命中 ArtistA 的缓存")

        // (c) 断网失败绝不能写入空档案缓存；网络恢复后普通重进应立即重试成功
        netSwitch.set(true)
        do {
            _ = try await store.fetchArtistProfile(backend: "netease", id: "8888", nameHint: "RecoveredArtist", forceRefresh: false)
            XCTFail("全分支断网时应抛出错误，而非返回占位空档案")
        } catch {
            // expected
        }
        XCTAssertNil(store.cachedArtistProfile(backend: "netease", id: "8888", name: "RecoveredArtist"))

        netSwitch.set(false)
        let recovered = try await store.fetchArtistProfile(backend: "netease", id: "8888", nameHint: "RecoveredArtist", forceRefresh: false)
        XCTAssertEqual(recovered.topSongs.first?.title, "RecoveredSong", "网络恢复后普通重进应能重新拉取成功")
    }

    // MARK: - V4-04: Mirror Refresh Monotonicity, In-Flight Delta, Partial Protection & Off-Main Persistence

    @MainActor
    func testV4_04_MirrorRefreshOrderingInFlightDeltaPartialProtectionAndAsyncPersistence() async {
        final class ControlledProvider: AccountLibraryProvider, @unchecked Sendable {
            let lock = NSLock()
            var callCount = 0
            var handler: ((Int, AccountScope) async throws -> PlatformLibrarySnapshot)?

            private func beginCall() -> (Int, ((Int, AccountScope) async throws -> PlatformLibrarySnapshot)?) {
                lock.withLock {
                    callCount += 1
                    return (callCount, handler)
                }
            }

            func resetCallCount() {
                lock.withLock { callCount = 0 }
            }

            func fetchSnapshot(for scope: AccountScope) async throws -> PlatformLibrarySnapshot {
                let (idx, h) = beginCall()
                return try await h!(idx, scope)
            }
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("v4-04-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let provider = ControlledProvider()
        let v1Track = TrackItem(id: "ne:1", rawId: "1", backend: "netease", title: "OldV1", artist: "A")
        let v2Track = TrackItem(id: "ne:2", rawId: "2", backend: "netease", title: "NewV2", artist: "A")
        let inFlightLikedTrack = TrackItem(id: "ne:99", rawId: "99", backend: "netease", title: "JustLiked", artist: "A")

        provider.handler = { idx, scope in
            if idx == 1 {
                // 先发慢刷新（返回旧版 v1）
                try? await Task.sleep(nanoseconds: 140_000_000)
                return PlatformLibrarySnapshot(
                    provider: "netease", accountKey: scope.accountKey, generation: scope.generation,
                    snapshotVersion: 1, likedContainerId: "pl", likedDirId: nil,
                    likedTracks: [v1Track], createdPlaylists: [], collectedPlaylists: [],
                    likedSongKeys: [v1Track.resolvedOrigin.strictKey], kugouFileIdByHash: [:],
                    coverage: .complete, lastSyncedAt: Date().timeIntervalSince1970
                )
            }
            // 后发快刷新（返回新版 v2）
            try? await Task.sleep(nanoseconds: 20_000_000)
            return PlatformLibrarySnapshot(
                provider: "netease", accountKey: scope.accountKey, generation: scope.generation,
                snapshotVersion: 2, likedContainerId: "pl", likedDirId: nil,
                likedTracks: [v2Track], createdPlaylists: [], collectedPlaylists: [],
                likedSongKeys: [v2Track.resolvedOrigin.strictKey], kugouFileIdByHash: [:],
                coverage: .complete, lastSyncedAt: Date().timeIntervalSince1970
            )
        }

        let mirror = LibraryMirrorStore(providers: [.netease: provider], storageDirectory: dir, persistenceDebounceNs: 30_000_000)
        let scope = mirror.updateAccount(platform: .netease, accountKey: "u100")!

        // (a) 先发慢刷新、20ms 后发强制快刷新，最终结果必须停留在新版 v2 而不得回退 v1
        let slowTask = Task { @MainActor in await mirror.refresh(platform: .netease, force: true) }
        try? await Task.sleep(nanoseconds: 20_000_000)
        let fastTask = Task { @MainActor in await mirror.refresh(platform: .netease, force: true) }
        await fastTask.value
        await slowTask.value

        XCTAssertEqual(mirror.snapshot(for: .netease)?.likedTracks.first?.rawId, "2", "先发慢刷新绝不能回退覆盖后发快刷新")

        // (b) 刷新途中确认收藏 + 非强制并发合并
        provider.resetCallCount()
        provider.handler = { _, scope in
            try? await Task.sleep(nanoseconds: 80_000_000)
            return PlatformLibrarySnapshot(
                provider: "netease", accountKey: scope.accountKey, generation: scope.generation,
                snapshotVersion: 3, likedContainerId: "pl", likedDirId: nil,
                likedTracks: [v2Track], createdPlaylists: [], collectedPlaylists: [],
                likedSongKeys: [v2Track.resolvedOrigin.strictKey], kugouFileIdByHash: [:],
                coverage: .complete, lastSyncedAt: Date().timeIntervalSince1970
            )
        }

        let r1 = Task { @MainActor in await mirror.refresh(platform: .netease, force: true) }
        try? await Task.sleep(nanoseconds: 15_000_000)
        // 在途期间并发发一次非强制刷新，应合并为 1 次请求
        let r2 = Task { @MainActor in await mirror.refresh(platform: .netease, force: false) }
        mirror.applyConfirmedFavorite(true, track: inFlightLikedTrack, origin: inFlightLikedTrack.resolvedOrigin, in: scope)
        await r1.value
        await r2.value

        XCTAssertEqual(provider.callCount, 1, "同账号并发非强制刷新应合并为 1 次底层请求")
        XCTAssertTrue(
            mirror.snapshot(for: .netease)?.likedSongKeys.contains(inFlightLikedTrack.resolvedOrigin.strictKey) == true,
            "刷新在途期间已确认的新收藏绝不能被旧服务端快照冲掉"
        )

        // (c) 分页中断返回 .partial 时，不得降级覆盖已有完整快照
        provider.handler = { _, scope in
            PlatformLibrarySnapshot(
                provider: "netease", accountKey: scope.accountKey, generation: scope.generation,
                snapshotVersion: 4, likedContainerId: "pl", likedDirId: nil,
                likedTracks: [v1Track], createdPlaylists: [], collectedPlaylists: [],
                likedSongKeys: [v1Track.resolvedOrigin.strictKey], kugouFileIdByHash: [:],
                coverage: .partial, lastSyncedAt: Date().timeIntervalSince1970
            )
        }
        await mirror.refresh(platform: .netease, force: true)
        XCTAssertEqual(mirror.snapshot(for: .netease)?.coverage, .complete, "分页中断的残缺结果不得覆盖已有完整快照")
        XCTAssertTrue(mirror.snapshot(for: .netease)?.likedSongKeys.contains(v2Track.resolvedOrigin.strictKey) == true)

        // (d) 后台持久化写入：落盘成功且登出后旧代次待写被清理
        await mirror.flushPersistence()
        let diag = await mirror.persistenceDiagnostics()
        XCTAssertGreaterThanOrEqual(diag.writeCount, 1)
        XCTAssertNil(diag.lastError)
    }

    // MARK: - V4-05: Hidden AudioBeatAnalyzer DSP Gate

    func testV4_05_HiddenAudioBeatDSPSkipsAnalysisAndResumesCleanly() {
        let analyzer = AudioBeatAnalyzer(initialVisualConsumerActive: false)
        let ctx = AudioTapDSPContext(analyzer: analyzer, generation: 1)
        ctx.prepare(maxFrames: 1024, sampleRate: 44_100)

        var samples = [Float](repeating: 0, count: 1024)
        for i in 0..<samples.count {
            samples[i] = sinf(2 * .pi * 55.0 * Float(i) / 44_100.0) * 0.9
        }

        samples.withUnsafeMutableBufferPointer { buf in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(
                    mNumberChannels: 1,
                    mDataByteSize: UInt32(buf.count * MemoryLayout<Float>.stride),
                    mData: buf.baseAddress
                )
            )
            // 隐藏态喂 5 个缓冲：必须全部跳过滤波
            for i in 0..<5 {
                ctx.analyze(bufferList: &abl, frameCount: buf.count, startMediaTimeSec: Double(i) * 0.023)
            }
            XCTAssertEqual(ctx.skippedBufferCount, 5)
            XCTAssertEqual(ctx.analyzedBufferCount, 0)

            // 恢复可见后再喂 5 个缓冲：应立即恢复分析
            analyzer.setVisualConsumerActive(true)
            for i in 5..<10 {
                ctx.analyze(bufferList: &abl, frameCount: buf.count, startMediaTimeSec: Double(i) * 0.023)
            }
            XCTAssertEqual(ctx.analyzedBufferCount, 5)
        }
    }

    // MARK: - V4-06: Startup Artwork / StoreID Lookup Uses Single Songs-Only Request Per Storefront

    func testV4_06_LookupItunesTrackUsesSingleSongsOnlyRequestPerStorefront() async {
        let token = "v4-06-\(UUID().uuidString)"
        defer { AuditMockURLProtocol.unregister(token: token) }

        AuditMockURLProtocol.register(token: token) { _ in
            (200, self.jsonData(["results": [[
                "wrapperType": "track",
                "kind": "song",
                "trackId": 1234567,
                "trackName": "青花瓷",
                "artistName": "周杰伦",
                "collectionName": "我很忙",
                "trackTimeMillis": 239000,
                "artworkUrl100": "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg",
            ]]]), 0.005)
        }

        let hub = makeMockHub(token: token)
        let hit = await hub.lookupItunesTrack(title: "青花瓷", artist: "周杰伦", storefront: .cn)
        let urls = AuditMockURLProtocol.urls(for: token)
        XCTAssertEqual(hit?.rawId, "1234567")
        XCTAssertEqual(urls.count, 1, "单区命中时仅应发 1 次 entity=song 请求")
        XCTAssertTrue(urls.first?.contains("entity=song") == true)
        XCTAssertFalse(urls.contains(where: { $0.contains("entity=album") || $0.contains("entity=musicArtist") }))
    }
}


extension MusicProfileAndSyncTests {
    private func song(_ id: String) -> TrackItem {
        TrackItem(id: "ne:\(id)", rawId: id, backend: "netease", title: id, artist: "Test", album: "Test",
                  origin: TrackOrigin(provider: "netease", namespace: "song_id", songID: id, storefront: nil))
    }

    @MainActor
    func testLocalLibraryActionsNeverWriteOrClearPlatformLike() async throws {
        let dir = makeTempDir("membership")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = LibraryStore(storageDirectory: dir)
        let player = PlayerStore(library: library, defaults: makeTestDefaults("membership"))
        let mirror = LibraryMirrorStore(providers: [:], storageDirectory: dir)
        let scope = try XCTUnwrap(mirror.updateAccount(platform: .netease, accountKey: "1"))
        let provider = MockFavoriteSyncProvider()
        let coord = FavoriteCoordinator(library: library, mirrorStore: mirror, providers: [.netease: provider],
                                        defaults: makeTestDefaults("membership-sync"))
        let track = song("12")
        mirror.applyConfirmedFavorite(true, track: track, origin: track.resolvedOrigin, in: scope)
        XCTAssertTrue(coord.isTrackLiked(track))
        XCTAssertFalse(player.isTrackInLocalLibrary(track))
        XCTAssertTrue(player.toggleLocalLibrary(track))
        XCTAssertEqual(library.favorites.first?.rawId, "12")
        XCTAssertFalse(player.toggleLocalLibrary(track))
        XCTAssertTrue(coord.isTrackLiked(track))
        coord.setSyncEnabled(false, for: .netease)
        XCTAssertFalse(coord.isTrackLiked(track))
        coord.toggleFavorite(for: track)
        XCTAssertTrue(coord.isTrackLiked(track))
        XCTAssertTrue(player.isTrackInLocalLibrary(track))
        coord.toggleFavorite(for: track)
        XCTAssertFalse(coord.isTrackLiked(track))
        XCTAssertTrue(player.isTrackInLocalLibrary(track))
        coord.setSyncEnabled(true, for: .netease)
        XCTAssertTrue(coord.isTrackLiked(track))
        await coord.waitUntilIdle()
        XCTAssertTrue(provider.writes.isEmpty)
        await mirror.flushPersistence()
        library.flushPendingWrites()
    }

    @MainActor
    func testLibraryMigratesLegacyBackupAndPersistsIndependentStars() throws {
        let dir = makeTempDir("migration")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = LibraryStore(storageDirectory: dir)
        let a = song("1"), b = song("2")
        let legacy = LibraryBackupBundle(favorites: [a], recent: [])
        _ = try library.importBackupData(JSONEncoder().encode(legacy), replace: true)
        XCTAssertTrue(library.isFavorite(a))
        library.setMembership(false, track: a)
        library.setMembership(true, track: b)
        library.flushPendingWrites()
        let restored = LibraryStore(storageDirectory: dir)
        XCTAssertTrue(restored.isFavorite(a))
        XCTAssertFalse(restored.containsTrack(a))
        XCTAssertFalse(restored.isFavorite(b))
        XCTAssertTrue(restored.containsTrack(b))
        let data = try restored.exportBackupData()
        _ = try library.importBackupData(data, replace: true)
        XCTAssertTrue(library.isFavorite(a))
        XCTAssertFalse(library.isFavorite(b))
        library.flushPendingWrites()
    }

    @MainActor
    func testCancelledWriteCannotCommitOrCleanUpReplacement() async throws {
        let dir = makeTempDir("replacement")
        defer { try? FileManager.default.removeItem(at: dir) }
        let mirror = LibraryMirrorStore(providers: [:], storageDirectory: dir)
        _ = mirror.updateAccount(platform: .netease, accountKey: "1")
        let provider = MockFavoriteSyncProvider()
        let lib = LibraryStore(storageDirectory: dir)
        let coord = FavoriteCoordinator(library: lib, mirrorStore: mirror, providers: [.netease: provider],
                                        defaults: makeTestDefaults("replacement"))
        var notices: [String] = []
        coord.onSyncResultNotice = { notices.append($0) }
        let entered = expectation(description: "first request")
        var resume: CheckedContinuation<Void, Never>?
        provider.setHandler = { desired, _, _, _ in
            if desired {
                await withCheckedContinuation { resume = $0; entered.fulfill() }
            } else {
                try await Task.sleep(for: .milliseconds(25))
            }
            return .confirmed
        }
        let track = song("13")
        coord.setFavorite(true, for: track)
        await fulfillment(of: [entered], timeout: 2)
        coord.setSyncEnabled(false, for: .netease)
        coord.setSyncEnabled(true, for: .netease)
        coord.setFavorite(false, for: track)
        resume?.resume()
        await coord.waitUntilIdle()
        XCTAssertEqual(provider.writes.map(\.desired), [true, false])
        XCTAssertEqual(notices.count, 1)
        XCTAssertFalse(coord.isTrackLiked(track))
        await mirror.flushPersistence()
        lib.flushPendingWrites()
    }

    @MainActor
    func testCappedMirrorUpdatesWithoutProvingAbsenceAndUsesTTL() async {
        let dir = makeTempDir("capped")
        defer { try? FileManager.default.removeItem(at: dir) }
        let mock = MockAccountLibraryProvider()
        let mirror = LibraryMirrorStore(providers: [.netease: mock], storageDirectory: dir)
        let track = song("14")
        mock.handler = { scope in
            var snap = PlatformLibrarySnapshot.empty(provider: scope.provider, accountKey: scope.accountKey)
            snap.coverage = .capped
            snap.likedSongKeys.insert(track.resolvedOrigin.strictKey)
            return snap
        }
        _ = mirror.updateAccount(platform: .netease, accountKey: "2")
        await mirror.refresh(platform: .netease)
        await mirror.refresh(platform: .netease)
        XCTAssertEqual(mock.callCount, 1)
        XCTAssertEqual(mirror.remoteFavoriteState(for: track.resolvedOrigin), .liked)
        XCTAssertEqual(mirror.remoteFavoriteState(for: song("15").resolvedOrigin), .unknown)
        XCTAssertEqual(RemoteFavoriteState.fromPage(found: false, complete: false), .unknown)
        XCTAssertEqual(RemoteFavoriteState.fromPage(found: false, complete: true), .unliked)
        await mirror.flushPersistence()
    }

    @MainActor
    func testPersistenceRejectsLateSaveAndMergesColdStartEdits() async throws {
        let dir = makeTempDir("restore")
        defer { try? FileManager.default.removeItem(at: dir) }
        let disk = LibraryMirrorPersistenceActor(storageDirectory: dir, debounceNanoseconds: 0)
        var snap = PlatformLibrarySnapshot.empty(provider: "netease", accountKey: "1")
        let first = song("16"), second = song("17")
        snap.snapshotVersion = 8
        snap.likedTracks = [first]
        snap.likedSongKeys = [first.resolvedOrigin.strictKey]
        snap.coverage = .complete
        await disk.scheduleSave(snap, platform: .netease)
        snap.snapshotVersion = 7
        snap.likedTracks = []
        await disk.scheduleSave(snap, platform: .netease)
        let mirror = LibraryMirrorStore(providers: [:], storageDirectory: dir)
        let scope = try XCTUnwrap(mirror.updateAccount(platform: .netease, accountKey: "1"))
        mirror.applyConfirmedFavorite(true, track: second, origin: second.resolvedOrigin, in: scope)
        await mirror.flushPersistence()
        let loaded = await disk.loadSnapshot(platform: .netease, accountKey: "1")
        XCTAssertEqual(loaded?.likedTracks.map(\.rawId), ["17", "16"])
        XCTAssertEqual(loaded?.coverage, .complete)
    }

    @MainActor
    func testDuplicateQueueKeepsSelectedOccurrenceThroughTail() throws {
        let dir = makeTempDir("duplicate")
        defer { try? FileManager.default.removeItem(at: dir) }
        let player = PlayerStore(library: LibraryStore(storageDirectory: dir), defaults: makeTestDefaults("duplicate"))
        defer { player.audio.stopForTrackSwitch() }
        let a = BuiltInDemoTracks.all[0], b = BuiltInDemoTracks.all[1]
        player.playTrack(a, inQueue: [a,b,a], at: 2)
        XCTAssertEqual(player.queueIndex, 2)
        player.previousTrack()
        XCTAssertEqual(player.queueIndex, 1)
        player.nextTrack()
        XCTAssertEqual(player.queueIndex, 2)
        player.repeatMode = .off
        try XCTUnwrap(player.audio.onTrackEnded)()
        XCTAssertEqual(player.queueIndex, 2)
        XCTAssertFalse(player.isPlaying)
    }

    @MainActor
    func testWebStageRestoresColdAndWarmMetalTracksAndClock() {
        var events: [String] = []
        let stage = LyricStageController { method, payload in
            if method == "loadTrack" { events.append(payload["title"] as? String ?? "") }
            if method == "syncClock" { events.append(String(payload["positionSec"] as? Double ?? -1)) }
        }
        for i in 1...2 {
            if i == 2 { stage.setBackend(.metal) }
            stage.loadTrack(id: "\(i)", title: "t\(i)", artist: "a", album: "b", durationSec: 12, coverDataUrl: nil,
                            lyricFormat: .lrc, lyricContent: "", translationLrc: nil, manualGlowTrackKey: nil)
            stage.syncClock(trackKey: "\(i)", positionSec: Double(i), durationSec: 12, isPlaying: false, timelineSeq: i)
            stage.setBackend(.webgl2)
            if i == 1 { stage.handleReady() }
        }
        XCTAssertEqual(events, ["t1", "1.0", "t2", "2.0"])
    }

    func testLyricsCleanupDoesNotEvictLongLivedIndexes() throws {
        let dir = makeTempDir("cleanup")
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = dir.appendingPathComponent("lunabeat-songs.json")
        try Data("[]".utf8).write(to: index)
        try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: index.path)
        for i in 0...500 { try Data().write(to: dir.appendingPathComponent("v1-\(i).json")) }
        NativeLyricsService.pruneDiskCacheDirectory(dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: index.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).count, 501)
    }

    func testReleaseOrderingUsesMonthDayAndNegativeTimestamps() {
        let cards = ["2024年9月2日", "2024年12月2日", "2024-12-10"].map {
            CatalogCard(id: $0, kind: "album", backend: "qq", title: $0, subtitle: "", artworkUrl: "", releaseDate: $0, releaseYear: "2024")
        }
        XCTAssertEqual(AppleCatalogService.classifyArtistReleases(cards).0?.title, "2024-12-10")
        XCTAssertEqual(AppleCatalogService.formatChineseDate(millis: -315619200000).year, "1960")
    }

    func testCompactLandscapeDoesNotUseTabletGeometry() {
        let phone = CGSize(width: 844, height: 390)
        XCTAssertFalse(PlayerLayout.tabletSplit(phone))
        XCTAssertTrue(PlayerLayout.shortLandscape(phone))
        let tablet = CGSize(width: 1366, height: 1024)
        XCTAssertTrue(PlayerLayout.tabletSplit(tablet))
        XCTAssertLessThan(PlayerLayout.lyricStart(tablet), tablet.width * 0.46)
        XCTAssertEqual(PlayerLayout.lyricStart(CGSize(width: 768, height: 1024)), 0)
    }
}

extension AuditV4PerformanceAndSyncTests {
    func testOfflineIdentityIsBoundToVerifiedCookieAndRejectsMismatchedUID() async throws {
        let token = UUID().uuidString
        let credentials = KeychainCredentialStore(service: token, backend: TestMemoryCredentialBackend(),
                                                  legacyDefaults: UserDefaults(suiteName: token)!)
        defer { AuditMockURLProtocol.unregister(token: token) }
        AuditMockURLProtocol.register(token: token) { _ in
            (200, self.jsonData(["code": 200, "profile": ["userId": 42, "nickname": "test"]]), 0)
        }
        let service = NativeNeteaseService(credentials: credentials, session: AuditMockURLProtocol.makeSession(token: token))
        _ = await service.saveCookie("MUSIC_U=test-a")
        let verified = await service.verifyAccount()
        XCTAssertEqual(verified.uid, 42)
        AuditMockURLProtocol.register(token: token) { _ in (500, Data(), 0) }
        let offline = await service.verifyAccount()
        XCTAssertEqual(offline.uid, 42)
        _ = await service.saveCookie("MUSIC_U=test-b")
        let changed = await service.verifyAccount()
        XCTAssertFalse(changed.loggedIn)
        let before = AuditMockURLProtocol.urls(for: token).count
        do {
            _ = try await service.setSongFavorite(songId: "123", like: true, uid: 42)
            XCTFail("Mismatched account must be rejected before any request")
        } catch { XCTAssertEqual((error as NSError).code, 401) }
        XCTAssertEqual(AuditMockURLProtocol.urls(for: token).count, before)
    }
}


extension AuditV4PerformanceAndSyncTests {
    func testQQReadbackUsesOnePageAndDoesNotConfirmMissingTrack() async throws {
        let token = UUID().uuidString
        defer { AuditMockURLProtocol.unregister(token: token) }
        let store = KeychainCredentialStore(service: token, backend: TestMemoryCredentialBackend(),
                                            legacyDefaults: UserDefaults(suiteName: token)!)
        let service = NativeQqService(credentials: store, session: AuditMockURLProtocol.makeSession(token: token))
        _ = await service.saveCookie("uin=12345678; qm_keyst=test")
        let items = (1...100).map { ["mid": "song\($0)", "title": "Test"] }
        AuditMockURLProtocol.register(token: token) { _ in
            (200, self.jsonData(["pl": ["code": 0, "data": ["songlist": items, "total_song_num": 6000]]]), 0)
        }
        let origin = TrackOrigin(provider: "qq", namespace: "song_mid", songID: "other", storefront: nil)
        let state = try await service.favoriteStatus(origin: origin, disstid: "1234", accountKey: "12345678")
        XCTAssertEqual(state, .unknown)
        XCTAssertEqual(AuditMockURLProtocol.urls(for: token).count, 1)
    }

    func testQQAndKugouAccountMismatchStopsBeforeNetwork() async throws {
        let token = UUID().uuidString
        defer { AuditMockURLProtocol.unregister(token: token) }
        AuditMockURLProtocol.register(token: token) { _ in throw URLError(.unsupportedURL) }
        let store = KeychainCredentialStore(service: token, backend: TestMemoryCredentialBackend(),
                                            legacyDefaults: UserDefaults(suiteName: token)!)
        let session = AuditMockURLProtocol.makeSession(token: token)
        let qq = NativeQqService(credentials: store, session: session)
        let kg = NativeKugouService(credentials: store, session: session)
        _ = await qq.saveCookie("uin=12345678; qm_keyst=test")
        await kg.persistSession(.init(token: "mock", userid: "12345678", nickname: "Test", avatarUrl: "", dfid: "-"))
        let track = TrackItem(id: "test", rawId: "123", backend: "qq", title: "T", artist: "A", album: "")
        do {
            _ = try await qq.setSongFavorite(track: track, like: true, expectedAccountKey: "99")
            XCTFail("QQ stale account")
        } catch { XCTAssertEqual((error as NSError).code, 401) }
        do {
            _ = try await kg.setSongFavorite(track: track, like: false, likedFileIdHint: "3", expectedAccountKey: "99")
            XCTFail("Kugou stale account")
        } catch { XCTAssertEqual((error as NSError).code, 401) }
        XCTAssertTrue(AuditMockURLProtocol.urls(for: token).isEmpty)
    }

    func testKugouCrossPlatformRecoveryDoesNotRequeryOriginalProvider() async {
        let token = UUID().uuidString
        defer { AuditMockURLProtocol.unregister(token: token) }
        AuditMockURLProtocol.register(token: token) { _ in (200, self.jsonData([:]), 0) }
        let track = TrackItem(id: "kg:123", rawId: "123", backend: "kugou", title: "Test", artist: "Test", album: "")
        let result = await makeMockHub(token: token).resolveTrackStream(
            track: track, neteaseQuality: .standard, qqQuality: .mp3_128, skipOriginal: true
        )
        XCTAssertNil(result)
        let requests = AuditMockURLProtocol.urls(for: token)
        XCTAssertTrue(requests.contains { $0.contains("qq.com") })
        XCTAssertTrue(requests.contains { $0.contains("163.com") })
        XCTAssertFalse(requests.contains { $0.contains("kugou.com") })
    }
}

extension MusicProfileAndSyncTests {
    @MainActor
    func testRemovingKugouLikeInvalidatesEntryID() async throws {
        let dir = makeTempDir("fileID")
        defer { try? FileManager.default.removeItem(at: dir) }
        let mirror = LibraryMirrorStore(providers: [:], storageDirectory: dir)
        let scope = try XCTUnwrap(mirror.updateAccount(platform: .kugou, accountKey: "1"))
        let origin = TrackOrigin(provider: "kugou", namespace: "hash", songID: "ABC", storefront: nil)
        mirror.cacheKugouFileId("101", forHash: "ABC", in: scope)
        mirror.cacheKugouFileId("<null>", forHash: "ABC", in: scope)
        XCTAssertEqual(mirror.snapshot(for: .kugou)?.kugouFileIdByHash["abc"], "101")
        mirror.applyConfirmedFavorite(false, track: song("1"), origin: origin, in: scope)
        await mirror.flushPersistence()
        XCTAssertNil(mirror.snapshot(for: .kugou)?.kugouFileIdByHash["abc"])
    }

    // MARK: - v4.0.2 Bug-Fix Regressions (Artist Trad/Simp, Auto-Checked Lyric Source, QQ Liked Recovery)

    @MainActor
    func testArtistLookupFoldsTraditionalSimplifiedAndPrefersOfficialArtistWithGenre() {
        let officialJay: [String: Any] = [
            "artistId": 300117743,
            "artistName": "周杰倫",
            "primaryGenreName": "國語流行樂",
        ]
        let fakeJay: [String: Any] = [
            "artistId": 1639252580,
            "artistName": "周杰伦",
        ]

        // Apple HK/TW/US 搜索「周杰伦」时首位为官方繁体「周杰倫」、次位为无流派山寨「周杰伦」
        let pickedNormal = AppleCatalogService.selectBestArtistCandidate(from: [officialJay, fakeJay], query: "周杰伦")
        XCTAssertEqual(pickedNormal?["artistId"] as? Int, 300117743, "应先做繁简归一化并命中官方繁体周杰倫")

        // 即使无流派同名山寨账号排在前列，也应优先选择带主音乐流派的官方艺人
        let pickedReversed = AppleCatalogService.selectBestArtistCandidate(from: [fakeJay, officialJay], query: "周杰伦")
        XCTAssertEqual(pickedReversed?["artistId"] as? Int, 300117743, "应优先命中具 primaryGenreName 的官方艺人")

        // PlayerStore 艺人缓存键也应将繁简同名归一化为同一个键
        let dir = makeTempDir("artist-key")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlayerStore(library: LibraryStore(storageDirectory: dir), defaults: makeTestDefaults("artist-key"))
        let keySimp = store.artistProfileCacheKey(backend: "apple_music", id: "", name: "周杰伦", storefront: .hk)
        let keyTrad = store.artistProfileCacheKey(backend: "itunes", id: "", name: "周杰倫", storefront: .hk)
        XCTAssertEqual(keySimp, keyTrad, "繁简同名应共享同一艺人缓存键")
    }

    @MainActor
    func testLyricSourceMenuExcludesAutoAndChecksMatchedSource() {
        XCTAssertFalse(LyricSourcePref.manualCases.contains(.auto), "播放页单曲词源菜单不应再包含「自动最优」")
        XCTAssertEqual(LyricSourcePref.manualCases, [.ttml, .qq, .kugou, .netease, .soda, .lrclib])

        XCTAssertEqual(LyricSourcePref.fromMatched(sourceId: "kugou", sourceLabel: "酷狗音乐 (直连逐字)"), .kugou)
        XCTAssertEqual(LyricSourcePref.fromMatched(sourceId: "ttml", sourceLabel: "AMLL TTML (直连精校逐字)"), .ttml)
        XCTAssertEqual(LyricSourcePref.fromMatched(sourceId: nil, sourceLabel: "QQ 音乐 (直连逐字)"), .qq)
        XCTAssertEqual(LyricSourcePref.fromMatched(sourceId: "netease", sourceLabel: nil), .netease)
        XCTAssertEqual(LyricSourcePref.fromMatched(sourceId: "soda", sourceLabel: nil), .soda)
        XCTAssertEqual(LyricSourcePref.fromMatched(sourceId: "lrclib", sourceLabel: nil), .lrclib)

        let dir = makeTempDir("lyric-menu")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlayerStore(library: LibraryStore(storageDirectory: dir), defaults: makeTestDefaults("lyric-menu"))
        let trackA = TrackItem(id: "ne:1001", rawId: "1001", backend: "netease", title: "雪落下的声音", artist: "林俊杰")
        let trackB = TrackItem(id: "ne:1002", rawId: "1002", backend: "netease", title: "晴天", artist: "周杰伦")

        store.currentTrack = trackA
        store.currentMatchedLyricSource = .kugou
        XCTAssertEqual(store.lyricSourcePref(for: trackA), .auto, "底层全局自动策略仍保持 .auto")
        XCTAssertEqual(store.displayedLyricSource(for: trackA), .kugou, "菜单打勾项应自动落在当前实际命中的酷狗词源")

        // 单曲手动改选 QQ 音乐后，未切歌前立即呈现 QQ；另一首歌仍不带残留覆盖
        store.trackLyricSourcePrefs[trackA.canonicalKey] = .qq
        store.currentMatchedLyricSource = nil
        XCTAssertEqual(store.displayedLyricSource(for: trackA), .qq)
        XCTAssertNil(store.displayedLyricSource(for: trackB), "其他歌曲不受本曲手动覆盖影响")
    }

    @MainActor
    func testMirrorStorePassesKnownLikedContainerIdAndRecoversFromStaleWarning() async throws {
        final class FallbackAwareMockProvider: AccountLibraryProvider, @unchecked Sendable {
            let lock = NSLock()
            var receivedKnownIds: [String?] = []
            var step = 0

            private func recordStep(knownLikedContainerId: String?) -> Int {
                lock.withLock {
                    receivedKnownIds.append(knownLikedContainerId)
                    step += 1
                    return step
                }
            }

            func fetchSnapshot(for scope: AccountScope) async throws -> PlatformLibrarySnapshot {
                try await fetchSnapshot(for: scope, knownLikedContainerId: nil)
            }

            func fetchSnapshot(for scope: AccountScope, knownLikedContainerId: String?) async throws -> PlatformLibrarySnapshot {
                let currentStep = recordStep(knownLikedContainerId: knownLikedContainerId)

                let track = TrackItem(id: "qq:mid1", rawId: "mid1", backend: "qq", title: "奉献", artist: "韩寒")
                if currentStep == 2 {
                    // 模拟一次部分拉取失败，保留已有完整快照并写入黄色提示
                    return PlatformLibrarySnapshot(
                        provider: "qq", accountKey: scope.accountKey, generation: scope.generation,
                        snapshotVersion: 2, likedContainerId: nil, likedDirId: 201,
                        likedTracks: [], createdPlaylists: [], collectedPlaylists: [],
                        likedSongKeys: [], kugouFileIdByHash: [:], coverage: .partial, lastSyncedAt: Date().timeIntervalSince1970
                    )
                }
                return PlatformLibrarySnapshot(
                    provider: "qq", accountKey: scope.accountKey, generation: scope.generation,
                    snapshotVersion: UInt64(currentStep), likedContainerId: "888888", likedDirId: 201,
                    likedTracks: [track], createdPlaylists: [], collectedPlaylists: [],
                    likedSongKeys: [track.resolvedOrigin.strictKey], kugouFileIdByHash: [:],
                    coverage: .complete, lastSyncedAt: Date().timeIntervalSince1970
                )
            }
        }

        let dir = makeTempDir("qq-recover")
        defer { try? FileManager.default.removeItem(at: dir) }
        let provider = FallbackAwareMockProvider()
        let mirror = LibraryMirrorStore(providers: [.qq: provider], storageDirectory: dir)
        _ = mirror.updateAccount(platform: .qq, accountKey: "12345678")

        await mirror.refresh(platform: .qq, force: true)
        XCTAssertNil(mirror.errorMessage(for: .qq))
        XCTAssertEqual(mirror.snapshot(for: .qq)?.likedContainerId, "888888")

        // 第二次模拟残缺分页：保留旧快照并记录警告
        await mirror.refresh(platform: .qq, force: true)
        XCTAssertNotNil(mirror.errorMessage(for: .qq))
        XCTAssertEqual(mirror.snapshot(for: .qq)?.likedTracks.count, 1)

        // 第三次非强制刷新在存在遗留错误时不应被 90s 缓存拦住，且应把已知 likedContainerId 传入并清除黄字警告
        await mirror.refresh(platform: .qq, force: false)
        XCTAssertNil(mirror.errorMessage(for: .qq), "完整拉取恢复后应立即清除遗留黄色提示")
        XCTAssertEqual(provider.receivedKnownIds, [nil, "888888", "888888"])
    }
}

extension AuditV4PerformanceAndSyncTests {
    func testQQOverviewUsesFallbackLikedDisstidAndRetriesTransientPageFailure() async throws {
        let token = UUID().uuidString
        defer { AuditMockURLProtocol.unregister(token: token) }
        let store = KeychainCredentialStore(service: token, backend: TestMemoryCredentialBackend(),
                                            legacyDefaults: UserDefaults(suiteName: token)!)
        let service = NativeQqService(credentials: store, session: AuditMockURLProtocol.makeSession(token: token))
        _ = await service.saveCookie("uin=12345678; qm_keyst=test")

        final class AtomicCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() -> Int {
                lock.withLock {
                    value += 1
                    return value
                }
            }
        }
        let pageTwoCounter = AtomicCounter()

        AuditMockURLProtocol.register(token: token) { req in
            let urlStr = req.url?.absoluteString ?? ""
            if urlStr.contains("c.y.qq.com") {
                // 模拟老接口临时返回空结果，无法直接拿到 dirid=201
                return (200, self.jsonData(["code": 0, "data": [:]]), 0)
            }
            var bodyObj: [String: Any] = [:]
            if let body = req.httpBody,
               let parsed = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                bodyObj = parsed
            } else if let stream = req.httpBodyStream {
                stream.open()
                var data = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count)
                    if n > 0 { data.append(buf, count: n) } else { break }
                }
                stream.close()
                if let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    bodyObj = parsed
                }
            }
            if let pl = bodyObj["pl"] as? [String: Any],
               let param = pl["param"] as? [String: Any] {
                let begin = (param["song_begin"] as? Int) ?? 0
                let num = (param["song_num"] as? Int) ?? 100
                if begin == 0 {
                    let count = min(num, 300)
                    let items = (0..<count).map { ["mid": "mid_\($0)", "title": "Song \($0)"] }
                    return (200, self.jsonData([
                        "pl": [
                            "code": 0,
                            "data": [
                                "songlist": items,
                                "total_song_num": 554,
                                "hasmore": 1,
                            ],
                        ],
                    ]), 0)
                } else {
                    let attempt = pageTwoCounter.increment()
                    if attempt == 1 {
                        // 模拟第 2 页首轮网络抖动失败，验证自动重试恢复
                        return (500, Data(), 0)
                    }
                    let remaining = max(0, 554 - begin)
                    let count = min(num, remaining)
                    let items = (begin..<(begin + count)).map { ["mid": "mid_\($0)", "title": "Song \($0)"] }
                    let hasMore = (begin + count < 554) ? 1 : 0
                    return (200, self.jsonData([
                        "pl": [
                            "code": 0,
                            "data": [
                                "songlist": items,
                                "total_song_num": 554,
                                "hasmore": hasMore,
                            ],
                        ],
                    ]), 0)
                }
            }
            return (200, self.jsonData(["req": ["code": 40000]]), 0)
        }

        let payload = try await service.fetchUserLibraryOverview(
            expectedAccountKey: "12345678",
            fallbackLikedDisstid: "9654832328"
        )
        XCTAssertEqual(payload.likedDisstid, "9654832328")
        XCTAssertEqual(payload.likedTracks.count, 554)
        XCTAssertTrue(payload.isComplete, "兜底 likedDisstid + 分页重试后应完整拉取全部 554 首并标为 complete")
        XCTAssertFalse(payload.isCapped)
    }
}

extension MusicProfileAndSyncTests {
    @MainActor
    func testAppleMusicLibraryPrefersAllLibrarySongsAndSplitsPlaylists() {
        let s1 = AppleMusicLibraryService.SongRecord(
            persistentID: 100001, storeID: "1440857781", title: "晴天", artist: "周杰倫",
            album: "葉惠美", durationSec: 269.4, dateAdded: 1000, discNumber: 1, trackNumber: 3, isCloudItem: true
        )
        let s2 = AppleMusicLibraryService.SongRecord(
            persistentID: 100002, storeID: "", title: "本地无损曲", artist: "测试艺人",
            album: "测试专辑", durationSec: 201.0, dateAdded: 2000, discNumber: 1, trackNumber: 1, isCloudItem: false
        )
        let s3 = AppleMusicLibraryService.SongRecord(
            persistentID: 100003, storeID: "1440857799", title: "七里香", artist: "周杰倫",
            album: "七里香", durationSec: 299.0, dateAdded: 3000, discNumber: 1, trackNumber: 2, isCloudItem: true
        )

        let favPl = AppleMusicLibraryService.PlaylistRecord(
            persistentID: 9001, name: "喜爱歌曲", author: "", descriptionText: "",
            isSmart: true, isFolder: false, tracks: [s1]
        )
        let userPl = AppleMusicLibraryService.PlaylistRecord(
            persistentID: 9002, name: "开车听", author: "", descriptionText: "夜驾歌单",
            isSmart: false, isFolder: false, tracks: [s1, s3]
        )
        let applePl = AppleMusicLibraryService.PlaylistRecord(
            persistentID: 9003, name: "華語流行精選", author: "Apple Music", descriptionText: "编辑推荐",
            isSmart: false, isFolder: false, tracks: [s1, s2, s3]
        )
        let folderPl = AppleMusicLibraryService.PlaylistRecord(
            persistentID: 9004, name: "文件夹", author: "", descriptionText: "",
            isSmart: false, isFolder: true, tracks: [s1]
        )
        let emptyPl = AppleMusicLibraryService.PlaylistRecord(
            persistentID: 9005, name: "空歌单", author: "", descriptionText: "",
            isSmart: false, isFolder: false, tracks: []
        )

        let res = AppleMusicLibraryService.buildSnapshot(
            songs: [s1, s2, s3],
            playlists: [favPl, userPl, applePl, folderPl, emptyPl]
        )

        XCTAssertFalse(res.usedFavoritePlaylist, "资料库非空时应优先展示全部资料库歌曲")
        XCTAssertEqual(res.likedContainerId, AppleMusicLibraryService.allLibrarySongsContainerId)
        XCTAssertEqual(res.likedTracks.map(\.title), ["七里香", "本地无损曲", "晴天"], "资料库歌曲应按添加时间倒序排列")
        XCTAssertEqual(res.likedTracks[2].id, "apple_music:100001")
        XCTAssertEqual(res.likedTracks[2].artworkUrl, "am-art://100001")
        XCTAssertEqual(PlayerStore.extractAppleMusicStoreId(from: res.likedTracks[2]), "1440857781")
        XCTAssertNil(PlayerStore.extractAppleMusicStoreId(from: res.likedTracks[1]), "不应把系统媒体库 persistentID 误当成 Apple Music storeID")
        XCTAssertEqual(res.createdPlaylists.map(\.title), ["喜爱歌曲", "开车听"], "「喜爱歌曲」智能歌单应保留在歌单列表中，文件夹与空歌单应被过滤")
        XCTAssertEqual(res.createdPlaylists.last?.kind, "apple-library-playlist")
        XCTAssertEqual(res.createdPlaylists.last?.artworkUrl, "am-pl-art://9002")
        XCTAssertEqual(res.collectedPlaylists.map(\.title), ["華語流行精選"])
        XCTAssertTrue(res.isComplete)
        XCTAssertFalse(res.isCapped)
    }

    @MainActor
    func testAppleMusicLibraryFallsBackToFavoritePlaylistWhenSongsEmptyAndStaysReadOnlyForStars() {
        let favSong = AppleMusicLibraryService.SongRecord(
            persistentID: 200002, storeID: "200", title: "喜爱曲目", artist: "B",
            album: "", durationSec: 210, dateAdded: 500, discNumber: nil, trackNumber: nil, isCloudItem: true
        )
        let favPl = AppleMusicLibraryService.PlaylistRecord(
            persistentID: 8001, name: "Favorite Songs", author: "", descriptionText: "",
            isSmart: true, isFolder: false, tracks: [favSong]
        )

        let res = AppleMusicLibraryService.buildSnapshot(songs: [], playlists: [favPl])
        XCTAssertTrue(res.usedFavoritePlaylist)
        XCTAssertEqual(res.likedContainerId, "favorite-playlist:8001")
        XCTAssertEqual(res.likedTracks.map(\.title), ["喜爱曲目"])
        XCTAssertTrue(res.createdPlaylists.isEmpty, "兜底使用喜爱歌单时不应在歌单分组重复展示")

        // 验证 Apple Music 平台在 FavoriteCoordinator 中始终单向只读，点星标只写本地不报远端同步失败
        let dir = makeTempDir("am-readonly")
        defer { try? FileManager.default.removeItem(at: dir) }
        let library = LibraryStore(storageDirectory: dir)
        let mirror = LibraryMirrorStore(providers: [:], storageDirectory: dir.appendingPathComponent("mirrors"))
        let coord = FavoriteCoordinator(library: library, mirrorStore: mirror, defaults: makeTestDefaults("am-readonly"))
        XCTAssertFalse(SyncPlatform.appleMusic.supportsBidirectionalFavoriteSync)
        coord.setSyncEnabled(true, for: .appleMusic)
        XCTAssertFalse(coord.isSyncEnabled(for: .appleMusic))

        let track = res.likedTracks[0]
        XCTAssertFalse(track.resolvedOrigin.isStrictRemoteWritable)
        let notice = coord.setFavorite(true, for: track)
        XCTAssertEqual(notice, "已在本机标记喜欢")
        XCTAssertTrue(coord.isTrackLiked(track))
    }
}

extension AuditV4PerformanceAndSyncTests {
    func testAppleAlbumFallsBackAcrossStorefrontsWhenPrimaryHasNoTracks() async throws {
        let token = UUID().uuidString
        defer { AuditMockURLProtocol.unregister(token: token) }

        AuditMockURLProtocol.register(token: token) { req in
            let urlStr = req.url?.absoluteString ?? ""
            if urlStr.contains("country=us") {
                // 还原真机美区查《太陽之子》仅返回 1 条 collection 壳、0 首曲目的现象
                return (200, self.jsonData([
                    "resultCount": 1,
                    "results": [
                        [
                            "wrapperType": "collection",
                            "collectionId": 1887230874,
                            "collectionName": "太陽之子",
                            "artistId": 300117743,
                            "artistName": "Jay Chou",
                            "primaryGenreName": "Mandopop",
                            "releaseDate": "2026-03-25T07:00:00Z",
                            "trackCount": 13,
                        ],
                    ],
                ]), 0)
            }
            if urlStr.contains("country=hk") {
                return (200, self.jsonData([
                    "resultCount": 3,
                    "results": [
                        [
                            "wrapperType": "collection",
                            "collectionId": 1887230874,
                            "collectionName": "太陽之子",
                            "artistId": 300117743,
                            "artistName": "周杰倫",
                            "primaryGenreName": "國語流行樂",
                            "releaseDate": "2026-03-25T07:00:00Z",
                            "trackCount": 2,
                        ],
                        [
                            "wrapperType": "track",
                            "kind": "song",
                            "trackId": 1887230875,
                            "trackName": "太陽之子",
                            "artistId": 300117743,
                            "artistName": "周杰倫",
                            "collectionId": 1887230874,
                            "collectionName": "太陽之子",
                            "discNumber": 1,
                            "trackNumber": 1,
                            "trackTimeMillis": 230_000,
                        ],
                        [
                            "wrapperType": "track",
                            "kind": "song",
                            "trackId": 1887230876,
                            "trackName": "西西里",
                            "artistId": 300117743,
                            "artistName": "周杰倫",
                            "collectionId": 1887230874,
                            "collectionName": "太陽之子",
                            "discNumber": 1,
                            "trackNumber": 2,
                            "trackTimeMillis": 215_000,
                        ],
                    ],
                ]), 0)
            }
            return (200, self.jsonData(["resultCount": 0, "results": []]), 0)
        }

        let apple = AppleCatalogService(session: AuditMockURLProtocol.makeSession(token: token))
        let profile = try await apple.fetchAlbumProfile(
            id: "1887230874",
            titleHint: "太陽之子",
            artistHint: "Jay Chou",
            storefront: .us
        )
        XCTAssertEqual(profile.tracks.map(\.title), ["太陽之子", "西西里"], "主区服仅返回 collection 壳时应自动跨区拉取完整曲目列表")
    }

    func testAppleArtistProfileUnifiesToRichQQProfileForChineseAndAliasNames() async throws {
        let token = UUID().uuidString
        defer { AuditMockURLProtocol.unregister(token: token) }

        AuditMockURLProtocol.register(token: token) { req in
            let urlStr = req.url?.absoluteString ?? ""
            if urlStr.contains("smartbox_new.fcg") {
                return (200, self.jsonData([
                    "code": 0,
                    "data": [
                        "singer": [
                            "itemlist": [
                                ["mid": "0025NhlN2yWrP4", "name": "周杰伦"],
                            ],
                        ],
                    ],
                ]), 0)
            }
            if urlStr.contains("musicu.fcg") {
                var commCt: Int?
                if let body = req.httpBody,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                   let comm = obj["comm"] as? [String: Any] {
                    commCt = comm["ct"] as? Int
                } else if let stream = req.httpBodyStream {
                    stream.open()
                    var data = Data()
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let n = stream.read(&buf, maxLength: buf.count)
                        if n > 0 { data.append(buf, count: n) } else { break }
                    }
                    stream.close()
                    if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let comm = obj["comm"] as? [String: Any] {
                        commCt = comm["ct"] as? Int
                    }
                }
                // 还原 QQ 线上行为：ct != 24 时 GetAlbumList / GetSingerDetail 返回 104403
                if commCt != 24 {
                    return (200, self.jsonData([
                        "songs": ["code": 0, "data": ["songList": []]],
                        "albums": ["code": 104403, "data": ["albumList": []]],
                        "detail": ["code": 104403, "data": [:]],
                    ]), 0)
                }
                return (200, self.jsonData([
                    "songs": [
                        "data": [
                            "songList": [
                                [
                                    "songInfo": [
                                        "mid": "0039MnYb0qxYhV",
                                        "name": "晴天",
                                        "singer": [["mid": "0025NhlN2yWrP4", "name": "周杰伦"]],
                                        "album": ["mid": "000MkMni19ClKG", "name": "叶惠美"],
                                        "interval": 269,
                                    ],
                                ],
                            ],
                        ],
                    ],
                    "albums": [
                        "data": [
                            "albumList": [
                                [
                                    "albumMid": "0041WVfh2vtlJE",
                                    "albumName": "太阳之子",
                                    "publishDate": "2026-03-25",
                                    "totalNum": 13,
                                    "albumType": "录音室专辑",
                                ],
                            ],
                        ],
                    ],
                    "detail": [
                        "data": [
                            "singer_list": [
                                [
                                    "basic_info": ["name": "周杰伦"],
                                    "ex_info": ["desc": "华语流行乐男歌手"],
                                    "pic": ["pic": "https://y.gtimg.cn/music/photo_new/T001R300x300M0000025NhlN2yWrP4.jpg"],
                                ],
                            ],
                        ],
                    ],
                ]), 0)
            }
            return (200, self.jsonData(["resultCount": 0, "results": []]), 0)
        }

        let hub = makeMockHub(token: token)
        let profile = try await hub.fetchArtistProfile(
            backend: "apple_music",
            id: "300117743",
            nameHint: "周杰倫",
            storefront: .us
        )
        XCTAssertEqual(profile.backend, "qq")
        XCTAssertEqual(profile.name, "周杰伦")
        XCTAssertEqual(profile.biography, "华语流行乐男歌手")
        XCTAssertEqual(profile.topSongs.map(\.title), ["晴天"])
        XCTAssertEqual(profile.albums.map(\.title), ["太阳之子"], "应使用 ct=24 通道避免 104403 丢失简介与专辑列表")
        XCTAssertTrue(profile.artworkUrl.contains("T001R800x800"), "艺人头图应升级为 800x800 高清图")
    }

    func testProgressiveStreamingDisablesFullPrecisePreScanForRemoteHTTP() {
        let remoteURL = URL(string: "https://cdn.example.com/lossless.flac")!
        let remoteOpts = AudioEngine.streamingAssetOptions(
            for: remoteURL,
            httpHeaders: ["Referer": "https://y.qq.com/"],
            overrideMIMEType: "audio/flac"
        )
        XCTAssertEqual(remoteOpts[AVURLAssetPreferPreciseDurationAndTimingKey] as? Bool, false,
                       "远程 HTTP 无损流必须关闭全量预扫以实现边播边加载")
        XCTAssertEqual(remoteOpts[AVURLAssetOverrideMIMETypeKey] as? String, "audio/flac")
        XCTAssertEqual(AudioEngine.recommendedForwardBufferDuration(for: remoteURL), 3.0, accuracy: 0.01)

        let localURL = URL(fileURLWithPath: "/tmp/local.flac")
        let localOpts = AudioEngine.streamingAssetOptions(for: localURL)
        XCTAssertEqual(localOpts[AVURLAssetPreferPreciseDurationAndTimingKey] as? Bool, true)
        XCTAssertEqual(AudioEngine.recommendedForwardBufferDuration(for: localURL), 0, accuracy: 0.01)
    }

    func testQQBatchVkeyResolvesHighestAvailableTierInSingleRequest() async {
        let token = UUID().uuidString
        defer { AuditMockURLProtocol.unregister(token: token) }

        AuditMockURLProtocol.register(token: token) { _ in
            // 模拟 F000 无损无权限、M800 320k 与 M500 128k 可用，单次批量请求应直接选出 M800 320k
            return (200, self.jsonData([
                "req_0": [
                    "code": 0,
                    "data": [
                        "sip": ["https://ws.stream.qqmusic.qq.com/"],
                        "midurlinfo": [
                            ["filename": "F000testmid.flac", "purl": ""],
                            ["filename": "M800testmid.mp3", "purl": "M800testmid.mp3?vkey=ok320"],
                            ["filename": "M500testmid.mp3", "purl": "M500testmid.mp3?vkey=ok128"],
                            ["filename": "C400testmid.m4a", "purl": "C400testmid.m4a?vkey=ok96"],
                        ],
                    ],
                ],
            ]), 0)
        }

        let store = KeychainCredentialStore(service: token, backend: TestMemoryCredentialBackend(),
                                            legacyDefaults: UserDefaults(suiteName: token)!)
        let qq = NativeQqService(credentials: store, session: AuditMockURLProtocol.makeSession(token: token))
        let stream = await qq.resolveStream(rawSongMid: "testmid", mediaMidOpt: "testmid", quality: .flac)
        XCTAssertNotNil(stream)
        XCTAssertEqual(stream?.ext, "mp3")
        XCTAssertEqual(stream?.bitrateKbps, 320)
        XCTAssertEqual(AuditMockURLProtocol.urls(for: token).count, 1, "QQ 音乐多档音质探测应合并为单次批量 CgiGetVkey 请求")
    }

    func testPreciseCacheUpgradeClassificationAndDurationSanitizer() {
        let flacURL = URL(string: "https://cdn.example.com/song.flac")!
        let mp3URL = URL(string: "https://cdn.example.com/song.mp3")!
        let m4aURL = URL(string: "https://cdn.example.com/song.m4a")!
        let localFlac = URL(fileURLWithPath: "/tmp/song.flac")

        XCTAssertTrue(AudioEngine.requiresPreciseCacheUpgrade(for: flacURL, overrideMIMEType: "audio/flac"))
        XCTAssertTrue(AudioEngine.requiresPreciseCacheUpgrade(for: mp3URL, overrideMIMEType: "audio/mpeg"))
        XCTAssertFalse(AudioEngine.requiresPreciseCacheUpgrade(for: m4aURL, overrideMIMEType: "audio/mp4"),
                       "MP4/M4A 自带精确 moov 采样表，无需额外落盘升级")
        XCTAssertFalse(AudioEngine.requiresPreciseCacheUpgrade(for: localFlac, overrideMIMEType: "audio/flac"))

        // 显式开启精确帧表覆盖（用于远程兜底回退）
        let forcedPrecise = AudioEngine.streamingAssetOptions(
            for: flacURL,
            httpHeaders: ["Referer": "https://y.qq.com/"],
            overrideMIMEType: "audio/flac",
            preferPreciseTiming: true
        )
        XCTAssertEqual(forcedPrecise[AVURLAssetPreferPreciseDurationAndTimingKey] as? Bool, true)

        // 无 Xing 头的 VBR MP3 估出 373.7s（真实 120s）或截短估出 70s（真实 210s）必须被过滤
        XCTAssertNil(AudioEngine.sanitizedReportedDuration(reported: 373.71, fallback: 120.0, isImpreciseRemote: true))
        XCTAssertNil(AudioEngine.sanitizedReportedDuration(reported: 70.0, fallback: 210.0, isImpreciseRemote: true))
        XCTAssertEqual(
            AudioEngine.sanitizedReportedDuration(reported: 120.4, fallback: 120.0, isImpreciseRemote: true) ?? -1,
            120.4,
            accuracy: 0.001
        )
        // 切换精确本地/远程帧表后，无条件信任精确时长
        XCTAssertEqual(
            AudioEngine.sanitizedReportedDuration(reported: 373.71, fallback: 120.0, isImpreciseRemote: false) ?? -1,
            373.71,
            accuracy: 0.001
        )
    }

    /// 使用系统原生 AVAudioFile 合成真实可解码的变码率 FLAC 音频：
    /// 前半段为低熵纯正弦（低码率），后半段叠加确定性白噪（高码率），且每秒对应唯一特征频率 `400 + sec * 40 Hz`，
    /// 供端到端验证远程无损流在跳转后升级至精确帧表并实现 0.00s 实际音频对齐。
    private static func generateRealVariableBitrateFLAC(at url: URL, durationSec: Int) throws {
        let sampleRate = 44_100.0
        guard let pcmFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            throw NSError(domain: "TestFLAC", code: 1)
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatFLAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
        ]
        let audioFile = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: pcmFormat.commonFormat,
            interleaved: pcmFormat.isInterleaved
        )
        let framesPerSec = Int(sampleRate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(framesPerSec)) else {
            throw NSError(domain: "TestFLAC", code: 2)
        }
        var lcg: UInt64 = 0x1234_5678_9ABC_DEF0
        let half = durationSec / 2
        for sec in 0..<durationSec {
            buffer.frameLength = AVAudioFrameCount(framesPerSec)
            let freq = 400.0 + Double(sec) * 40.0
            let omega = 2.0 * Double.pi * freq / sampleRate
            let addNoise = (sec >= half)
            guard let ch = buffer.floatChannelData?[0] else { continue }
            for i in 0..<framesPerSec {
                var sample = Float(0.35 * sin(omega * Double(i)))
                if addNoise {
                    lcg = lcg &* 6364136223846793005 &+ 1442695040888963407
                    let unit = Float(Int32(bitPattern: UInt32(truncatingIfNeeded: lcg >> 33))) / Float(Int32.max)
                    sample += 0.45 * unit
                }
                ch[i] = max(-0.98, min(0.98, sample))
            }
            try audioFile.write(from: buffer)
        }
    }

    /// 轻量本地 POSIX HTTP Range 测试服务器（支持 200 / 206 Range、非 Range 403、忽略 Range 200 以及延迟限速模拟）
    private final class LocalRangeHTTPServer: @unchecked Sendable {
        let port: UInt16
        private let listenFD: Int32
        private let fileData: Data
        private let contentType: String
        private let rejectFullDownloadWithoutRange: Bool
        private let rejectRangeWithHTTPStatus: Int?
        private let ignoreRangeHeader: Bool
        private let perRangeDelayMs: Int
        private let fullDownloadDelayMs: Int
        private let queue = DispatchQueue(label: "com.glowmusic.tests.http.range", attributes: .concurrent)
        private let stopLock = NSLock()
        private var stopped = false
        private var rangeRequestsCount: Int = 0
        private var fullRequestsCount: Int = 0
        private var totalBytesSent: Int64 = 0

        init(
            data: Data,
            contentType: String,
            rejectFullDownloadWithoutRange: Bool = false,
            rejectRangeWithHTTPStatus: Int? = nil,
            ignoreRangeHeader: Bool = false,
            perRangeDelayMs: Int = 0,
            fullDownloadDelayMs: Int = 0
        ) throws {
            self.fileData = data
            self.contentType = contentType
            self.rejectFullDownloadWithoutRange = rejectFullDownloadWithoutRange
            self.rejectRangeWithHTTPStatus = rejectRangeWithHTTPStatus
            self.ignoreRangeHeader = ignoreRangeHeader
            self.perRangeDelayMs = max(0, perRangeDelayMs)
            self.fullDownloadDelayMs = max(0, fullDownloadDelayMs)

            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw NSError(domain: "HTTPServer", code: Int(errno)) }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bindRes = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0, Darwin.listen(fd, 16) == 0 else {
                Darwin.close(fd)
                throw NSError(domain: "HTTPServer", code: Int(errno))
            }

            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &bound) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &len)
                }
            }
            self.port = UInt16(bigEndian: bound.sin_port)
            self.listenFD = fd

            queue.async { [weak self] in
                self?.acceptLoop()
            }
        }

        func stop() {
            stopLock.lock()
            let wasStopped = stopped
            stopped = true
            stopLock.unlock()
            if !wasStopped {
                Darwin.shutdown(listenFD, SHUT_RDWR)
                Darwin.close(listenFD)
            }
        }

        private func acceptLoop() {
            while true {
                stopLock.lock()
                let done = stopped
                stopLock.unlock()
                if done { return }

                var clientAddr = sockaddr_in()
                var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(listenFD, $0, &clientLen)
                    }
                }
                if clientFD < 0 { continue }
                var noSigPipe: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                queue.async { [weak self] in
                    self?.handle(clientFD: clientFD)
                }
            }
        }

        private func sendAll(_ fd: Int32, _ data: Data) {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.send(fd, base.advanced(by: offset), raw.count - offset, 0)
                    if n <= 0 { break }
                    offset += n
                }
            }
        }

        func stats() -> (rangeRequests: Int, fullRequests: Int, bytesSent: Int64) {
            stopLock.lock()
            defer { stopLock.unlock() }
            return (rangeRequestsCount, fullRequestsCount, totalBytesSent)
        }

        private func handle(clientFD: Int32) {
            defer { Darwin.close(clientFD) }
            var reqBuf = [UInt8](repeating: 0, count: 4096)
            let readLen = Darwin.recv(clientFD, &reqBuf, reqBuf.count, 0)
            guard readLen > 0, let reqStr = String(bytes: reqBuf[0..<readLen], encoding: .utf8) else { return }

            let lines = reqStr.components(separatedBy: "\r\n")
            let rangeHeader = lines.first(where: { $0.lowercased().hasPrefix("range:") })
            let total = fileData.count

            if let rejectStatus = rejectRangeWithHTTPStatus, let rh = rangeHeader {
                // 仅拦截我们代理发送的 128KB 探测/分块 Range（0-131071），允许系统直连 AVPlayer 正常拉流，
                // 模拟酷狗/QQ 个别节点在代理 Range 异常时无感回退直连 AVPlayer
                if rh.contains("bytes=0-131071") {
                    let body = Data("Range Blocked".utf8)
                    let head = "HTTP/1.1 \(rejectStatus) Error\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                    sendAll(clientFD, Data(head.utf8))
                    sendAll(clientFD, body)
                    return
                }
            }

            if !ignoreRangeHeader,
               let rangeHeader,
               let eq = rangeHeader.firstIndex(of: "=") {
                let spec = rangeHeader[rangeHeader.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
                let start = Int(parts.first ?? "") ?? 0
                let rawEnd = parts.count > 1 ? Int(parts[1]) : nil
                let end = min(total - 1, rawEnd ?? (total - 1))
                guard start >= 0, start <= end, end < total else {
                    sendAll(clientFD, Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                    return
                }
                if perRangeDelayMs > 0 {
                    usleep(useconds_t(perRangeDelayMs * 1000))
                }
                let slice = fileData.subdata(in: start..<(end + 1))
                stopLock.lock()
                rangeRequestsCount += 1
                totalBytesSent += Int64(slice.count)
                stopLock.unlock()
                let head = "HTTP/1.1 206 Partial Content\r\nContent-Type: \(contentType)\r\nAccept-Ranges: bytes\r\nContent-Range: bytes \(start)-\(end)/\(total)\r\nContent-Length: \(slice.count)\r\nConnection: close\r\n\r\n"
                sendAll(clientFD, Data(head.utf8))
                sendAll(clientFD, slice)
                return
            }

            if rejectFullDownloadWithoutRange {
                let body = Data("Forbidden".utf8)
                let head = "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                sendAll(clientFD, Data(head.utf8))
                sendAll(clientFD, body)
                return
            }

            if fullDownloadDelayMs > 0 {
                usleep(useconds_t(fullDownloadDelayMs * 1000))
            }
            stopLock.lock()
            fullRequestsCount += 1
            totalBytesSent += Int64(total)
            stopLock.unlock()
            let acceptRangesLine = ignoreRangeHeader ? "" : "Accept-Ranges: bytes\r\n"
            let head = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\n\(acceptRangesLine)Content-Length: \(total)\r\nConnection: close\r\n\r\n"
            sendAll(clientFD, Data(head.utf8))
            sendAll(clientFD, fileData)
        }
    }

    @MainActor
    func testAudioStreamCacheValidatesMagicBytesEnforcesLRUAndUpgradesSeekToLocalPreciseFile() async throws {
        let token = UUID().uuidString
        defer { AuditMockURLProtocol.unregister(token: token) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-audio-cache-test-\(token)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // 1) 合成真实可解码 FLAC，并校验各类容器魔数识别（fLaC / 前导零 MP3 / ID3+FLAC / ftyp M4A / HTML 拒绝）
        let flacFile = tempDir.appendingPathComponent("good.flac")
        try Self.generateRealVariableBitrateFLAC(at: flacFile, durationSec: 2)
        let realFlacData = try Data(contentsOf: flacFile)
        XCTAssertEqual(AudioStreamCache.sniffValidAudioExtension(at: flacFile, expectedExtension: "audio"), "flac")

        var paddedMp3 = Data(repeating: 0x00, count: 64)
        paddedMp3.append(contentsOf: [0xFF, 0xFB, 0x90, 0x00])
        paddedMp3.append(Data(repeating: 0x22, count: 8192))
        let paddedMp3File = tempDir.appendingPathComponent("padded.audio")
        try paddedMp3.write(to: paddedMp3File)
        XCTAssertEqual(AudioStreamCache.sniffValidAudioExtension(at: paddedMp3File, expectedExtension: "mp3"), "mp3")

        var id3Flac = Data([0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10]) // 16-byte ID3v2 body
        id3Flac.append(Data(repeating: 0x00, count: 16))
        id3Flac.append(realFlacData)
        let id3FlacFile = tempDir.appendingPathComponent("id3_wrapped.audio")
        try id3Flac.write(to: id3FlacFile)
        XCTAssertEqual(AudioStreamCache.sniffValidAudioExtension(at: id3FlacFile, expectedExtension: "audio"), "flac")

        var htmlPage = Data("<!DOCTYPE html><html>403 Forbidden</html>".utf8)
        htmlPage.append(Data(repeating: 0x20, count: 8192))
        let badHtml = tempDir.appendingPathComponent("bad.flac")
        try htmlPage.write(to: badHtml)
        XCTAssertFalse(AudioStreamCache.validateAudioFile(at: badHtml, expectedExtension: "flac"))

        // 2) 校验 LRU 限容 + 兼容返回 Content-Type: text/plain 的 CDN + 首次跳转自动将远程 FLAC 升级至本地精确 file:// 资产
        let cacheDir = tempDir.appendingPathComponent("store", isDirectory: true)
        AuditMockURLProtocol.register(token: token) { _ in
            return (200, realFlacData, 0)
        }
        let session = AuditMockURLProtocol.makeSession(token: token)
        let cache = AudioStreamCache(directory: cacheDir, session: session, maxTotalBytes: 20 * 1024 * 1024, maxEntries: 2)

        let urlA = URL(string: "https://mock.test/a?ct=text_plain")!
        let urlB = URL(string: "https://mock.test/b.flac")!
        let urlC = URL(string: "https://mock.test/c.flac")!
        let fileA = await cache.downloadToCache(url: urlA, httpHeaders: [:], cacheKey: "kA", fileExtension: "audio", highPriority: true)
        XCTAssertEqual(fileA?.pathExtension.lowercased(), "flac", "无后缀且返回 text/plain 的 FLAC 应按魔数落盘为 .flac")
        let fileB = await cache.downloadToCache(url: urlB, httpHeaders: [:], cacheKey: "kB", fileExtension: "flac", highPriority: true)
        try? await Task.sleep(for: .milliseconds(25))
        let fileC = await cache.downloadToCache(url: urlC, httpHeaders: [:], cacheKey: "kC", fileExtension: "flac", highPriority: true)
        XCTAssertNotNil(fileA)
        XCTAssertNotNil(fileB)
        XCTAssertNotNil(fileC)
        let storedCount = (try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil).count) ?? 0
        XCTAssertLessThanOrEqual(storedCount, 2, "LRU 应严格控制本地音频缓存条目不超过上限")

        // 3) AudioEngine 首次以边下边播远程流启动 -> 首次 seek 升级至本地 file:// 精确帧表 -> 二次 loadStream 直接本地命中（且预加载窗口内的 seek 绝不丢失）
        let engine = AudioEngine(streamCache: cache)
        let streamURL = URL(string: "https://mock.test/track-precise.flac")!
        engine.loadStream(
            url: streamURL,
            fallbackDurationSec: 2,
            autoPlay: false,
            overrideMIMEType: "audio/flac",
            cacheKey: "track:precise:flac"
        )
        let beforeSeek = engine.debugPrecisionState()
        XCTAssertTrue(beforeSeek.isImpreciseRemote, "远程无损流首播应启用边下边播避免首声阻塞")
        XCTAssertEqual(beforeSeek.currentAssetURL, streamURL)

        let seekCompleted = expectation(description: "upgrade seek completed")
        engine.seek(to: 1.2) { _ in seekCompleted.fulfill() }
        await fulfillment(of: [seekCompleted], timeout: 5.0)
        let afterSeek = engine.debugPrecisionState()
        XCTAssertFalse(afterSeek.isImpreciseRemote, "首次 seek 应将远程 FLAC 无感升级至本地精确帧表")
        XCTAssertEqual(afterSeek.currentAssetURL?.isFileURL, true)

        // 再次播放同曲目同缓存键，并立即发起一次 seek（覆盖 preload 窗口）：必须命中本地精确缓存且 seek 正常执行
        engine.loadStream(
            url: streamURL,
            fallbackDurationSec: 2,
            autoPlay: false,
            overrideMIMEType: "audio/flac",
            cacheKey: "track:precise:flac"
        )
        let replaySeekDone = expectation(description: "cache-hit preload seek completed")
        var replayResolvedSec: Double = -1
        engine.seek(to: 0.9) { resolved in
            replayResolvedSec = resolved
            replaySeekDone.fulfill()
        }
        await fulfillment(of: [replaySeekDone], timeout: 5.0)
        let onReplay = engine.debugPrecisionState()
        XCTAssertFalse(onReplay.isImpreciseRemote, "二次播放同曲应直接命中本地精确缓存")
        XCTAssertEqual(onReplay.currentAssetURL?.isFileURL, true)
        XCTAssertEqual(replayResolvedSec, 0.9, accuracy: 0.15, "缓存预加载窗口内的 seek 不应被丢弃")
        engine.stopForTrackSwitch()
    }

    @MainActor
    func testAudioEngineEndToEndHTTPFlacSeekUpgradesAndMatchesRealAudioWaveform() async throws {
        let token = UUID().uuidString
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-audio-e2e-\(token)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let flacURL = tempDir.appendingPathComponent("var32.flac")
        try Self.generateRealVariableBitrateFLAC(at: flacURL, durationSec: 32)
        let flacData = try Data(contentsOf: flacURL)

        // 路径 A：正常 HTTP Range CDN -> 边下边播起播 -> 跳转 25.5s 自动升级本地精确帧表 -> 验证解码音频频率确为第 25 秒（err == 0s）
        let server = try LocalRangeHTTPServer(data: flacData, contentType: "audio/flac")
        defer { server.stop() }
        let cache = AudioStreamCache(directory: tempDir.appendingPathComponent("cacheA", isDirectory: true))
        let engine = AudioEngine(streamCache: cache)
        defer { engine.stopForTrackSwitch() }

        let httpURL = URL(string: "http://127.0.0.1:\(server.port)/var32.flac")!
        engine.loadStream(
            url: httpURL,
            fallbackDurationSec: 32,
            autoPlay: true,
            overrideMIMEType: "audio/flac",
            cacheKey: "e2e:var32"
        )
        let playDeadline = Date().addingTimeInterval(6.0)
        while Date() < playDeadline && !engine.isClockAdvancing {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(engine.isClockAdvancing, "远程 FLAC 应能边下边播快速起播")

        let seekDone = expectation(description: "e2e local upgrade seek")
        var resolvedPos: Double = -1
        engine.seek(to: 25.5) { pos in
            resolvedPos = pos
            seekDone.fulfill()
        }
        await fulfillment(of: [seekDone], timeout: 10.0)

        let precision = engine.debugPrecisionState()
        let proxyState = engine.debugRangeProxyState()
        XCTAssertFalse(precision.isImpreciseRemote, "冷缓存跳转后应进入精确时间轴（按需帧切片或本地完整缓存）")
        XCTAssertTrue(proxyState.isFastSliced || precision.currentAssetURL?.isFileURL == true,
                      "远程 Range FLAC 冷缓存跳转应使用按需帧切片或本地精确文件")
        XCTAssertEqual(resolvedPos, 25.5, accuracy: 0.20)
        XCTAssertEqual(engine.durationSec, 32.0, accuracy: 0.25)

        // 等待后台稀疏补齐将完整文件晋升到本地缓存，并用真实 AVAssetReader + Goertzel 校验第 25.5 秒主频精确为第 25 秒（0.00s 误差）
        let promoteDeadline = Date().addingTimeInterval(6.0)
        while Date() < promoteDeadline && engine.debugPrecisionState().localCacheURL == nil {
            try? await Task.sleep(for: .milliseconds(25))
        }
        let promotedLocalURL = try XCTUnwrap(engine.debugPrecisionState().localCacheURL, "后台稀疏填充应将整首 FLAC 晋升至本地缓存")
        let verifyAsset = AVURLAsset(url: promotedLocalURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let loadedVerifyTracks = try await verifyAsset.loadTracks(withMediaType: .audio)
        let verifyTrack = try XCTUnwrap(loadedVerifyTracks.first)
        let reader = try AVAssetReader(asset: verifyAsset)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: 25.5, preferredTimescale: 600),
            duration: CMTime(seconds: 0.25, preferredTimescale: 600)
        )
        let outSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: verifyTrack, outputSettings: outSettings)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var decoded: [Float] = []
        while let sb = output.copyNextSampleBuffer(), decoded.count < 4096 {
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            var length = 0
            var ptr: UnsafeMutablePointer<Int8>?
            if CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == noErr,
               let ptr {
                let floatCount = length / MemoryLayout<Float>.size
                let fp = UnsafeRawPointer(ptr).assumingMemoryBound(to: Float.self)
                decoded.append(contentsOf: UnsafeBufferPointer(start: fp, count: floatCount))
            }
        }
        XCTAssertGreaterThanOrEqual(decoded.count, 2048)
        let n = min(decoded.count, 4096)
        var bestSec = -1
        var bestPower = -1.0
        for sec in 0..<32 {
            let w = 2.0 * Double.pi * (400.0 + Double(sec) * 40.0) / 44_100.0
            let coeff = 2.0 * cos(w)
            var s1 = 0.0, s2 = 0.0
            for i in 0..<n {
                let s0 = Double(decoded[i]) + coeff * s1 - s2
                s2 = s1
                s1 = s0
            }
            let power = s1 * s1 + s2 * s2 - coeff * s1 * s2
            if power > bestPower {
                bestPower = power
                bestSec = sec
            }
        }
        XCTAssertEqual(bestSec, 25, "晋升后的本地精确帧表在 25.5s 处解码音频必须严格对齐第 25 秒（0.00s 误差）")

        // 路径 B：单次非 Range 下载被拒（403）但支持 Range 206 的 CDN，单流稀疏代理与按需切片应照常零误差精确跳转
        let rangeOnlyServer = try LocalRangeHTTPServer(data: flacData, contentType: "audio/flac", rejectFullDownloadWithoutRange: true)
        defer { rangeOnlyServer.stop() }
        let cacheB = AudioStreamCache(directory: tempDir.appendingPathComponent("cacheB", isDirectory: true))
        let engineB = AudioEngine(streamCache: cacheB)
        defer { engineB.stopForTrackSwitch() }

        let fallbackURL = URL(string: "http://127.0.0.1:\(rangeOnlyServer.port)/var32.flac")!
        engineB.loadStream(
            url: fallbackURL,
            fallbackDurationSec: 32,
            autoPlay: true,
            overrideMIMEType: "audio/flac",
            cacheKey: "e2e:fallback32"
        )
        let fallbackSeekDone = expectation(description: "e2e range-only cdn seek")
        var fallbackResolved: Double = -1
        engineB.seek(to: 25.5) { pos in
            fallbackResolved = pos
            fallbackSeekDone.fulfill()
        }
        await fulfillment(of: [fallbackSeekDone], timeout: 10.0)
        XCTAssertFalse(engineB.debugPrecisionState().isImpreciseRemote, "仅支持 Range 的 CDN 应由按需帧切片精确落位")
        XCTAssertEqual(fallbackResolved, 25.5, accuracy: 0.20)

        // 路径 C：彻底忽略 Range 的传统 200 CDN，应自动平滑回退直连与本地精确缓存
        let nonRangeServer = try LocalRangeHTTPServer(data: flacData, contentType: "audio/flac", ignoreRangeHeader: true)
        defer { nonRangeServer.stop() }
        let cacheC = AudioStreamCache(directory: tempDir.appendingPathComponent("cacheC", isDirectory: true))
        let engineC = AudioEngine(streamCache: cacheC)
        defer { engineC.stopForTrackSwitch() }
        let nonRangeURL = URL(string: "http://127.0.0.1:\(nonRangeServer.port)/var32.flac")!
        engineC.loadStream(
            url: nonRangeURL,
            fallbackDurationSec: 32,
            autoPlay: false,
            overrideMIMEType: "audio/flac",
            cacheKey: "e2e:nonrange32"
        )
        let nonRangeSeekDone = expectation(description: "e2e non-range fallback seek")
        var nonRangeResolved: Double = -1
        engineC.seek(to: 18.2) { pos in
            nonRangeResolved = pos
            nonRangeSeekDone.fulfill()
        }
        await fulfillment(of: [nonRangeSeekDone], timeout: 10.0)
        XCTAssertFalse(engineC.debugPrecisionState().isImpreciseRemote)
        XCTAssertEqual(engineC.debugPrecisionState().currentAssetURL?.isFileURL, true)
        XCTAssertEqual(nonRangeResolved, 18.2, accuracy: 0.25)
    }

    func testQQBatchVkeyRejectsMismatchedFilenameFallbackIndex() async {
        let token = UUID().uuidString
        defer { AuditMockURLProtocol.unregister(token: token) }

        AuditMockURLProtocol.register(token: token) { _ in
            // 模拟 QQ 响应省略了不可用的 F000/M800，只在 index 0 返回了 M500 MP3：绝不可把该 MP3 误标为 flac
            return (200, self.jsonData([
                "req_0": [
                    "code": 0,
                    "data": [
                        "sip": ["https://ws.stream.qqmusic.qq.com/"],
                        "midurlinfo": [
                            ["filename": "M500testmid.mp3", "purl": "M500testmid.mp3?vkey=only128"],
                        ],
                    ],
                ],
            ]), 0)
        }

        let store = KeychainCredentialStore(service: token, backend: TestMemoryCredentialBackend(),
                                            legacyDefaults: UserDefaults(suiteName: token)!)
        let qq = NativeQqService(credentials: store, session: AuditMockURLProtocol.makeSession(token: token))
        let stream = await qq.resolveStream(rawSongMid: "testmid", mediaMidOpt: "testmid", quality: .flac)
        XCTAssertNotNil(stream)
        XCTAssertEqual(stream?.ext, "mp3", "filename 归属校验应阻止将 MP3 响应误标为 FLAC")
        XCTAssertEqual(stream?.bitrateKbps, 128)
    }

    // MARK: - v4.1.1 独立审计与细节修复回归测试

    func testAudioStreamCacheRejectsPartial206AndTruncated200AndAcceptsComplete206() {
        let url = URL(string: "https://cdn.example.com/song.flac")!
        let totalBytes: Int64 = 326_440
        let halfBytes: Int64 = 163_220

        // 1. 206 仅返回前半段（无 Content-Range、半段范围或未知总长）必须全部拒绝
        let partial206NoRange = HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: nil)!
        XCTAssertFalse(AudioStreamCache.validateCompleteHTTPResponse(partial206NoRange, fileSize: halfBytes))

        let partial206HalfRange = HTTPURLResponse(
            url: url,
            statusCode: 206,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Range": "bytes 0-\(halfBytes - 1)/\(totalBytes)"]
        )!
        XCTAssertFalse(AudioStreamCache.validateCompleteHTTPResponse(partial206HalfRange, fileSize: halfBytes))

        let partial206UnknownTotal = HTTPURLResponse(
            url: url,
            statusCode: 206,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Range": "bytes 0-\(totalBytes - 1)/*"]
        )!
        XCTAssertFalse(AudioStreamCache.validateCompleteHTTPResponse(partial206UnknownTotal, fileSize: totalBytes))

        // 2. 206 明确证明覆盖 0-(total-1)/total 且实收长度 == total 才允许入库
        let full206 = HTTPURLResponse(
            url: url,
            statusCode: 206,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Range": "bytes 0-\(totalBytes - 1)/\(totalBytes)"]
        )!
        XCTAssertTrue(AudioStreamCache.validateCompleteHTTPResponse(full206, fileSize: totalBytes))
        XCTAssertFalse(AudioStreamCache.validateCompleteHTTPResponse(full206, fileSize: halfBytes))

        // 3. 200 声明 Content-Length 但实收截断必须拒绝；长度一致允许
        let truncated200 = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "\(totalBytes)"]
        )!
        XCTAssertFalse(AudioStreamCache.validateCompleteHTTPResponse(truncated200, fileSize: halfBytes))
        XCTAssertTrue(AudioStreamCache.validateCompleteHTTPResponse(truncated200, fileSize: totalBytes))
    }

    func testAudioStreamCacheStaleTransferCannotClearOrCommitNewerInFlightTask() async throws {
        let token = UUID().uuidString
        defer { AuditMockURLProtocol.unregister(token: token) }

        final class SequenceCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func next() -> Int { lock.withLock { n += 1; return n } }
        }
        let seq = SequenceCounter()
        let flacHeader = Data([0x66, 0x4C, 0x61, 0x43, 0x00, 0x00, 0x00, 0x22])
        let oldPayload = flacHeader + Data(repeating: 0x11, count: 8192)
        let newPayload = flacHeader + Data(repeating: 0x22, count: 12288)

        AuditMockURLProtocol.register(token: token) { _ in
            let idx = seq.next()
            if idx == 1 {
                return (200, oldPayload, 180)
            }
            return (200, newPayload, 20)
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-cache-epoch-\(token)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cache = AudioStreamCache(directory: tempDir, session: AuditMockURLProtocol.makeSession(token: token))
        let url = URL(string: "https://cdn.example.com/epoch-\(token).flac")!
        let key = "epoch:shared:\(token)"

        let oldTask = Task {
            await cache.downloadToCache(url: url, httpHeaders: [:], cacheKey: key, fileExtension: "flac", highPriority: false)
        }
        try? await Task.sleep(for: .milliseconds(35))

        await cache.clearAll()
        let newURL = await cache.downloadToCache(url: url, httpHeaders: [:], cacheKey: key, fileExtension: "flac", highPriority: true)
        let oldURL = await oldTask.value

        XCTAssertNil(oldURL, "过期旧下载绝不得提交或覆盖新代次缓存")
        XCTAssertNotNil(newURL)
        if let newURL {
            let bytes = try Data(contentsOf: newURL)
            XCTAssertEqual(bytes.count, newPayload.count, "磁盘缓存必须保留新任务提交的完整内容")
        }
    }

    @MainActor
    func testAudioEngineColdSeekKeepsActivePlayerAliveUntilReplacementReady() async throws {
        let token = UUID().uuidString
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-cold-seek-alive-\(token)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let flacURL = tempDir.appendingPathComponent("short4.flac")
        try Self.generateRealVariableBitrateFLAC(at: flacURL, durationSec: 4)
        let flacData = try Data(contentsOf: flacURL)
        let server = try LocalRangeHTTPServer(data: flacData, contentType: "audio/flac")
        defer { server.stop() }

        let cache = AudioStreamCache(directory: tempDir.appendingPathComponent("cache", isDirectory: true))
        let engine = AudioEngine(streamCache: cache)
        defer { engine.stopForTrackSwitch() }

        let streamURL = URL(string: "http://127.0.0.1:\(server.port)/short4.flac")!
        engine.loadStream(
            url: streamURL,
            fallbackDurationSec: 4,
            autoPlay: false,
            overrideMIMEType: "audio/flac",
            cacheKey: "cold:alive:\(token)"
        )
        XCTAssertNotNil(engine.debugCurrentAVSession().item)

        let seekDone = expectation(description: "cold seek upgrade done")
        var resolved: Double = -1
        engine.seek(to: 1.8) { pos in
            resolved = pos
            seekDone.fulfill()
        }
        // 关键验收（A1）：替代 item 就绪前保留现役播放器且状态切至 .loading
        XCTAssertNotNil(engine.debugCurrentAVSession().item, "冷缓存精确跳转升级期间应保留现役播放器直到替代 item 就绪")
        XCTAssertEqual(engine.playbackStatus, .loading)

        await fulfillment(of: [seekDone], timeout: 8.0)
        XCTAssertEqual(resolved, 1.8, accuracy: 0.25)
        XCTAssertFalse(engine.debugPrecisionState().isImpreciseRemote)
        XCTAssertTrue(
            engine.debugPrecisionState().currentAssetURL?.isFileURL == true || engine.debugRangeProxyState().isFastSliced,
            "冷缓存跳转完成后应处于按需帧切片或本地精确文件状态"
        )
    }

    @MainActor
    func testColdRestoredTrackFirstLyricTapPreservesSeekSeconds() async {
        let suiteName = "glow.cold.restore.seek.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-restore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let library = LibraryStore(storageDirectory: tempDir)
        let restoredNetTrack = TrackItem(
            id: "qq:restore-net",
            rawId: "restore-net",
            backend: "qq",
            title: "Restored Track",
            artist: "Tester",
            durationSec: 180
        )
        let hub = NativeMusicHub(streamResolverOverride: { _, _, _, _, _, _ in
            try? await Task.sleep(for: .milliseconds(80))
            return nil
        })
        let store = PlayerStore(
            library: library,
            mirrorStore: LibraryMirrorStore(providers: [:], storageDirectory: tempDir),
            systemVolume: SystemVolumeController(initialVolume: 0.5, observeSystemSession: false),
            defaults: defaults,
            musicHub: hub
        )
        // 模拟冷启动恢复网络曲目（isCurrentTrackPendingLoad == true）
        store.prepareRestoredTrackWithoutAutoplay(restoredNetTrack)
        XCTAssertTrue(store.isCurrentTrackPendingLoad)

        // 用户直接点第 42.5 秒歌词 -> 必须保留 42.5s 而不是丢回 0:00
        store.seek(to: 42.5, autoPlayIfPaused: true)
        XCTAssertFalse(store.isCurrentTrackPendingLoad)
        XCTAssertEqual(store.currentTimeSec, 42.5, accuracy: 0.25, "冷启动恢复首点歌词必须保留目标秒数")

        // 解析中途再次点第 68.0 秒歌词 -> 应覆盖为最新目标秒数 68.0s 并在回退演示时钟起播时落位到 68.0s
        store.seek(to: 68.0, autoPlayIfPaused: true)
        XCTAssertEqual(store.currentTimeSec, 68.0, accuracy: 0.25)

        try? await Task.sleep(for: .milliseconds(160))
        XCTAssertEqual(store.currentTimeSec, 68.0, accuracy: 0.60, "解析完成后起播必须落位到用户最后一次点词的秒数")
        store.audio.stopForTrackSwitch()
    }

    func testNativeMusicHubCoalescesConcurrentSameKeyResolutionsAndIsolatesEpoch() async {
        final class CallCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func increment() -> Int { lock.withLock { count += 1; return count } }
            func read() -> Int { lock.withLock { count } }
        }
        let counter = CallCounter()
        let hub = NativeMusicHub(streamResolverOverride: { track, _, _, _, _, _ in
            let idx = counter.increment()
            try? await Task.sleep(for: .milliseconds(160))
            return NativeMusicHub.ResolvedDirectPlayback(
                url: URL(string: "https://cdn.example.com/\(track.rawId)-\(idx).flac")!,
                ext: "flac",
                mimeType: "audio/flac",
                qualityLabel: "无损 FLAC",
                bitrateKbps: 1000,
                isTrial: false,
                headers: [:],
                fallbackUsed: false,
                fallbackReason: nil
            )
        })

        let track = TrackItem(id: "ne:coalesce1", rawId: "coalesce1", backend: "netease", title: "Coalesce", artist: "Artist")
        let prefetchTask = Task {
            await hub.resolveTrackStream(track: track, neteaseQuality: .lossless, qqQuality: .flac, kugouQuality: .flac)
        }
        try? await Task.sleep(for: .milliseconds(30))
        let playTask = Task {
            await hub.resolveTrackStream(track: track, neteaseQuality: .lossless, qqQuality: .flac, kugouQuality: .flac)
        }
        // 取消预取订阅者绝不能打断已共享同一在途任务的点播调用
        prefetchTask.cancel()
        let playResult = await playTask.value
        _ = await prefetchTask.value

        XCTAssertNotNil(playResult, "取消预取不应中止共享在途任务的点播解析")
        XCTAssertEqual(counter.read(), 1, "同键并发预取与点播必须合并为 1 次底层解析请求")

        let cachedResult = await hub.resolveTrackStream(track: track, neteaseQuality: .lossless, qqQuality: .flac, kugouQuality: .flac)
        XCTAssertEqual(cachedResult?.url, playResult?.url)
        XCTAssertEqual(counter.read(), 1)

        await hub.clearStreamCache()
        let afterClear = await hub.resolveTrackStream(track: track, neteaseQuality: .lossless, qqQuality: .flac, kugouQuality: .flac)
        XCTAssertNotNil(afterClear)
        XCTAssertEqual(counter.read(), 2)
    }

    @MainActor
    func testMoveQueueItemsTracksExactPlayingSlotWithDuplicateSongs() {
        let suiteName = "glow.queue.dup.move.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-dup-move-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let library = LibraryStore(storageDirectory: tempDir)
        let store = PlayerStore(
            library: library,
            mirrorStore: LibraryMirrorStore(providers: [:], storageDirectory: tempDir),
            systemVolume: SystemVolumeController(initialVolume: 0.5, observeSystemSession: false),
            defaults: defaults
        )

        let qingtian = TrackItem(id: "qq:qt", rawId: "qt", backend: "qq", title: "晴天", artist: "周杰伦")
        let daoxiang = TrackItem(id: "qq:dx", rawId: "dx", backend: "qq", title: "稻香", artist: "周杰伦")
        let faruxue = TrackItem(id: "qq:frx", rawId: "frx", backend: "qq", title: "发如雪", artist: "周杰伦")
        store.queue = [qingtian, daoxiang, qingtian, faruxue]
        store.queueIndex = 2
        store.currentTrack = qingtian

        store.moveQueueItems(fromOffsets: IndexSet(integer: 3), toOffset: 0)
        XCTAssertEqual(store.queueIndex, 3, "队列存在同名同曲时，拖拽重排必须精准追踪原第 3 首而非错位到第 1 首")
        XCTAssertEqual(store.queue[store.queueIndex].canonicalKey, qingtian.canonicalKey)

        store.moveQueueItems(fromOffsets: IndexSet(integer: 3), toOffset: 0)
        XCTAssertEqual(store.queueIndex, 0)
    }

    @MainActor
    func testSystemVolumeControllerRecoversHardwareVolumeAfterSettleWindow() async {
        final class ClockAndVolumeBox: @unchecked Sendable {
            var now: CFTimeInterval = 10.0
            var hardwareVolume: Float = 0.80
        }
        let box = ClockAndVolumeBox()
        let controller = SystemVolumeController(
            initialVolume: 0.50,
            observeSystemSession: false,
            nowProvider: { box.now },
            systemWriter: { box.hardwareVolume = $0 },
            systemReader: { box.hardwareVolume },
            postSettleDelayMs: 40
        )

        controller.beginUserDrag()
        controller.setUserVolume(0.80, forceCommit: true)
        controller.endUserDrag(finalValue: 0.80)
        XCTAssertEqual(controller.volume, 0.80, accuracy: 0.001)

        // 100ms 后实体键将系统音量降到 0.72：窗口内仍屏蔽回弹
        box.now = 10.10
        box.hardwareVolume = 0.72
        controller.handleExternalSystemVolume(0.72)
        XCTAssertEqual(controller.volume, 0.80, accuracy: 0.001, "稳定窗内仍屏蔽即时回弹")

        // 稳定窗结束后自动补读真实系统音量，滑块精准恢复 0.72
        box.now = 10.35
        try? await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(controller.volume, 0.72, accuracy: 0.001, "稳定窗结束后应自动补读并同步期间按下的实体音量键")
    }

    // MARK: - v4.1.2 按需 Range 帧切片冷跳、听后回调与缓存迁移回归测试

    func testFLACFrameIndexerSkipsLargePictureAndLocatesExactFrameWithZeroDrift() async throws {
        let token = UUID().uuidString
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-flac-indexer-\(token)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let flacURL = tempDir.appendingPathComponent("var32.flac")
        try Self.generateRealVariableBitrateFLAC(at: flacURL, durationSec: 32)
        let rawFlac = try Data(contentsOf: flacURL)
        let rawBytes = [UInt8](rawFlac)

        // 构造「ID3v2 + fLaC + STREAMINFO + 200KB 嵌入式封面 PICTURE + 原始帧体」的复杂真实文件，验证跳块零冗余读取
        var metaCursor = 4
        var streamInfoPayload: [UInt8] = []
        while metaCursor + 4 <= rawBytes.count {
            let hdr = rawBytes[metaCursor]
            let isLast = (hdr & 0x80) != 0
            let bType = hdr & 0x7F
            let bLen = (Int(rawBytes[metaCursor + 1]) << 16) | (Int(rawBytes[metaCursor + 2]) << 8) | Int(rawBytes[metaCursor + 3])
            metaCursor += 4
            if bType == 0 && bLen == 34 {
                streamInfoPayload = Array(rawBytes[metaCursor..<(metaCursor + 34)])
            }
            metaCursor += bLen
            if isLast { break }
        }
        let audioBody = rawFlac.subdata(in: metaCursor..<rawFlac.count)
        let fakePictureLen = 200_000
        var wrapped = Data([0x49, 0x44, 0x33, 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x20]) // 32B ID3v2
        wrapped.append(Data(repeating: 0x00, count: 32))
        wrapped.append(contentsOf: [0x66, 0x4C, 0x61, 0x43]) // fLaC
        wrapped.append(contentsOf: [0x00, 0x00, 0x00, 0x22]) // STREAMINFO (not last)
        wrapped.append(contentsOf: streamInfoPayload)
        wrapped.append(contentsOf: [
            0x86, // LAST + PICTURE (type 6)
            UInt8((fakePictureLen >> 16) & 0xFF),
            UInt8((fakePictureLen >> 8) & 0xFF),
            UInt8(fakePictureLen & 0xFF),
        ])
        wrapped.append(Data(repeating: 0xAA, count: fakePictureLen))
        wrapped.append(audioBody)

        final class ReadTracker: @unchecked Sendable {
            private let lock = NSLock()
            var totalBytesRead: Int = 0
            var readCount: Int = 0
            func record(_ n: Int) {
                lock.lock()
                totalBytesRead += n
                readCount += 1
                lock.unlock()
            }
        }
        let immutableWrapped = wrapped
        let tracker = ReadTracker()
        let readerClosure: @Sendable (Int64, Int) async throws -> Data = { off, len in
            let s = Int(off)
            let e = min(immutableWrapped.count, s + len)
            let slice = immutableWrapped.subdata(in: s..<e)
            tracker.record(slice.count)
            return slice
        }

        let parsedMeta = try await FLACFrameIndexer.parseMetadata(totalLength: Int64(immutableWrapped.count), readRange: readerClosure)
        let meta = try XCTUnwrap(parsedMeta)
        XCTAssertEqual(meta.sampleRate, 44_100)
        XCTAssertEqual(meta.durationSec, 32.0, accuracy: 0.05)
        XCTAssertLessThan(tracker.totalBytesRead, 100_000, "解析元数据必须直接跳过 200KB 嵌入式 PICTURE 块而不下载其正文")

        let locatedOpt = try await FLACFrameIndexer.locateFrame(
            targetSec: 25.5,
            totalLength: Int64(immutableWrapped.count),
            meta: meta,
            readRange: readerClosure
        )
        let located = try XCTUnwrap(locatedOpt)
        XCTAssertEqual(located.frame.exactSec, 25.5, accuracy: 0.12)
        XCTAssertLessThan(tracker.totalBytesRead, 650_000, "按需插值二分定位应仅读取少量 Range 窗口而非整首 2.9MB 文件")

        // 用生成的 42B 合成头 + 帧切片字节实际解码并 Goertzel 验证主频精确为第 25 秒（0.00s 误差）
        let synthHeader = FLACFrameIndexer.buildSyntheticHeader(meta: meta, fromSample: located.frame.sampleNumber)
        var slicedData = synthHeader
        slicedData.append(immutableWrapped.subdata(in: Int(located.frame.byteOffset)..<immutableWrapped.count))
        let slicedFile = tempDir.appendingPathComponent("sliced25.flac")
        try slicedData.write(to: slicedFile)

        let asset = AVURLAsset(url: slicedFile, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(tracks.first)
        let avReader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
        ])
        avReader.add(out)
        XCTAssertTrue(avReader.startReading())
        var decoded: [Float] = []
        while let sb = out.copyNextSampleBuffer(), decoded.count < 8192 {
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            var length = 0
            var ptr: UnsafeMutablePointer<Int8>?
            if CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == noErr,
               let ptr {
                let cnt = length / MemoryLayout<Float>.size
                let fp = UnsafeRawPointer(ptr).assumingMemoryBound(to: Float.self)
                decoded.append(contentsOf: UnsafeBufferPointer(start: fp, count: cnt))
            }
        }
        XCTAssertGreaterThanOrEqual(decoded.count, 8192)
        let startIdx = 4096
        let n = 4096
        var bestSec = -1
        var bestPower = -1.0
        for sec in 0..<32 {
            let w = 2.0 * Double.pi * (400.0 + Double(sec) * 40.0) / 44_100.0
            let coeff = 2.0 * cos(w)
            var s1 = 0.0, s2 = 0.0
            for i in 0..<n {
                let s0 = Double(decoded[startIdx + i]) + coeff * s1 - s2
                s2 = s1
                s1 = s0
            }
            let power = s1 * s1 + s2 * s2 - coeff * s1 * s2
            if power > bestPower {
                bestPower = power
                bestSec = sec
            }
        }
        XCTAssertEqual(bestSec, 25, "合成帧切片在目标位置解码出的实际音频必须严格对齐第 25 秒（0.00s 误差）")
    }

    @MainActor
    func testColdCacheSlowNetworkFLACSeekCompletesWithoutWaitingForFullFileDownload() async throws {
        let token = UUID().uuidString
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-cold-fast-seek-\(token)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let flacURL = tempDir.appendingPathComponent("var32.flac")
        try Self.generateRealVariableBitrateFLAC(at: flacURL, durationSec: 32)
        let flacData = try Data(contentsOf: flacURL)

        // 模拟整曲非 Range 下载需耗时 2.5s，但单次小 Range 仅需 5ms 的真实网络场景
        let server = try LocalRangeHTTPServer(
            data: flacData,
            contentType: "audio/flac",
            perRangeDelayMs: 5,
            fullDownloadDelayMs: 2500
        )
        defer { server.stop() }

        let cache = AudioStreamCache(directory: tempDir.appendingPathComponent("cache", isDirectory: true))
        let engine = AudioEngine(streamCache: cache)
        defer { engine.stopForTrackSwitch() }

        let url = URL(string: "http://127.0.0.1:\(server.port)/var32.flac")!
        engine.loadStream(
            url: url,
            fallbackDurationSec: 32,
            autoPlay: true,
            overrideMIMEType: "audio/flac",
            cacheKey: "cold:fast:\(token)"
        )
        let playDeadline = Date().addingTimeInterval(5.0)
        while Date() < playDeadline && !engine.isClockAdvancing {
            try? await Task.sleep(for: .milliseconds(15))
        }
        XCTAssertTrue(engine.isClockAdvancing)
        let playerIDBeforeSeek = engine.debugRangeProxyState().playerIdentity
        XCTAssertNotNil(playerIDBeforeSeek)

        let t0 = CFAbsoluteTimeGetCurrent()
        let seekDone = expectation(description: "cold fast range seek")
        var resolvedPos: Double = -1
        engine.seek(to: 25.5) { pos in
            resolvedPos = pos
            seekDone.fulfill()
        }
        await fulfillment(of: [seekDone], timeout: 5.0)
        let seekElapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        let serverStats = server.stats()
        let proxyState = engine.debugRangeProxyState()
        XCTAssertEqual(serverStats.fullRequests, 0, "按需 Range 跳转不应发起耗时的全量整曲 GET 下载")
        XCTAssertLessThan(seekElapsedMs, 1500.0, "冷缓存跳转必须远快于 2500ms 整曲下载，实际耗时 \(String(format: "%.1f", seekElapsedMs))ms")
        XCTAssertEqual(resolvedPos, 25.5, accuracy: 0.18)
        XCTAssertTrue(proxyState.isFastSliced, "冷缓存未下完时应通过精确帧切片直接起播")
        XCTAssertEqual(proxyState.streamTimeOffsetSec, 25.5, accuracy: 0.15)
        XCTAssertEqual(proxyState.playerIdentity, playerIDBeforeSeek, "切换切片时应通过 replaceCurrentItem 复用现役 AVPlayer 避免音频硬件重建")
    }

    @MainActor
    func testMidSongBackwardSeekUsesLocalSparseCacheAndPrewarmedAssetWithoutRebuildingPlayer() async throws {
        let token = UUID().uuidString
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-backward-seek-\(token)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let flacURL = tempDir.appendingPathComponent("var32.flac")
        try Self.generateRealVariableBitrateFLAC(at: flacURL, durationSec: 32)
        let flacData = try Data(contentsOf: flacURL)

        let server = try LocalRangeHTTPServer(data: flacData, contentType: "audio/flac")
        defer { server.stop() }
        let cache = AudioStreamCache(directory: tempDir.appendingPathComponent("cache", isDirectory: true))
        let engine = AudioEngine(streamCache: cache)
        defer { engine.stopForTrackSwitch() }

        let url = URL(string: "http://127.0.0.1:\(server.port)/var32.flac")!
        engine.loadStream(
            url: url,
            fallbackDurationSec: 32,
            autoPlay: true,
            overrideMIMEType: "audio/flac",
            cacheKey: "backward:prewarm:\(token)"
        )

        // 模拟听了一会：等后台单流稀疏填充补齐整首并完成后台 AVURLAsset 帧表预热
        let prewarmDeadline = Date().addingTimeInterval(8.0)
        while Date() < prewarmDeadline && !engine.debugRangeProxyState().hasPreloadedLocal {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(engine.debugRangeProxyState().hasPreloadedLocal, "听歌期间后台落盘完成后应自动预热本地 AVURLAsset 帧表")
        let playerIDBeforeBackward = engine.debugRangeProxyState().playerIdentity
        let serverStatsBeforeBackward = server.stats()

        // 第一次点歌词回调：必须直接命中预热好的本地资产、复用现役 AVPlayer、0 次额外网络请求
        let tFirst0 = CFAbsoluteTimeGetCurrent()
        let firstBackDone = expectation(description: "first backward seek on prewarmed local")
        var firstResolved: Double = -1
        engine.seek(to: 6.2) { pos in
            firstResolved = pos
            firstBackDone.fulfill()
        }
        await fulfillment(of: [firstBackDone], timeout: 5.0)
        let firstBackMs = (CFAbsoluteTimeGetCurrent() - tFirst0) * 1000.0

        XCTAssertEqual(firstResolved, 6.2, accuracy: 0.15)
        XCTAssertEqual(engine.debugPrecisionState().currentAssetURL?.isFileURL, true)
        XCTAssertEqual(engine.debugRangeProxyState().playerIdentity, playerIDBeforeBackward, "听后首次回调切换本地资产应复用现役 AVPlayer")
        XCTAssertEqual(server.stats().rangeRequests, serverStatsBeforeBackward.rangeRequests, "本地预热后回调不应产生任何额外网络请求")
        XCTAssertLessThan(firstBackMs, 800.0)

        // 第二次点歌词回调：纯本地 SSD 直接 seek(.zero)
        let tSecond0 = CFAbsoluteTimeGetCurrent()
        let secondBackDone = expectation(description: "second backward seek direct local")
        var secondResolved: Double = -1
        engine.seek(to: 2.4) { pos in
            secondResolved = pos
            secondBackDone.fulfill()
        }
        await fulfillment(of: [secondBackDone], timeout: 5.0)
        let secondBackMs = (CFAbsoluteTimeGetCurrent() - tSecond0) * 1000.0

        XCTAssertEqual(secondResolved, 2.4, accuracy: 0.15)
        XCTAssertEqual(engine.debugRangeProxyState().playerIdentity, playerIDBeforeBackward)
        XCTAssertLessThan(secondBackMs, 500.0)
    }

    func testAudioStreamCacheV2IsolationAndAppleMusicUnlimitedDefault() {
        XCTAssertEqual(AudioStreamCache.currentDirectoryName, "GlowAudioStreamCacheV2")
        XCTAssertNotEqual(AudioStreamCache.currentDirectoryName, AudioStreamCache.legacyDirectoryName)

        // 构造 5200 首 Apple Music 资料库曲目，验证默认不设 5000 首截断上限
        let songs: [AppleMusicLibraryService.SongRecord] = (1...5200).map { idx in
            AppleMusicLibraryService.SongRecord(
                persistentID: UInt64(idx),
                storeID: "\(100_000 + idx)",
                title: "Song \(idx)",
                artist: "Artist",
                album: "Album",
                durationSec: 210,
                dateAdded: Double(idx),
                discNumber: 1,
                trackNumber: idx,
                isCloudItem: true
            )
        }
        let unlimited = AppleMusicLibraryService.buildSnapshot(songs: songs, playlists: [])
        XCTAssertEqual(unlimited.likedTracks.count, 5200)
        XCTAssertTrue(unlimited.isComplete)
        XCTAssertFalse(unlimited.isCapped)

        let explicitlyCapped = AppleMusicLibraryService.buildSnapshot(songs: songs, playlists: [], maxTracks: 100)
        XCTAssertEqual(explicitlyCapped.likedTracks.count, 100)
        XCTAssertFalse(explicitlyCapped.isComplete)
        XCTAssertTrue(explicitlyCapped.isCapped)
    }

    @MainActor
    func testMidDownloadBackwardSeekHitsAlreadyPlayedLocalSparseCacheWithZeroNetwork() async throws {
        let token = UUID().uuidString
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-mid-dl-backward-\(token)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let flacURL = tempDir.appendingPathComponent("var32.flac")
        try Self.generateRealVariableBitrateFLAC(at: flacURL, durationSec: 32)
        let flacData = try Data(contentsOf: flacURL)

        // 模拟慢速网络（每次 Range 120ms），验证整首远未下完时回跳到已播前段（1.5s）直接命中本地稀疏分块，0 新增网络请求
        let server = try LocalRangeHTTPServer(data: flacData, contentType: "audio/flac", perRangeDelayMs: 120)
        defer { server.stop() }

        let cache = AudioStreamCache(directory: tempDir.appendingPathComponent("cache", isDirectory: true))
        let session = SparseRangeAudioSession(
            remoteURL: URL(string: "http://127.0.0.1:\(server.port)/var32.flac")!,
            httpHeaders: [:],
            cacheKey: "mid-dl-back:\(token)",
            expectedExtension: "flac",
            networkSession: cache.networkSession,
            streamCache: cache,
            sparseDirectory: cache.sparseStagingDirectory,
            onCompletedLocalCache: { _ in }
        )
        defer { Task { await session.invalidate() } }

        // 模拟播放器已经顺序播放过前 512 KB（约前 7 秒），整首 2.7 MB 尚未下完
        _ = try await session.readBytes(offset: 0, length: 512 * 1024, isForeground: true)
        let beforeStats = await session.debugStats()
        XCTAssertLessThan(beforeStats.completedChunks, beforeStats.totalChunks, "验证场景前提：整首文件尚未下载完成")

        let t0 = CFAbsoluteTimeGetCurrent()
        let sliceOpt = try await session.locateExactSeekSlice(targetSec: 2.0)
        let slice = try XCTUnwrap(sliceOpt)
        _ = try await session.readBytes(offset: slice.byteOffset, length: 65_536, isForeground: true)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

        let afterStats = await session.debugStats()
        XCTAssertEqual(slice.exactStartSec, 2.0, accuracy: 0.15)
        XCTAssertEqual(afterStats.rangeRequests, beforeStats.rangeRequests,
                       "回跳到已播区间的定位与读取必须全部命中本地稀疏 SSD 缓存，0 次额外网络请求")
        XCTAssertLessThan(elapsedMs, 100.0, "本地稀疏回跳定位 + 读取应毫秒级完成，实际 \(String(format: "%.1f", elapsedMs))ms")
    }

    @MainActor
    func testAudioEngineTransparentlyFallsBackToDirectAVPlayerWhenProxyRangeFailsWith403() async throws {
        let token = UUID().uuidString
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-proxy-403-fallback-\(token)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let flacURL = tempDir.appendingPathComponent("short4.flac")
        try Self.generateRealVariableBitrateFLAC(at: flacURL, durationSec: 4)
        let flacData = try Data(contentsOf: flacURL)

        // 模拟酷狗/QQ 边缘节点对代理 0-131071 探测返回 403，但允许原生 AVPlayer 直连播放：
        // AudioEngine 必须自动无感回退直连 AVPlayer 正常起播，绝不误报 onPlaybackFailed
        let server = try LocalRangeHTTPServer(
            data: flacData,
            contentType: "audio/flac",
            rejectRangeWithHTTPStatus: 403
        )
        defer { server.stop() }

        let cache = AudioStreamCache(directory: tempDir.appendingPathComponent("cache", isDirectory: true))
        let engine = AudioEngine(streamCache: cache)
        defer { engine.stopForTrackSwitch() }

        var failureReasons: [String] = []
        engine.onPlaybackFailed = { reason in
            failureReasons.append(reason)
        }

        let streamURL = URL(string: "http://127.0.0.1:\(server.port)/short4.flac")!
        engine.loadStream(
            url: streamURL,
            fallbackDurationSec: 4,
            autoPlay: true,
            overrideMIMEType: "audio/flac",
            cacheKey: "proxy-403:\(token)"
        )

        let deadline = Date().addingTimeInterval(6.0)
        while Date() < deadline && !engine.isClockAdvancing {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(engine.isClockAdvancing, "代理 403 受限时应自动回退直连 AVPlayer 并正常起播")
        XCTAssertTrue(failureReasons.isEmpty, "代理自动回退直连期间不应向 PlayerStore 误报播放失败: \(failureReasons)")
        XCTAssertEqual(engine.debugPrecisionState().currentAssetURL, streamURL)
    }

    func testQQResolveStreamRecoversRealMediaMidWhenDifferentFromSongMidAndPopulatesBackupSips() async {
        let token = UUID().uuidString
        defer { AuditMockURLProtocol.unregister(token: token) }

        final class RequestCounter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func next() -> Int { lock.withLock { count += 1; return count } }
        }
        let counter = RequestCounter()

        AuditMockURLProtocol.register(token: token) { req in
            let idx = counter.next()
            let bodyData: Data? = {
                if let direct = req.httpBody { return direct }
                guard let stream = req.httpBodyStream else { return nil }
                stream.open()
                defer { stream.close() }
                var acc = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count)
                    if n > 0 { acc.append(buf, count: n) } else { break }
                }
                return acc
            }()
            let bodyStr = bodyData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            // 第 1 次批量用 songmid 查不到 purl（模拟收藏曲目缺少独立 mediaMid，如周杰伦《晴天》）
            if bodyStr.contains("F0000039MnYb0qxYhV.flac") {
                return (200, self.jsonData([
                    "req_0": [
                        "code": 0,
                        "data": [
                            "sip": ["http://aqqmusic.tc.qq.com/", "http://sjy6.stream.qqmusic.qq.com/"],
                            "midurlinfo": [
                                ["filename": "F0000039MnYb0qxYhV.flac", "purl": ""],
                                ["filename": "M8000039MnYb0qxYhV.mp3", "purl": ""],
                                ["filename": "M5000039MnYb0qxYhV.mp3", "purl": ""],
                                ["filename": "C4000039MnYb0qxYhV.m4a", "purl": ""],
                            ],
                        ],
                    ],
                ]), 0)
            }
            // 第 2 次用服务端揭示的真实 media_mid (003Qui1q2u1Zho) 重试批量，拿到无损 FLAC + 双 sip 备用节点
            if bodyStr.contains("F000003Qui1q2u1Zho.flac") {
                return (200, self.jsonData([
                    "req_0": [
                        "code": 0,
                        "data": [
                            "sip": ["http://aqqmusic.tc.qq.com/", "http://sjy6.stream.qqmusic.qq.com/"],
                            "midurlinfo": [
                                ["filename": "F000003Qui1q2u1Zho.flac", "purl": "F000003Qui1q2u1Zho.flac?vkey=REALFLAC"],
                            ],
                        ],
                    ],
                ]), 0)
            }
            // 无 filename 探测请求：返回真实 media_mid 对应的 C400 文件名
            _ = idx
            return (200, self.jsonData([
                "req_0": [
                    "code": 0,
                    "data": [
                        "sip": ["http://aqqmusic.tc.qq.com/", "http://sjy6.stream.qqmusic.qq.com/"],
                        "midurlinfo": [
                            ["filename": "C400003Qui1q2u1Zho.m4a", "purl": "C400003Qui1q2u1Zho.m4a?vkey=FALLBACKM4A"],
                        ],
                    ],
                ],
            ]), 0)
        }

        let store = KeychainCredentialStore(service: token, backend: TestMemoryCredentialBackend(),
                                            legacyDefaults: UserDefaults(suiteName: token)!)
        let qq = NativeQqService(credentials: store, session: AuditMockURLProtocol.makeSession(token: token))
        let stream = await qq.resolveStream(rawSongMid: "0039MnYb0qxYhV", mediaMidOpt: nil, quality: .flac)
        XCTAssertNotNil(stream)
        XCTAssertEqual(stream?.ext, "flac", "应自动发现真实 media_mid 并解锁无损 FLAC 而非受限切走")
        XCTAssertEqual(stream?.url.absoluteString, "https://aqqmusic.tc.qq.com/F000003Qui1q2u1Zho.flac?vkey=REALFLAC")
        XCTAssertEqual(stream?.backupUrls.first?.absoluteString, "https://sjy6.stream.qqmusic.qq.com/F000003Qui1q2u1Zho.flac?vkey=REALFLAC")
    }

    func testInfoPlistATSAllowsArbitraryLoadsWithoutLocalNetworkingOverride() throws {
        // iOS 10+ 规范：若 NSAppTransportSecurity 同时包含 NSAllowsLocalNetworking = YES，系统会直接忽略 NSAllowsArbitraryLoads，
        // 导致 URLSession 拦截酷狗纯 HTTP 音频 CDN（-1022 ATS 错误）。必须确保仅保留 NSAllowsArbitraryLoads = true。
        let plistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("GlowMusic/Info.plist")
        let plistData = try Data(contentsOf: plistURL)
        let root = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        )
        let ats = try XCTUnwrap(root["NSAppTransportSecurity"] as? [String: Any])
        XCTAssertEqual(ats["NSAllowsArbitraryLoads"] as? Bool, true)
        XCTAssertNil(ats["NSAllowsLocalNetworking"], "不得与 NSAllowsArbitraryLoads 并存，否则 iOS 会忽略后者并拦截酷狗 HTTP 音频节点")
        XCTAssertNil(ats["NSAllowsArbitraryLoadsForMedia"], "不得与 NSAllowsArbitraryLoads 并存，否则 iOS 会忽略后者并拦截 URLSession HTTP 请求")
        XCTAssertNil(ats["NSAllowsArbitraryLoadsInWebContent"], "不得与 NSAllowsArbitraryLoads 并存，否则 iOS 会忽略后者")
    }

    @MainActor
    func testMetalStageTransitionFreezePausesMTKViewAndResumesCleanly() {
        let host = MetalLyricStageController()
        let view = host.makeOrReuseMTKView()
        host.updateOptions(pausedVisual: false)
        XCTAssertFalse(view.isPaused, "视觉激活时 MTKView 应处于渲染态")

        host.setTransitionFrozen(true)
        XCTAssertTrue(view.isPaused, "手动下拉/收起转场冻结期间必须暂停 MTKView 让出 GPU")

        // 转场冻结期间即便收到视觉选项刷新也绝不可提前解冻抢占 GPU
        host.updateOptions(pausedVisual: false)
        XCTAssertTrue(view.isPaused)

        // 取消下拉回弹后解除冻结立即恢复渲染
        host.setTransitionFrozen(false)
        XCTAssertFalse(view.isPaused)

        // 正常收起完成：先关 pausedVisual 再解冻，MTKView 保持暂停不闪醒
        host.setTransitionFrozen(true)
        host.updateOptions(pausedVisual: true)
        host.setTransitionFrozen(false)
        XCTAssertTrue(view.isPaused, "收起完成后解除冻结不应唤醒已暂停的 MTKView")
    }
}
