import Foundation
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

        func fetchSnapshot(for scope: AccountScope) async throws -> PlatformLibrarySnapshot {
            lock.lock()
            callCount += 1
            let h = handler
            lock.unlock()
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

        func capabilities(in scope: AccountScope) async -> LibraryCapabilities {
            lock.lock()
            defer { lock.unlock() }
            return caps
        }

        func status(of origin: TrackOrigin, in scope: AccountScope) async throws -> RemoteFavoriteState {
            lock.lock()
            let h = statusHandler
            lock.unlock()
            return try await h?(origin, scope) ?? .unknown
        }

        func setFavorite(
            _ desired: Bool,
            track: TrackItem,
            origin: TrackOrigin,
            in scope: AccountScope
        ) async throws -> FavoriteWriteReceipt {
            lock.lock()
            writes.append(WriteCall(desired: desired, songID: origin.songID, accountKey: scope.accountKey, generation: scope.generation))
            activeInFlight += 1
            maxConcurrentInFlight = max(maxConcurrentInFlight, activeInFlight)
            let h = setHandler
            lock.unlock()
            defer {
                lock.lock()
                activeInFlight -= 1
                lock.unlock()
            }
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
