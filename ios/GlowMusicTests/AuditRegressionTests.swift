import MediaPlayer
import MetalKit
import XCTest

final class AuditRegressionTests: XCTestCase {
    func testF03LineBodySurvivesTranslationBackfill() throws {
        let fixture = try SharedFixtures.decode("lyrics.json", as: LyricFixtures.self).regressions
        let lines = MetalLyricParser.parseTTML(fixture.lineAndTranslation)
        XCTExpectFailure("F03 plain text and an auxiliary span should remain one lyric line") {
            XCTAssertEqual(lines.count, 1)
            XCTAssertEqual(lines.first?.syllables.map { $0.text + ($0.hasTrailingSpace ? " " : "") }.joined(),
                           "Blue river")
            XCTAssertEqual(lines.first?.translation, "蓝河")
            XCTAssertEqual(lines.first?.startTime, 10)
            XCTAssertEqual(lines.first?.endTime, 12)
        }
    }

    func testF14UntimedSpanInheritsParent() throws {
        let fixture = try SharedFixtures.decode("lyrics.json", as: LyricFixtures.self).regressions
        let syllable = try XCTUnwrap(MetalLyricParser.parseTTML(fixture.untimedSpan).first?.syllables.first)
        XCTExpectFailure("F14 missing span timing should inherit the enclosing line") {
            XCTAssertEqual([syllable.startTime, syllable.endTime], [10, 12])
        }
    }

    func testF14BackingSiblingsUseUniqueIDs() throws {
        let fixture = try SharedFixtures.decode("lyrics.json", as: LyricFixtures.self).regressions
        let lines = MetalLyricParser.parseTTML(fixture.siblingBacking)
        XCTAssertEqual(lines.filter { $0.role == .backing }.count, 2)
        let syllables = lines.flatMap(\.syllables)
        XCTExpectFailure("F14 two backing siblings currently share an ID") {
            XCTAssertEqual(Set(lines.map(\.id)).count, lines.count)
            XCTAssertEqual(Set(syllables.map(\.id)).count, syllables.count)
        }
    }

    func testF14PrefixedTTMLAlreadyParsesInSwift() throws {
        let fixture = try SharedFixtures.decode("lyrics.json", as: LyricFixtures.self).regressions
        XCTAssertEqual(MetalLyricParser.parseTTML(fixture.prefixed).flatMap(\.syllables).map(\.text), ["灯"])
    }

    func testF17CharModeQualifiesEachHanGlyph() throws {
        let fixture = try SharedFixtures.decode("lyrics.json", as: LyricFixtures.self).regressions
        let sec = fixture.charModeSecPerGlyph
        var config = EngineConfigModel.default
        config.zhTriggerMode = .char
        for count in [7, 8, 9] {
            let text = fixture.charModeText.prefix(count)
            let spans = text.enumerated().map { i, char in
                "<span begin=\"\(i * sec)s\" end=\"\((i + 1) * sec)s\">\(char)</span>"
            }.joined()
            let xml = "<tt><body><div><p begin=\"0s\" end=\"\(count * sec)s\">\(spans)</p></div></body></tt>"
            let line = try XCTUnwrap(MetalLyricParser.parseTTML(xml).first)
            let selected = MetalLongNoteEngine.resolveLineLongNoteUnits(line: line, config: config).list
                .filter(\.isLongNote).map(\.text)
            if count == 7 {
                XCTAssertEqual(selected, text.map(String.init))
            } else {
                XCTExpectFailure("F17 the phrase-length cap currently blocks \(count) individually eligible glyphs") {
                    XCTAssertEqual(selected, text.map(String.init))
                }
            }
        }
    }

    @MainActor
    func testF05HotWebViewOffsetsMatchMetal() throws {
        var offsets: [Double] = []
        let stage = LyricStageController { method, payload in
            if method == "updateOptions", let offset = payload["lyricOffsetSec"] as? Double {
                offsets.append(offset)
            }
        }
        stage.setBackend(.webgl2)
        stage.updateOptions(["lyricOffsetSec": 0.0])
        stage.handleReady()
        XCTAssertEqual(offsets, [0.0])

        let fixture = try SharedFixtures.decode("timing.json", as: TimingFixtures.self).clock
        let metal = MetalPlaybackClock(nowProvider: { 1 })
        metal.loadExternal(durationSec: fixture.duration, initialPositionSec: fixture.position)
        for (offset, expected) in zip(fixture.pausedOffsets, fixture.expectedLyricTimes) {
            metal.setTimeOffset(offset)
            XCTAssertEqual(metal.getTime(), expected, accuracy: 0.001)
            stage.updateOptions(["lyricOffsetSec": offset])
        }
        let hotOffsets = Array(offsets.dropFirst())
        XCTAssertEqual(hotOffsets.count, fixture.pausedOffsets.count)
        XCTExpectFailure("F05 the Swift hot update currently adds lead before JavaScript adds it again") {
            for (actual, expected) in zip(hotOffsets, fixture.pausedOffsets) {
                XCTAssertEqual(actual, expected, accuracy: 0.001)
            }
        }
    }

    @MainActor
    func testF07QueueTailDoesNotWrapWithRepeatOff() async throws {
        try await withIsolatedStorage { directory, defaults in
            let player = PlayerStore(library: LibraryStore(storageDirectory: directory), defaults: defaults)
            let queue = Array(BuiltInDemoTracks.all.prefix(2))
            XCTAssertEqual(queue.count, 2)
            player.playTrack(queue[1], inQueue: queue, openFullPlayer: false)
            defer { player.audio.stopForTrackSwitch() }
            player.repeatMode = .off
            XCTAssertEqual(player.queueIndex, 1)
            let ended = try XCTUnwrap(player.audio.onTrackEnded)
            ended()
            XCTExpectFailure("F07 natural completion at the queue tail should stop in repeat off") {
                XCTAssertEqual(player.queueIndex, 1)
                XCTAssertEqual(player.currentTrack?.canonicalKey, queue[1].canonicalKey)
                XCTAssertFalse(player.isPlaying)
            }
        }
    }

    @MainActor
    func testF08CancelledSearchDoesNotChangeBridgeHealth() async throws {
        try await withIsolatedStorage { directory, defaults in
            let firstRequest = expectation(description: "A reached transport")
            let secondRequest = expectation(description: "B reached transport")
            let server = ControlledBridge()
            let player = PlayerStore(library: LibraryStore(storageDirectory: directory), defaults: defaults) { request in
                guard let url = request.url, url.path == "/api/lyrics",
                      let title = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                        .first(where: { $0.name == "title" })?.value else {
                    throw URLError(.unsupportedURL)
                }
                return try await server.lyrics(title: title, url: url,
                                               started: title == "Fixture A" ? firstRequest : secondRequest)
            }

            var a = BuiltInDemoTracks.all[0]
            a.id = "fixture:a"
            a.title = "Fixture A"
            var b = a
            b.id = "fixture:b"
            b.title = "Fixture B"
            player.bridgeSettings.autoBackfillTranslation = false
            player.lyricEngineMode = .auto
            player.bridgeOnline = true

            player.currentTrack = a
            player.fetchLyricsForTrack(a, force: false)
            let oldTask = try XCTUnwrap(player.activeLyricTask)
            await fulfillment(of: [firstRequest], timeout: 5)
            player.currentTrack = b
            player.fetchLyricsForTrack(b, force: false)
            let newTask = try XCTUnwrap(player.activeLyricTask)
            await fulfillment(of: [secondRequest], timeout: 5)
            let releasedB = await server.finish(title: b.title, cancelled: false)
            let releasedA = await server.finish(title: a.title, cancelled: true)
            guard releasedA && releasedB else {
                XCTFail("Fixture did not receive both requests")
                return
            }
            await newTask.value
            await oldTask.value
            XCTAssertEqual(player.currentTrack?.id, b.id)
            XCTAssertEqual(player.lyricSourceLabel, "offline fixture")
            XCTExpectFailure("F08 a cancelled lyrics request currently marks the bridge offline") {
                XCTAssertTrue(player.bridgeOnline)
            }
        }
    }

    @MainActor
    func testF18CoverAndTranslationKeepBrowsingAnchor() async throws {
        let stage = MetalLyricStageController()
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("F18 requires a Metal simulator device to build native lyric layout")
        }
        let view = stage.makeOrReuseMTKView()
        stage.updateOptions(pausedVisual: true)
        defer { view.isPaused = true }
        let content = (0..<18).map { i in String(format: "[00:%02d]Fixture lyric %d", i * 3, i) }.joined(separator: "\n")
        func load(cover: String? = nil, translation: String? = nil) {
            stage.loadTrack(id: "fixture", durationSec: 60, coverDataUrl: cover,
                            lyricFormat: .lrc, lyricContent: content, translationLrc: translation,
                            manualGlowTrackKey: nil, albumPalette: .defaultDarkVelvet)
        }
        load()
        XCTAssertGreaterThan(stage.scroll.states.count, 2)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let cover = "data:image/png;base64," + (try XCTUnwrap(image.pngData())).base64EncodedString()
        for (label, translation) in [("cover", nil), ("translation", "[00:03]蓝河")] as [(String, String?)] {
            stage.scroll.applyUserScroll(deltaY: 120, nowPerfSec: CACurrentMediaTime(), direct: true)
            XCTAssertTrue(stage.scroll.isBrowsing)
            let anchor = stage.scroll.scrollableMetrics.offset
            let delayed = Task { @MainActor in load(cover: cover, translation: translation) }
            await delayed.value
            XCTExpectFailure("F18 late \(label) currently resets the browsing anchor") {
                XCTAssertTrue(stage.scroll.isBrowsing)
                XCTAssertEqual(stage.scroll.scrollableMetrics.offset, anchor, accuracy: 1)
            }
        }
    }

    @MainActor
    func testF06SystemPlaybackCannotCrossTrackSessionBoundary() async throws {
        for boundary in [SystemPlaybackBoundary.authorization, .prepare, .compensation] {
            let waiting = expectation(description: "A reached \(boundary)")
            let gate = PlaybackGate()
            var playCalls = 0
            var clockEvents: [Double] = []
            let audio = AudioEngine(systemMusicTransport: .init(
                authorize: {
                    if boundary == .authorization { await gate.wait(entered: waiting) }
                    return true
                },
                enqueue: { _, _, _, _ in
                    .init(prepare: {
                        if boundary == .prepare { await gate.wait(entered: waiting) }
                        if boundary == .compensation { throw URLError(.timedOut) }
                    }, play: { playCalls += 1 },
                    playbackState: { .playing }, currentTitle: { "Fixture A" }, currentDuration: { 41 })
                },
                compensationDelay: { await gate.wait(entered: waiting) }
            ))
            audio.onClockStateChanged = { _, duration, _, _ in clockEvents.append(duration) }
            let first = Task {
                await audio.playAppleMusicTrack(storeId: "1", persistentId: nil, title: "Fixture A",
                                                artist: "Fixture", durationSec: 41)
            }
            await fulfillment(of: [waiting], timeout: 5)
            guard gate.isWaiting else {
                first.cancel()
                XCTFail("A never reached the controlled transport boundary")
                continue
            }

            audio.stopForTrackSwitch()
            audio.loadDemoTrack(durationSec: 203, autoPlay: false)
            XCTAssertEqual(audio.mode, .demoClock)
            XCTAssertEqual(audio.durationSec, 203)
            let playCallsBeforeRelease = playCalls
            let clockEventsBeforeRelease = clockEvents
            gate.release()
            let oldSucceeded = await first.value
            XCTExpectFailure("F06 stale system playback resumes after the new session at \(boundary)") {
                XCTAssertFalse(oldSucceeded)
                XCTAssertEqual(audio.mode, .demoClock)
                XCTAssertEqual(audio.durationSec, 203)
                XCTAssertEqual(playCalls, playCallsBeforeRelease)
                XCTAssertEqual(clockEvents, clockEventsBeforeRelease)
            }
            audio.stopForTrackSwitch()
        }
    }

}

private enum SystemPlaybackBoundary: String {
    case authorization, prepare, compensation
}

@MainActor
private final class PlaybackGate {
    private var continuation: CheckedContinuation<Void, Never>?
    var isWaiting: Bool { continuation != nil }

    func wait(entered: XCTestExpectation) async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            entered.fulfill()
        }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private actor ControlledBridge {
    private var requests: [String: (URL, CheckedContinuation<(Data, URLResponse), Error>)] = [:]

    func lyrics(title: String, url: URL, started: XCTestExpectation) async throws -> (Data, URLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            requests[title] = (url, continuation)
            started.fulfill()
        }
    }

    func finish(title: String, cancelled: Bool) -> Bool {
        guard let (url, continuation) = requests.removeValue(forKey: title) else { return false }
        if cancelled {
            continuation.resume(throwing: URLError(.cancelled))
        } else if let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) {
            continuation.resume(returning: (Data("""
            {"found":true,"format":"lrc","content":"[00:03]New lyric","source":"offline fixture","fromCache":true}
            """.utf8), response))
        } else {
            continuation.resume(throwing: URLError(.badServerResponse))
        }
        return true
    }
}
