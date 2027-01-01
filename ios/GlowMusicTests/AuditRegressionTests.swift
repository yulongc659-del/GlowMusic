import MediaPlayer
import MetalKit
import os
import XCTest

final class AuditRegressionTests: XCTestCase {
    func testF03LineBodySurvivesTranslationBackfill() throws {
        let fixture = try SharedFixtures.decode("lyrics.json", as: LyricFixtures.self).regressions
        let lines = MetalLyricParser.parseTTML(fixture.lineAndTranslation)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(lines.first?.syllables.map { $0.text + ($0.hasTrailingSpace ? " " : "") }.joined(),
                       "Blue river")
        XCTAssertEqual(lines.first?.translation, "蓝河")
        XCTAssertEqual(lines.first?.startTime, 10)
        XCTAssertEqual(lines.first?.endTime, 12)
    }

    func testF14UntimedSpanInheritsParent() throws {
        let fixture = try SharedFixtures.decode("lyrics.json", as: LyricFixtures.self).regressions
        let syllable = try XCTUnwrap(MetalLyricParser.parseTTML(fixture.untimedSpan).first?.syllables.first)
        XCTAssertEqual([syllable.startTime, syllable.endTime], [10, 12])
    }

    func testF14BackingSiblingsUseUniqueIDs() throws {
        let fixture = try SharedFixtures.decode("lyrics.json", as: LyricFixtures.self).regressions
        let lines = MetalLyricParser.parseTTML(fixture.siblingBacking)
        XCTAssertEqual(lines.filter { $0.role == .backing }.count, 2)
        let syllables = lines.flatMap(\.syllables)
        XCTAssertEqual(Set(lines.map(\.id)).count, lines.count)
        XCTAssertEqual(Set(syllables.map(\.id)).count, syllables.count)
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
            XCTAssertEqual(selected, text.map(String.init))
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
        for (actual, expected) in zip(hotOffsets, fixture.pausedOffsets) {
            XCTAssertEqual(actual, expected, accuracy: 0.001)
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
            XCTAssertEqual(player.queueIndex, 1)
            XCTAssertEqual(player.currentTrack?.canonicalKey, queue[1].canonicalKey)
            XCTAssertFalse(player.isPlaying)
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
            XCTAssertTrue(player.bridgeOnline)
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
        await stage.waitForPendingTrackLoad()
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
            let delayed = Task { @MainActor in
                load(cover: cover, translation: translation)
                await stage.waitForPendingTrackLoad()
            }
            await delayed.value
            XCTAssertTrue(stage.scroll.isBrowsing, "late \(label) should preserve browsing")
            XCTAssertEqual(stage.scroll.scrollableMetrics.offset, anchor, accuracy: 1, "late \(label) should preserve anchor")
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
            XCTAssertFalse(oldSucceeded, "stale playback at \(boundary) must abort")
            XCTAssertEqual(audio.mode, .demoClock)
            XCTAssertEqual(audio.durationSec, 203)
            XCTAssertEqual(playCalls, playCallsBeforeRelease)
            XCTAssertEqual(clockEvents, clockEventsBeforeRelease)
            audio.stopForTrackSwitch()
        }
    }

    func testPlaybackControlsTapIsolation() {
        // Visible bottom playback controls (height 260pt on 844pt screen): y >= 584 must be blocked
        XCTAssertTrue(MetalLyricStageController.isPointInVisibleControlsArea(
            y: 640, viewHeight: 844, isControlsHidden: false, bottomTapAreaHeight: 260, targetBottomInsetPx: 250
        ))
        // Empty space above bottom controls (lyric area): allowed
        XCTAssertFalse(MetalLyricStageController.isPointInVisibleControlsArea(
            y: 420, viewHeight: 844, isControlsHidden: false, bottomTapAreaHeight: 260, targetBottomInsetPx: 250
        ))
        // Controls hidden (fullscreen lyrics): lower screen is not blocked by visible-controls guard
        XCTAssertFalse(MetalLyricStageController.isPointInVisibleControlsArea(
            y: 640, viewHeight: 844, isControlsHidden: true, bottomTapAreaHeight: 260, targetBottomInsetPx: 0
        ))
    }

    func testAppleMusicBlurProfileAlignment() {
        XCTAssertEqual(MetalCascadeSpringScrollEngine.maxAppleBlurPt(config: .default), 4.0, accuracy: 1e-9)
        XCTAssertEqual(MetalLyricRenderer.dofLevelFromBlurPt(0.0), 0.0, accuracy: 1e-9)
        XCTAssertEqual(MetalLyricRenderer.dofLevelFromBlurPt(2.0), 1.0, accuracy: 1e-9)
        XCTAssertEqual(MetalLyricRenderer.dofLevelFromBlurPt(3.0), 2.0, accuracy: 1e-9)
        XCTAssertEqual(MetalLyricRenderer.dofLevelFromBlurPt(4.0), 3.0, accuracy: 1e-9)
        XCTAssertEqual(MetalLyricRenderer.dofLevelFromBlurPt(9.0), 3.0, accuracy: 1e-9)

        let scroll = MetalCascadeSpringScrollEngine()
        let lineYs = [0.0, 80, 160, 240, 320, 400, 480]
        scroll.reset(lineLayoutYs: lineYs, viewportHeight: 800, totalContentHeight: 900)
        scroll.step(dtSec: 1.0 / 60.0, nowPerfSec: 1.0, activeLineIndex: 2, lineLayoutYs: lineYs,
                    config: .default, interludeFocus: nil)
        let blurs = scroll.states.map(\.blur)
        XCTAssertEqual(blurs, [3.0, 3.0, 0.0, 2.0, 3.0, 4.0, 4.0])
    }

    func testAudioBeatAnalyzerFallbackAndDecay() {
        let lfo = AudioBeatAnalyzer.computeAppleFallbackLFO(timeSec: 1.25)
        XCTAssertTrue(lfo.bass.isFinite && lfo.bass >= 0 && lfo.bass <= 1)
        XCTAssertTrue(lfo.mid.isFinite && lfo.mid >= 0 && lfo.mid <= 1)
        XCTAssertTrue(lfo.hi.isFinite && lfo.hi >= 0 && lfo.hi <= 1)

        // 实时 PCM 活跃时正常抬升，暂停后平滑归零
        let analyzer = AudioBeatAnalyzer()
        let gen = analyzer.debugActiveGeneration()
        let nowPerf = 200.0
        for step in 0..<25 {
            analyzer.pushTimedLiveFrame(
                generation: gen,
                mediaTimeSec: Double(step) * 0.01,
                bass: 0.72,
                mid: 0.40,
                hi: 0.25,
                nowSec: nowPerf
            )
        }
        var playingSample = AudioBeatAnalyzer.Bands.zero
        for step in 0..<20 {
            let t = Double(step) * 0.01
            playingSample = analyzer.sampleFrame(
                dtSec: 1.0 / 60.0,
                timeSec: t,
                playbackTimeSec: t,
                isPlaying: true,
                nowPerfSec: nowPerf + 0.05
            )
        }
        XCTAssertTrue(playingSample.isLive)
        XCTAssertGreaterThan(playingSample.bass, 0.25)

        var pausedSample = playingSample
        for _ in 0..<120 {
            pausedSample = analyzer.sampleFrame(
                dtSec: 1.0 / 60.0,
                timeSec: 5.0,
                playbackTimeSec: 5.0,
                isPlaying: false,
                nowPerfSec: nowPerf + 0.5
            )
        }
        XCTAssertLessThan(pausedSample.bass, 0.01)
        XCTAssertLessThan(pausedSample.mid, 0.01)
    }

    func testAppleMusicAdaptiveLineChangeSpring() {
        XCTAssertEqual(EngineConfigModel.default.lineCascadeDelayMs, 50.0, accuracy: 1e-9)

        let tight = MetalCascadeSpringScrollEngine.appleLineChangeSpring(gapSec: 0.10, isWordSynced: true, config: .default)
        XCTAssertEqual(tight.dampingRatio, 0.90, accuracy: 1e-6)
        XCTAssertEqual(tight.response, 0.48, accuracy: 1e-6)
        XCTAssertEqual(tight.leadSec, 0.42, accuracy: 1e-6)

        let wide = MetalCascadeSpringScrollEngine.appleLineChangeSpring(gapSec: 0.90, isWordSynced: true, config: .default)
        XCTAssertEqual(wide.dampingRatio, 0.78, accuracy: 1e-6)
        XCTAssertEqual(wide.response, 0.75, accuracy: 1e-6)
        XCTAssertEqual(wide.leadSec, 0.64, accuracy: 1e-6)

        let lrc = MetalCascadeSpringScrollEngine.appleLineChangeSpring(gapSec: 0.50, isWordSynced: false, config: .default)
        XCTAssertEqual(lrc.stiffness, 100.0, accuracy: 1e-6)
        XCTAssertEqual(lrc.damping, 18.0, accuracy: 1e-6)
    }

    @MainActor
    func testOverlappingDuetLinesNeverSnapBackward() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Requires Metal device")
        }
        let renderer = try MetalLyricRenderer(device: device, colorPixelFormat: .bgra8Unorm)
        _ = renderer.resize(cssWidth: 390, cssHeight: 844, drawableWidth: 780, drawableHeight: 1688, config: .default)

        // Exact extreme scenarios combined:
        // 0..1: fast back-to-back rap (must NOT cut off early at t=1.60)
        // 1..2: 1.5s gap (MUST pre-scroll ahead at t=5.10)
        // 2..4: overlapping duet (must NEVER snap backward)
        // 5..9: 12s ultra-long sustain (15..27) overlapped by 3 lines (17..20, 20..23, 23..26) + next (26..29)
        //       MUST keep activeLineIndex on line 5 until its long-note climax finishes,
        //       while keeping already-sung un-scrolled lines (6, 7) sharp (effectiveBlur == 0) until scrolled past!
        let ttml = """
        <tt><body><div>
          <p begin="0.0s" end="2.0s"><span begin="0.0s" end="1.0s">还有拿着</span><span begin="1.0s" end="2.0s">恐怖份子</span></p>
          <p begin="2.0s" end="4.0s"><span begin="2.0s" end="3.0s">隔着屏幕</span><span begin="3.0s" end="4.0s">不认识</span></p>
          <p begin="5.5s" end="10.0s"><span begin="5.5s" end="7.5s">我飘向</span><span begin="7.5s" end="10.0s">北方</span></p>
          <p begin="6.5s" end="11.1s"><span begin="6.5s" end="8.5s">我梦在</span><span begin="8.5s" end="11.1s">前方</span></p>
          <p begin="10.7s" end="14.0s"><span begin="10.7s" end="12.5s">肩上沉重</span><span begin="12.5s" end="14.0s">的行囊</span></p>
          <p begin="15.0s" end="27.0s"><span begin="15.0s" end="17.0s">有没有谁</span><span begin="17.0s" end="27.0s">救救我</span></p>
          <p begin="17.0s" end="20.0s"><span begin="17.0s" end="18.5s">He shows</span><span begin="18.5s" end="20.0s">the way</span></p>
          <p begin="20.0s" end="23.0s"><span begin="20.0s" end="21.5s">Dark age</span><span begin="21.5s" end="23.0s">mercy</span></p>
          <p begin="23.0s" end="26.0s"><span begin="23.0s" end="24.5s">Father my</span><span begin="24.5s" end="26.0s">heart aches</span></p>
          <p begin="26.0s" end="29.0s"><span begin="26.0s" end="27.5s">为什么我</span><span begin="27.5s" end="29.0s">日夜煎熬</span></p>
        </div></body></tt>
        """
        let lines = MetalLyricParser.parseTTML(ttml)
        XCTAssertEqual(lines.count, 10)
        renderer.setLines(lines, config: .default, manualGlowGlyphs: [:], manualGlowVersion: 0)

        // 1) Fast line must finish singing before advancing (at t=1.60, still 0.40s left -> stay on line 0)
        XCTAssertEqual(renderer.resolveActiveLine(nowSec: 1.60, allowLookahead: true).index, 0)
        // 2) After line 1 finishes at 4.0s, during 1.5s gap before line 2 (5.5s), pre-scroll fires at t=5.10!
        XCTAssertEqual(renderer.resolveActiveLine(nowSec: 5.10, allowLookahead: true).index, 2)
        // 3) During 12s sustain (line 5, 15..27) at t=24.0, focus MUST stay on line 5 so its long-note climax isn't cut off!
        XCTAssertEqual(renderer.resolveActiveLine(nowSec: 24.0, allowLookahead: true).index, 5)

        // 4) Matching Apple Music: un-scrolled finished lines (6, 7) below activeLineIndex=5 stay BOTH
        //    completely sharp (0pt blur) AND full-bright swept white (vocalFocus == 1.0 -> lineAlpha == 1.0, sweepWeight == 1.0);
        //    upcoming unstarted line (9) stays blurred (4pt); scrolled-above past line (4) blurs immediately (3pt);
        //    interlude past line also blurs cleanly when interlude dots appear!
        let finishedUnscrolled = MetalLyricRenderer.computeLineFocusAndBlur(
            lineIndex: 6, activeLineIndex: 5, interludePreviousLineIndex: nil,
            stBlur: 2.0, vocalStartSec: 17.0, vocalEndSec: 20.0, nowSec: 24.0, pressFade: 0.0
        )
        XCTAssertEqual(finishedUnscrolled.effectiveBlur, 0.0, accuracy: 1e-9)
        XCTAssertEqual(finishedUnscrolled.vocalFocus, 1.0, accuracy: 1e-9)

        let upcomingUnstarted = MetalLyricRenderer.computeLineFocusAndBlur(
            lineIndex: 9, activeLineIndex: 5, interludePreviousLineIndex: nil,
            stBlur: 4.0, vocalStartSec: 26.0, vocalEndSec: 29.0, nowSec: 24.0, pressFade: 0.0
        )
        XCTAssertEqual(upcomingUnstarted.effectiveBlur, 4.0, accuracy: 1e-9)

        let scrolledPast = MetalLyricRenderer.computeLineFocusAndBlur(
            lineIndex: 4, activeLineIndex: 5, interludePreviousLineIndex: nil,
            stBlur: 3.0, vocalStartSec: 10.7, vocalEndSec: 14.0, nowSec: 15.1, pressFade: 0.0
        )
        XCTAssertEqual(scrolledPast.effectiveBlur, 3.0, accuracy: 1e-9)

        let interludePast = MetalLyricRenderer.computeLineFocusAndBlur(
            lineIndex: 1, activeLineIndex: 1, interludePreviousLineIndex: 1,
            stBlur: 3.0, vocalStartSec: 2.0, vocalEndSec: 4.0, nowSec: 5.0, pressFade: 0.0
        )
        XCTAssertEqual(interludePast.effectiveBlur, 3.0, accuracy: 1e-9)

        // 5) Full 20ms sweep across all 10 lines must be strictly monotonic (zero backward snaps!)
        var maxSeen = 0
        for step in 0...1450 {
            let t = Double(step) * 0.02
            let idx = renderer.resolveActiveLine(nowSec: t, allowLookahead: true).index
            XCTAssertGreaterThanOrEqual(idx, maxSeen, "Backward snap at t=\(t): \(idx) < \(maxSeen)")
            maxSeen = max(maxSeen, idx)
        }
        XCTAssertEqual(maxSeen, 9)
    }

    func testHangulSyllableWordsMergeAndAccumulateDuration() {
        let ttml = """
        <tt><body><div>
          <p begin="0s" end="3.3s"><span begin="0.0s" end="0.3s">사</span><span begin="0.3s" end="0.6s">랑</span><span begin="0.6s" end="0.9s">해</span><span begin="0.9s" end="1.2s">요</span><span begin="1.2s" end="1.5s">아</span> <span begin="1.5s" end="1.8s">너</span><span begin="1.8s" end="2.1s">를</span><span begin="2.1s" end="2.4s"> 기</span><span begin="2.4s" end="2.7s">억</span><span begin="2.7s" end="3.0s">해</span><span begin="3.0s" end="3.3s">줘</span></p>
        </div></body></tt>
        """
        let lines = MetalLyricParser.parseTTML(ttml)
        XCTAssertEqual(lines.count, 1)
        let resolved = MetalLongNoteEngine.resolveLineLongNoteUnits(line: lines[0], config: .default)
        XCTAssertEqual(resolved.list.map(\.text), ["사랑해요아", "너를", "기억해줘"])
        XCTAssertEqual(resolved.list[0].duration, 1.5, accuracy: 1e-6)
        XCTAssertTrue(resolved.list[0].isLongNote)
        XCTAssertEqual(resolved.list[1].duration, 0.6, accuracy: 1e-6)
        XCTAssertFalse(resolved.list[1].isLongNote)
        XCTAssertEqual(resolved.list[2].duration, 1.2, accuracy: 1e-6)
        XCTAssertTrue(resolved.list[2].isLongNote)

        // 8-char Hangul word must still be blocked by 7-char limit
        let longSpans = Array("사랑해요사랑해요").enumerated().map { idx, ch in
            "<span begin=\"\(String(format: "%.1f", Double(idx) * 0.3))s\" end=\"\(String(format: "%.1f", Double(idx + 1) * 0.3))s\">\(ch)</span>"
        }.joined()
        let longLines = MetalLyricParser.parseTTML("<tt><body><div><p begin=\"0s\" end=\"2.4s\">\(longSpans)</p></div></body></tt>")
        let longResolved = MetalLongNoteEngine.resolveLineLongNoteUnits(line: longLines[0], config: .default)
        XCTAssertEqual(longResolved.list.count, 1)
        XCTAssertTrue(longResolved.list[0].blockedByPhraseLength)
        XCTAssertFalse(longResolved.list[0].isLongNote)

        // Japanese Kana without spaces must NOT falsely merge into a single word
        let kanaSpans = Array("ありがとう").enumerated().map { idx, ch in
            "<span begin=\"\(String(format: "%.1f", Double(idx) * 0.3))s\" end=\"\(String(format: "%.1f", Double(idx + 1) * 0.3))s\">\(ch)</span>"
        }.joined()
        let kanaLines = MetalLyricParser.parseTTML("<tt><body><div><p begin=\"0s\" end=\"1.5s\">\(kanaSpans)</p></div></body></tt>")
        let kanaResolved = MetalLongNoteEngine.resolveLineLongNoteUnits(line: kanaLines[0], config: .default)
        XCTAssertEqual(kanaResolved.list.count, 5)
        XCTAssertFalse(kanaResolved.list.contains { $0.isLongNote })

        // Hyphenated words are allowed to trigger long-note effects:
        // - Hyphens occupy character slots toward the 7-char limit ("오-오-오-오" = 7 chars -> allowed; "Eh-eh-eh" = 8 chars -> blocked; "오-오-오-오-오" = 9 chars -> blocked)
        // - Standalone hyphen spans do NOT contribute their own time to word duration (nor inflate Chinese threshold)
        // - Apostrophe contractions like "don't" remain unaffected.
        let hyphenTtml = """
        <tt><body><div>
          <p begin="0s" end="13.5s"><span begin="0.0s" end="0.4s">오-</span><span begin="0.4s" end="0.8s">오-</span><span begin="0.8s" end="1.2s">오-</span><span begin="1.2s" end="1.6s">오</span> <span begin="1.6s" end="2.1s">Eh-</span><span begin="2.1s" end="2.6s">eh-</span><span begin="2.6s" end="3.2s">eh</span> <span begin="3.2s" end="4.8s">don't</span> <span begin="4.8s" end="5.2s">Oh</span><span begin="5.2s" end="5.8s">-</span><span begin="5.8s" end="6.2s">oh</span> <span begin="6.2s" end="6.8s">Oh</span><span begin="6.8s" end="7.2s">-</span><span begin="7.2s" end="7.8s">oh</span> <span begin="7.8s" end="8.4s">Oh</span><span begin="8.4s" end="9.2s">-</span> <span begin="9.2s" end="10.8s">crystal</span><span begin="10.8s" end="11.0s">-</span> <span begin="11.0s" end="11.4s">오-</span><span begin="11.4s" end="11.8s">오-</span><span begin="11.8s" end="12.2s">오-</span><span begin="12.2s" end="12.6s">오-</span><span begin="12.6s" end="13.0s">오</span> <span begin="13.0s" end="13.5s">---</span></p>
        </div></body></tt>
        """
        let hyphenLines = MetalLyricParser.parseTTML(hyphenTtml)
        let hyphenResolved = MetalLongNoteEngine.resolveLineLongNoteUnits(line: hyphenLines[0], config: .default)
        XCTAssertEqual(hyphenResolved.list.map(\.text), ["오-오-오-오", "Eh-eh-eh", "don't", "Oh-oh", "Oh-oh", "Oh-", "crystal-", "오-오-오-오-오", "---"])
        XCTAssertTrue(hyphenResolved.list[0].isLongNote, "오-오-오-오 占 7 字符，应允许高光特效")
        XCTAssertFalse(hyphenResolved.list[0].blockedByPhraseLength)
        XCTAssertFalse(hyphenResolved.list[1].isLongNote, "Eh-eh-eh 占 8 字符（6 字母 + 2 连字符），应超过 7 字符被禁止")
        XCTAssertTrue(hyphenResolved.list[1].blockedByPhraseLength)
        XCTAssertTrue(hyphenResolved.list[2].isLongNote, "don't 正常触发")
        XCTAssertEqual(hyphenResolved.list[3].duration, 0.8, accuracy: 1e-6, "独立连字符时长 0.6s 不应计入整词时长")
        XCTAssertFalse(hyphenResolved.list[3].isLongNote, "剔除连字符后仅 0.8s，不应触发")
        XCTAssertEqual(hyphenResolved.list[4].duration, 1.2, accuracy: 1e-6, "剔除连字符 0.4s 后有效时长 1.2s")
        XCTAssertTrue(hyphenResolved.list[4].isLongNote, "Oh-oh 占 5 字符且有效时长 1.2s，应触发高光特效")
        // 验证触发的 Oh-oh 中连字符 span 同样进入映射以便视觉占位与高光
        let okHyphenSylId = hyphenLines[0].syllables[12].id // second "Oh" + "-" + "oh" -> "-"
        XCTAssertEqual(hyphenLines[0].syllables[12].text, "-")
        XCTAssertNotNil(hyphenResolved.map[okHyphenSylId]?[0], "连字符应和字母一样参与长音特效占位渲染")
        XCTAssertEqual(hyphenResolved.list[5].duration, 0.6, accuracy: 1e-6, "尾随独立连字符不计入时长")
        XCTAssertFalse(hyphenResolved.list[5].isLongNote)
        XCTAssertTrue(hyphenResolved.list[6].blockedByPhraseLength, "crystal- 为 7 字母 + 1 连字符 = 8 字符，应禁止特效")
        XCTAssertFalse(hyphenResolved.list[6].isLongNote)
        XCTAssertTrue(hyphenResolved.list[7].blockedByPhraseLength, "오-오-오-오-오 为 9 字符，应禁止特效")
        XCTAssertFalse(hyphenResolved.list[7].isLongNote)
        XCTAssertFalse(hyphenResolved.list[8].isLongNote, "纯连字符永不触发特效")

        // 中文带独立连字符：门槛仅按 2 汉字算（zhBase + zhStep）、连字符时长不计入，但占 1 字符位
        let zhHyphenTtml = """
        <tt><body><div>
          <p begin="0s" end="5.0s"><span begin="0.0s" end="0.6s">啊</span><span begin="0.6s" end="1.4s">-</span><span begin="1.4s" end="2.0s">啊</span> <span begin="2.0s" end="2.9s">啊</span><span begin="2.9s" end="3.2s">-</span><span begin="3.2s" end="4.1s">啊</span></p>
        </div></body></tt>
        """
        let zhHyphenLines = MetalLyricParser.parseTTML(zhHyphenTtml)
        let zhHyphenResolved = MetalLongNoteEngine.resolveLineLongNoteUnits(line: zhHyphenLines[0], config: .default)
        let expectedTwoZhThreshold = EngineConfigModel.default.zhBaseDurationSec + EngineConfigModel.default.zhStepDurationSec
        XCTAssertEqual(zhHyphenResolved.list.map(\.text), ["啊-啊", "啊-啊"])
        XCTAssertEqual(zhHyphenResolved.list[0].lyricCharCount, 2)
        XCTAssertEqual(zhHyphenResolved.list[0].requiredThreshold, expectedTwoZhThreshold, accuracy: 1e-6)
        XCTAssertEqual(zhHyphenResolved.list[0].duration, 1.2, accuracy: 1e-6)
        XCTAssertFalse(zhHyphenResolved.list[0].isLongNote)
        XCTAssertEqual(zhHyphenResolved.list[1].duration, 1.8, accuracy: 1e-6)
        XCTAssertTrue(zhHyphenResolved.list[1].isLongNote)
    }

    // MARK: - F12 / F19 / F21 / F22 / F25 / F27 / F28 / F29 / F37 Regressions

    @MainActor
    func testF12KeychainMigrationReadBackAndBridgeIsolation() async throws {
        try await withIsolatedStorage { directory, defaults in
            let backend = TestMemoryCredentialBackend()
            let store = KeychainCredentialStore(service: "com.glowmusic.test", backend: backend, legacyDefaults: defaults)

            // 1) Legacy plaintext UserDefaults credential migrates to Keychain and removes old key ONLY after read-back verify
            let legacyKey = "glowmusic.nativeNeteaseCookie.v1"
            defaults.set("MUSIC_U=test_token_abc; __csrf=xyz", forKey: legacyKey)
            let migrated = store.readString(account: "netease.cookie.v1", legacyDefaultsKey: legacyKey)
            XCTAssertEqual(migrated, "MUSIC_U=test_token_abc; __csrf=xyz")
            XCTAssertNil(defaults.string(forKey: legacyKey), "Legacy plaintext key must be removed after verified migration")
            XCTAssertEqual(backend.readData(service: "com.glowmusic.test", account: "netease.cookie.v1"),
                           Data("MUSIC_U=test_token_abc; __csrf=xyz".utf8))

            // 2) If Keychain write fails (e.g. locked device), legacy key must NOT be deleted
            let legacyQqKey = "glowmusic.nativeQqCookie.v1"
            defaults.set("uin=12345; qm_keyst=secret", forKey: legacyQqKey)
            backend.failWrites = true
            let preserved = store.readString(account: "qq.cookie.v1", legacyDefaultsKey: legacyQqKey)
            XCTAssertEqual(preserved, "uin=12345; qm_keyst=secret")
            XCTAssertEqual(defaults.string(forKey: legacyQqKey), "uin=12345; qm_keyst=secret")

            // 3) Logout clears Keychain cleanly
            backend.failWrites = false
            store.delete(account: "netease.cookie.v1", legacyDefaultsKey: legacyKey)
            XCTAssertEqual(store.readString(account: "netease.cookie.v1", legacyDefaultsKey: legacyKey), "")

            // 4) PlayerStore defaults to NOT forwarding device credentials to bridge
            let player = PlayerStore(library: LibraryStore(storageDirectory: directory))
            XCTAssertFalse(player.syncCredentialsToBridge)
        }
    }

    func testF19ArtworkCacheBudgetDownsampleLazyDataUrlAndDiskPrune() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-f19-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // 1) Downsampling caps oversized 1200x1200 image to <= 320px before full decode
        let bigRenderer = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 1200))
        let bigImg = bigRenderer.image { ctx in
            UIColor.systemIndigo.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 1200, height: 1200))
        }
        let bigJpeg = try XCTUnwrap(bigImg.jpegData(compressionQuality: 0.85))
        let downsampled = try XCTUnwrap(ArtworkCacheActor.decodeDownsampledImage(data: bigJpeg, maxPixelSize: 320))
        XCTAssertLessThanOrEqual(max(downsampled.size.width * downsampled.scale, downsampled.size.height * downsampled.scale), 322)

        // 2) Bounded LRU budget evicts oldest entries; includeDataUrl=false avoids Base64 encoding
        let cache = ArtworkCacheActor(
            imageCostLimitBytes: 2 * 1024 * 1024,
            diskSoftLimitBytes: 4 * 1024 * 1024,
            cacheDirectory: tempDir
        )
        let tile = UIGraphicsImageRenderer(size: CGSize(width: 512, height: 512)).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
        }
        var registeredUrls: [String] = []
        for idx in 0..<8 {
            let res = await cache.registerNativeImage(tile, key: "track-\(idx)", includeDataUrl: false)
            XCTAssertNil(res.dataUrl, "Metal path must skip eager Data URL encoding")
            if let fileUrl = res.fileUrl { registeredUrls.append(fileUrl) }
        }
        let statsAfterLoad = await cache.memoryStats()
        XCTAssertLessThanOrEqual(statsAfterLoad.imageBytes, 2 * 1024 * 1024)
        XCTAssertEqual(statsAfterLoad.dataUrlCount, 0)

        // 3) Lazy Data URL encodes on demand when includeDataUrl=true
        let demoRes = await cache.loadArtwork(urlString: "demo://crimson", bridgeBaseURL: "", includeDataUrl: true)
        XCTAssertNotNil(demoRes.dataUrl)
        let statsAfterDataUrl = await cache.memoryStats()
        XCTAssertEqual(statsAfterDataUrl.dataUrlCount, 1)

        // 4) Memory warning evicts cached images & dataUrls cleanly
        await cache.handleMemoryWarning()
        let statsAfterWarning = await cache.memoryStats()
        XCTAssertEqual(statsAfterWarning.imageBytes, 0)
        XCTAssertEqual(statsAfterWarning.dataUrlCount, 0)

        // 5) Disk prune preserves library-referenced files even under limit pressure
        let protectedUrl = try XCTUnwrap(registeredUrls.first)
        let protectedFile = try XCTUnwrap(ArtworkCacheActor.resolveLocalArtworkURL(for: protectedUrl, in: tempDir))
        XCTAssertTrue(FileManager.default.fileExists(atPath: protectedFile.path))
        _ = await cache.pruneDiskCacheIfNeeded(preservingArtworkURLs: [protectedUrl])
        XCTAssertTrue(FileManager.default.fileExists(atPath: protectedFile.path))
    }

    @MainActor
    func testF21AudioFailureSeparatedFromPauseAndStaleEndIgnored() throws {
        let engine = AudioEngine()
        var endedCount = 0
        var failedMessages: [String] = []
        engine.onTrackEnded = { endedCount += 1 }
        engine.onPlaybackFailed = { failedMessages.append($0) }

        let urlA = URL(string: "https://example.invalid/a.mp3")!
        let urlB = URL(string: "https://example.invalid/b.mp3")!
        engine.loadStream(url: urlA, fallbackDurationSec: 180, autoPlay: true)
        let sessionA = engine.debugCurrentAVSession()
        XCTAssertEqual(engine.playbackStatus, .loading)

        engine.loadStream(url: urlB, fallbackDurationSec: 210, autoPlay: true)
        let sessionB = engine.debugCurrentAVSession()
        XCTAssertNotEqual(sessionA.sessionGen, sessionB.sessionGen)

        // Stale end notification from track A must NEVER end or skip track B
        engine.handleAVItemDidPlayToEnd(sessionGen: sessionA.sessionGen, item: sessionA.item)
        XCTAssertEqual(endedCount, 0)

        // Item failure on track B sets explicit .failed state, clears isPlaying, and does NOT fire onTrackEnded
        engine.handleAVItemFailure(sessionGen: sessionB.sessionGen, item: sessionB.item, message: "HTTP 403")
        XCTAssertEqual(engine.playbackStatus, .failed("HTTP 403"))
        XCTAssertFalse(engine.isPlaying)
        XCTAssertFalse(engine.isClockAdvancing)
        XCTAssertEqual(failedMessages, ["HTTP 403"])
        XCTAssertEqual(endedCount, 0)

        // Even if a late end arrives for a failed item, it must NOT advance to next track
        engine.handleAVItemDidPlayToEnd(sessionGen: sessionB.sessionGen, item: sessionB.item)
        XCTAssertEqual(endedCount, 0)
    }

    @MainActor
    func testF22LibraryStoreQuarantinesCorruptFileRestoresBackupAndCoalescesWrites() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-f22-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let trackA = BuiltInDemoTracks.all[0]
        let trackB = BuiltInDemoTracks.all[1]

        // Write two distinct versions so library-state.backup.json captures valid prior state
        let lib1 = LibraryStore(storageDirectory: dir)
        lib1.toggleFavorite(trackA)
        lib1.flushPendingWrites()
        lib1.toggleFavorite(trackB)
        lib1.flushPendingWrites()

        // Batch artwork update persists cleanly
        lib1.updateArtworksBatch([
            (track: trackA, artworkUrl: "https://cdn.example/a.jpg"),
            (track: trackB, artworkUrl: "https://cdn.example/b.jpg"),
        ])
        lib1.flushPendingWrites()

        let mainFile = dir.appendingPathComponent("library-state.json")
        let backupFile = dir.appendingPathComponent("library-state.backup.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mainFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupFile.path))

        // Corrupt primary file with truncated JSON; reopening MUST quarantine it & recover from backup
        let brokenBytes = Data("{\"favorites\":[{\"id\":\"broken".utf8)
        try brokenBytes.write(to: mainFile, options: .atomic)

        let recovered = LibraryStore(storageDirectory: dir)
        let quarantined = try XCTUnwrap(recovered.quarantinedCorruptedFileURL)
        XCTAssertEqual(try Data(contentsOf: quarantined), brokenBytes)
        XCTAssertNotNil(recovered.lastPersistenceError)
        XCTAssertTrue(recovered.isFavorite(trackA), "Valid backup must be restored automatically")
    }

    func testF27ManualGlowEditorReusesStageParserWithNestedBgAndScriptToggle() {
        let ttml = """
        <t:tt xmlns:t="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
          <t:body><t:div>
            <t:p begin="0s" end="4s"><t:span begin="0s" end="2s">头发</t:span><t:span begin="2s" end="4s">飞扬</t:span><t:span ttm:role="x-bg" begin="1s" end="4s"><t:span begin="1s" end="2.5s">(和声</t:span><t:span begin="2.5s" end="4s">回应)</t:span></t:span></t:p>
            <t:p begin="5s" end="8s"><t:span begin="5s" end="7s">头发</t:span><t:span begin="7s" end="8s">飞扬</t:span></t:p>
          </t:div></t:body>
        </t:tt>
        """
        let stageLines = MetalLyricParser.parseTTML(ttml)
        let stageChoices = MetalManualGlowResolver.buildLineChoices(from: stageLines)
        let editorChoices = PlayerStore.parseManualGlowLineChoices(content: ttml, format: .ttml, scriptMode: .traditional)

        XCTAssertEqual(editorChoices.count, 2)
        // Nested x-bg span with inner spans must not be truncated by regex and keys must match stage 1:1
        for choice in editorChoices {
            XCTAssertNotNil(stageChoices[choice.lineKey], "Editor lineKey \(choice.lineKey) must exist in stage glowChoices")
        }
        XCTAssertEqual(editorChoices[0].count, 2)
        XCTAssertEqual(editorChoices[0].lineKey, "text:头发飞扬")
        XCTAssertEqual(editorChoices[0].displayText, "头发飞扬", "即使舞台切为繁体，手动特效编辑器展示文案仍始终保持简体")

        // 原文为繁体 TTML 时，编辑器展示文案仍统一转简体，且输入简体或繁体片段均能 100% 精准命中舞台字形
        let tradTtml = """
        <tt><body><div>
          <p begin="0s" end="4s"><span begin="0s" end="2s">我快要</span><span begin="2s" end="4s">爆發了</span></p>
        </div></body></tt>
        """
        let tradStageLines = MetalLyricParser.parseTTML(tradTtml)
        let tradStageChoices = MetalManualGlowResolver.buildLineChoices(from: tradStageLines)
        let tradEditorChoices = PlayerStore.parseManualGlowLineChoices(content: tradTtml, format: .ttml, scriptMode: .traditional)
        XCTAssertEqual(tradEditorChoices.first?.displayText, "我快要爆发了", "繁体原词在手动特效列表中也应统一展示为简体")

        let simPhraseMark = ManualGlowMark(lineKey: tradEditorChoices[0].lineKey, phrase: "爆发")
        let simResolved = MetalManualGlowResolver.resolveGlyphs(choices: tradStageChoices, marks: [simPhraseMark])
        XCTAssertFalse(simResolved.isEmpty, "输入简体片段必须精准命中繁体原词舞台音节")

        let tradPhraseMark = ManualGlowMark(lineKey: "text:头发飞扬", phrase: "飛揚")
        let tradOnSimResolved = MetalManualGlowResolver.resolveGlyphs(choices: stageChoices, marks: [tradPhraseMark])
        XCTAssertFalse(tradOnSimResolved.isEmpty, "输入繁体片段也必须精准命中简体原词舞台音节")
    }

    func testF28TranslationBackfillRetryWindow() {
        let englishXml = "<tt><body><div><p begin=\"0s\" end=\"3s\"><span begin=\"0s\" end=\"3s\">Hello darkness my old friend</span></p></div></body></tt>"
        let failedCached = AutoLyricsResponse(
            found: true,
            fromCache: true,
            source: "AMLL TTML",
            sourceId: "amll",
            format: .ttml,
            syllableSynced: true,
            translationBackfilled: false,
            translationStatus: "failed",
            translationAttemptedAt: 1000,
            translationRetryAfter: 1600,
            content: englishXml
        )
        // Before retry window expires: do not spam NetEase
        XCTAssertFalse(NativeLyricsService.shouldAttemptTranslationBackfill(for: failedCached, autoBackfill: true, nowSec: 1200))
        // After retry window expires: automatically retry translation backfill even for cached response!
        XCTAssertTrue(NativeLyricsService.shouldAttemptTranslationBackfill(for: failedCached, autoBackfill: true, nowSec: 1605))

        var available = failedCached
        available.translationStatus = "available"
        available.translationBackfilled = true
        XCTAssertFalse(NativeLyricsService.shouldAttemptTranslationBackfill(for: available, autoBackfill: true, nowSec: 9999))
    }

    func testF37AllCooldownMirrorProbeRotatesEarliestExpiringAndIgnoresCancel() async {
        let clock = MutableTestClock(now: Date(timeIntervalSince1970: 1_000))
        let service = NativeLyricsService(nowProvider: { clock.now })
        let a = URL(string: "https://a.example/lyric.ttml")!
        let b = URL(string: "https://b.example/lyric.ttml")!
        let c = URL(string: "https://c.example/lyric.ttml")!
        let d = URL(string: "https://d.example/lyric.ttml")!

        // Cancelled error must NEVER cool down host D
        await service.recordHostTransportFailure(d, error: URLError(.cancelled))
        let withD = await service.selectMirrorTargets(from: [d])
        XCTAssertEqual(withD.targets, [d])
        XCTAssertNil(withD.probeHost)

        // Cool down A (t=1000 -> 1180), B (t=1010 -> 1190), C (t=1020 -> 1200)
        await service.recordHostTransportFailure(a, error: URLError(.timedOut))
        clock.advance(by: 10)
        await service.recordHostTransportFailure(b, error: URLError(.timedOut))
        clock.advance(by: 10)
        await service.recordHostTransportFailure(c, error: URLError(.timedOut))
        clock.advance(by: 10) // t=1030

        // First probe chooses earliest-expiring host A; concurrent caller must NOT pile up another probe
        let probe1 = await service.selectMirrorTargets(from: [a, b, c])
        XCTAssertEqual(probe1.targets, [a])
        XCTAssertEqual(probe1.probeHost, "a.example")

        let concurrent = await service.selectMirrorTargets(from: [a, b, c])
        XCTAssertTrue(concurrent.targets.isEmpty, "Single-flight probe must block duplicate concurrent probes")

        // Probe A fails -> rotates behind C; next probe selects B (not stuck on A!)
        await service.finishMirrorProbe(host: "a.example", succeeded: false)
        let probe2 = await service.selectMirrorTargets(from: [a, b, c])
        XCTAssertEqual(probe2.targets, [b])
        XCTAssertEqual(probe2.probeHost, "b.example")

        // Probe B succeeds -> ONLY B recovers while A and C remain cooling down
        await service.finishMirrorProbe(host: "b.example", succeeded: true)
        let afterRecovery = await service.selectMirrorTargets(from: [a, b, c])
        XCTAssertEqual(afterRecovery.targets, [b])
        XCTAssertNil(afterRecovery.probeHost)
    }

    @MainActor
    func testF25AndF29DeferredDrawableAndCoverModeScrollSnap() throws {
        // F29: snapToActiveLine lands directly on target line with zero velocity and exact Apple blur profile
        let scroll = MetalCascadeSpringScrollEngine()
        let lineYs = [0.0, 80, 160, 240, 320, 400, 480]
        scroll.reset(lineLayoutYs: lineYs, viewportHeight: 800, totalContentHeight: 900)
        scroll.snapToActiveLine(activeLineIndex: 4, lineLayoutYs: lineYs, config: .default, interludeFocus: nil)
        XCTAssertEqual(scroll.states[4].vy, 0.0, accuracy: 1e-9)
        XCTAssertEqual(scroll.states[4].blur, 0.0, accuracy: 1e-9)
        XCTAssertEqual(scroll.states[3].blur, 3.0, accuracy: 1e-9)
        XCTAssertEqual(scroll.states[5].blur, 2.0, accuracy: 1e-9)
        XCTAssertEqual(scroll.states[6].blur, 3.0, accuracy: 1e-9)
        XCTAssertFalse(scroll.hasActiveMotion)

        // F25: Rendering into an offscreen MTKView with nil drawable must never leak inflightSemaphore slots
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Requires Metal device")
        }
        let renderer = try MetalLyricRenderer(device: device, colorPixelFormat: .bgra8Unorm)
        _ = renderer.resize(cssWidth: 390, cssHeight: 844, drawableWidth: 780, drawableHeight: 1688, config: .default)
        let offscreenView = MTKView(frame: .zero, device: device)
        for frame in 0..<10 {
            renderer.renderFrame(
                in: offscreenView,
                nowSec: Double(frame) * 0.1,
                elapsedPerfSec: Double(frame) * 0.016,
                dtSec: 0.016,
                activeLineIndex: 0,
                scrollEngine: scroll,
                config: .default,
                showLyricsLayer: false,
                isPlayingBackdrop: true
            )
        }
        XCTAssertEqual(renderer.skippedInflightFrames, 0, "Deferred drawable must never leak inflightSemaphore slots")
        XCTAssertEqual(renderer.skippedDrawableFrames, 10)
    }

    func testIssue4QqPublicSearchAndLyricCandidateParsing() {
        let newJsonSongsPayload: [String: Any] = [
            "code": 0,
            "data": [
                "song": [
                    "list": [
                        [
                            "id": 97773,
                            "mid": "0039MnYb0qxYhV",
                            "name": "晴天",
                            "title": "晴天",
                            "interval": 269,
                            "singer": [["id": 4558, "mid": "0025NhlN2yWrP4", "name": "周杰伦"]],
                            "album": ["id": 8220, "mid": "000MkMni19ClKG", "name": "叶惠美"],
                            "file": ["media_mid": "003Qui1q2u1Zho", "size_flac": 29123456],
                            "pay": ["pay_play": 1],
                        ],
                        [
                            "songid": 102065756,
                            "songmid": "002Zkt5S2z8egx",
                            "songname": "七里香",
                            "interval": 299,
                            "singer": [["name": "周杰伦"]],
                            "albummid": "003DFqvG192p2A",
                            "albumname": "七里香",
                            "strMediaMid": "002Zkt5S2z8egx",
                        ],
                    ],
                ],
            ],
        ]

        let songs = NativeQqService.parseSearchSongsPayload(newJsonSongsPayload)
        XCTAssertEqual(songs.count, 2)
        XCTAssertEqual(songs[0].id, "qq:0039MnYb0qxYhV")
        XCTAssertEqual(songs[0].qqSongId, "97773")
        XCTAssertEqual(songs[0].mediaMid, "003Qui1q2u1Zho")
        XCTAssertEqual(songs[0].album, "叶惠美")
        XCTAssertEqual(songs[0].artworkUrl, "https://y.gtimg.cn/music/photo_new/T002R500x500M000000MkMni19ClKG.jpg")
        XCTAssertEqual(songs[1].id, "qq:002Zkt5S2z8egx")
        XCTAssertEqual(songs[1].qqSongId, "102065756")

        let artistsT9 = NativeQqService.parseSearchArtistsPayload([
            "data": [
                "singer": [
                    "list": [[
                        "singerMID": "0025NhlN2yWrP4",
                        "singerName": "<em>周杰伦</em>",
                        "singerPic": "http://y.gtimg.cn/music/photo_new/T001R150x150M0000025NhlN2yWrP4.jpg",
                    ]],
                ],
            ],
        ])
        XCTAssertEqual(artistsT9.count, 1)
        XCTAssertEqual(artistsT9[0].id, "0025NhlN2yWrP4")
        XCTAssertEqual(artistsT9[0].title, "周杰伦")
        XCTAssertTrue(artistsT9[0].artworkUrl.hasPrefix("https://"))

        let artistsSmartbox = NativeQqService.parseSearchArtistsPayload([
            "data": [
                "singer": [
                    "itemlist": [[
                        "mid": "004Ya5GP1ckXTA",
                        "name": "晴天姐妹",
                        "pic": "http://y.gtimg.cn/music/photo_new/T001R150x150M000004Ya5GP1ckXTA_3.jpg",
                    ]],
                ],
            ],
        ])
        XCTAssertEqual(artistsSmartbox.count, 1)
        XCTAssertEqual(artistsSmartbox[0].id, "004Ya5GP1ckXTA")

        let albums = NativeQqService.parseSearchAlbumsPayload([
            "data": [
                "album": [
                    "list": [[
                        "albumMID": "000MkMni19ClKG",
                        "albumName": "叶惠美",
                        "singerName": "周杰伦",
                        "albumPic": "http://y.gtimg.cn/music/photo_new/T002R180x180M000000MkMni19ClKG_5.jpg",
                    ]],
                ],
            ],
        ])
        XCTAssertEqual(albums.count, 1)
        XCTAssertEqual(albums[0].id, "000MkMni19ClKG")
        XCTAssertEqual(albums[0].subtitle, "周杰伦")

        let jsonpData = Data(#"MusicJsonCallback({"code":0,"data":{"list":[{"dissid":"7526057833","dissname":"<em>晴天</em> &amp; 怀旧","imgurl":"http://music-file.y.qq.com/a.jpg","creator":{"name":"小雨天气"}}]}})"#.utf8)
        let decoded = NativeQqService.decodeQQJSONObject(from: jsonpData)
        XCTAssertNotNil(decoded)
        let playlists = NativeQqService.parseSearchPlaylistsPayload(decoded ?? [:])
        XCTAssertEqual(playlists.count, 1)
        XCTAssertEqual(playlists[0].id, "7526057833")
        XCTAssertEqual(playlists[0].title, "晴天 & 怀旧")
        XCTAssertEqual(playlists[0].subtitle, "小雨天气")
        XCTAssertEqual(playlists[0].artworkUrl, "https://music-file.y.qq.com/a.jpg")

        let lyricCandidates = NativeLyricsService.parseQqSearchCandidates(from: newJsonSongsPayload)
        XCTAssertEqual(lyricCandidates.count, 2)
        XCTAssertEqual(lyricCandidates[0].id, "0039MnYb0qxYhV")
        XCTAssertEqual(lyricCandidates[0].qqSongId, "97773")
        XCTAssertEqual(lyricCandidates[0].album, "叶惠美")
        XCTAssertEqual(lyricCandidates[1].id, "002Zkt5S2z8egx")
        XCTAssertEqual(lyricCandidates[1].qqSongId, "102065756")
    }

    @MainActor
    func testLastPlayedTrackRestoredOnLaunchAndNoDemoTrackWhenEmpty() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let defaults = UserDefaults(suiteName: "glow.restore.\(UUID().uuidString)")!
        let emptyLibrary = LibraryStore(storageDirectory: dir)
        let emptyPlayer = PlayerStore(library: emptyLibrary, defaults: defaults)
        XCTAssertNil(emptyPlayer.currentTrack, "无历史播放记录时冷启动不应展示内置验收演示曲")
        XCTAssertFalse(emptyPlayer.isPlaying)

        let recentTrack = TrackItem(
            id: "qq:0039MnYb0qxYhV",
            rawId: "0039MnYb0qxYhV",
            backend: "qq",
            title: "晴天",
            artist: "周杰伦",
            album: "叶惠美",
            durationSec: 269,
            artworkUrl: "https://y.gtimg.cn/music/photo_new/T002R500x500M000000MkMni19ClKG.jpg"
        )
        emptyLibrary.recordRecent(recentTrack)

        let restoredPlayer = PlayerStore(library: emptyLibrary, defaults: defaults)
        XCTAssertEqual(restoredPlayer.currentTrack?.canonicalKey, recentTrack.canonicalKey, "冷启动底部液态玻璃应自动停留在最近一次听的歌")
        XCTAssertFalse(restoredPlayer.isPlaying)
        XCTAssertTrue(restoredPlayer.isCurrentTrackPendingLoad)
    }

    func testKugouPlaylistsRanksAndPlaylistSongParsing() {
        let homePlaylists = NativeKugouService.parseHomePlaylistsPayload([
            "plist": [
                "list": [
                    "info": [[
                        "specialid": 8268942,
                        "specialname": "2026伤感情歌大全",
                        "playcount": 144783129,
                        "songcount": 418,
                        "imgurl": "http://imgessl.kugou.com/soft/collection/{size}/20250116/test.jpg",
                        "intro": "精选情歌",
                    ]],
                ],
            ],
        ])
        XCTAssertEqual(homePlaylists.count, 1)
        XCTAssertEqual(homePlaylists[0].id, "8268942")
        XCTAssertEqual(homePlaylists[0].kind, "kg-playlist")
        XCTAssertEqual(homePlaylists[0].backend, "kugou")
        XCTAssertEqual(homePlaylists[0].artworkUrl, "https://imgessl.kugou.com/soft/collection/480/20250116/test.jpg")

        let searchPlaylists = NativeKugouService.parseSearchPlaylistsPayload([
            "data": [
                "lists": [[
                    "specialid": 6025092,
                    "specialname": "<em>晴天</em>经典歌单",
                    "nickname": "听歌达人",
                    "song_count": 88,
                    "img": "http://c1.kgimg.com/custom/150/20250815/cover.jpg",
                ]],
            ],
        ])
        XCTAssertEqual(searchPlaylists.count, 1)
        XCTAssertEqual(searchPlaylists[0].title, "晴天经典歌单")
        XCTAssertEqual(searchPlaylists[0].subtitle, "by 听歌达人")
        XCTAssertEqual(searchPlaylists[0].artworkUrl, "https://c1.kgimg.com/custom/400/20250815/cover.jpg")

        let ranks = NativeKugouService.parseRankListPayload([
            "data": [
                "info": [[
                    "rankid": 8888,
                    "rankname": "TOP500",
                    "update_frequency": "每天",
                    "imgurl": "http://imge.kugou.com/mcommon/{size}/20241219/top500.png",
                ]],
            ],
        ])
        XCTAssertEqual(ranks.count, 1)
        XCTAssertEqual(ranks[0].id, "8888")
        XCTAssertEqual(ranks[0].kind, "kg-toplist")
        XCTAssertEqual(ranks[0].title, "酷狗 TOP500")
        XCTAssertEqual(ranks[0].artworkUrl, "https://imge.kugou.com/mcommon/480/20241219/top500.png")

        let song = NativeKugouService.parseSong([
            "hash": "471493CD2ABE54BFFB6E7DE039E44E4D",
            "320hash": "865FC8D64AA81AFB864533E1B1F502C0",
            "sqhash": "2F1D94B84B28EA09B00E1C7A5099BE16",
            "filename": "格雷西西西 - 我们没熬到冬天",
            "album_id": "216206025",
            "album_audio_id": 990965829,
            "duration": 242,
            "privilege": 8,
            "trans_param": ["union_cover": "http://imge.kugou.com/stdmusic/{size}/20261124/cover.jpg"],
        ])
        XCTAssertNotNil(song)
        XCTAssertEqual(song?.title, "我们没熬到冬天")
        XCTAssertEqual(song?.artist, "格雷西西西")
        XCTAssertEqual(song?.kugouHqHash, "865fc8d64aa81afb864533e1b1f502c0")
        XCTAssertEqual(song?.kugouSqHash, "2f1d94b84b28ea09b00e1c7a5099be16")
        XCTAssertEqual(song?.kugouAlbumAudioId, "990965829")
        XCTAssertEqual(song?.artworkUrl, "https://imge.kugou.com/stdmusic/480/20261124/cover.jpg")
    }

    func testLyricWrapDuetWidthPushOutAndAtomicEffectGrouping() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let renderer = try MetalLyricRenderer(device: device, colorPixelFormat: .bgra8Unorm)
        var config = EngineConfigModel.default
        config.zhTriggerMode = .phrase

        func makeZhLine(id: String, text: String, durations: [Double], rightAligned: Bool? = nil) -> MetalLyricLine {
            var syls: [MetalLyricSyllable] = []
            var t = 0.0
            for ch in text {
                if ch == " " {
                    if let last = syls.last { last.hasTrailingSpace = true }
                    continue
                }
                let d = syls.count < durations.count ? durations[syls.count] : 0.2
                syls.append(MetalLyricSyllable(
                    id: "\(id)-s\(syls.count)",
                    text: String(ch),
                    startTime: t,
                    endTime: t + d,
                    lang: .zh,
                    hasTrailingSpace: false
                ))
                t += d
            }
            return MetalLyricLine(
                id: id,
                index: 0,
                startTime: 0,
                endTime: t,
                role: .lead,
                alignmentRight: rightAligned,
                syllables: syls
            )
        }

        // 1. 402pt 竖屏（maxLineWidth = 338pt）：手动标记「而我在等你」时整体换行，不再出现「而我在等 / 你」
        let mobileLayout = MetalStageLayout(
            contentLeftPx: 0,
            contentWidthPx: 402,
            showTranslation: false,
            mobileTypography: true,
            widescreen: false
        )
        _ = renderer.resize(cssWidth: 402, cssHeight: 874, drawableWidth: 804, drawableHeight: 1748, config: config)
        _ = renderer.setStageLayout(mobileLayout, config: config)

        let qhcLine = makeZhLine(id: "qhc", text: "天青色等烟雨 而我在等你", durations: Array(repeating: 0.2, count: 11))
        renderer.setLines([qhcLine], config: config, manualGlowGlyphs: [:], manualGlowVersion: 1)
        let rowsPlain = renderer.debugRowTexts(at: 0)
        XCTAssertEqual(rowsPlain.count, 2)
        XCTAssertNotEqual(rowsPlain.last, "你", "开启 .pushOut 后不应出现单字孤行")

        // 实时添加手动高光「而我在等你」并通过 syncLongNoteConfig 触发重排
        var manual: [ObjectIdentifier: MetalManualGlowMarkState] = [:]
        for syl in qhcLine.syllables.dropFirst(6) {
            manual[ObjectIdentifier(syl)] = .all
        }
        let didRelayout = renderer.syncLongNoteConfig(config, manualGlowGlyphs: manual, manualGlowVersion: 2)
        XCTAssertTrue(didRelayout)
        XCTAssertEqual(renderer.debugRowTexts(at: 0), ["天青色等烟雨", "而我在等你"], "手动特效片段应整体换行，不跨行拆断")

        // 2. 自然触发长音特效「而我在等你」同样整体换行（5字 4.0s >= 3.60s 门槛）
        var unitConfig = config
        unitConfig.zhTriggerMode = .unit
        let autoLine = makeZhLine(
            id: "qhc-auto",
            text: "天青色等烟雨 而我在等你",
            durations: [0.2, 0.2, 0.2, 0.2, 0.2, 0.2, 0.8, 0.8, 0.8, 0.8, 0.8]
        )
        renderer.setLines([autoLine], config: unitConfig, manualGlowGlyphs: [:], manualGlowVersion: 3)
        XCTAssertEqual(renderer.debugRowTexts(at: 0), ["天青色等烟雨", "而我在等你"], "自然触发特效片段同样应整体换行")

        // 3. 整行手动特效超过单行宽度时仍正常折行且不溢出
        var fullLineManual: [ObjectIdentifier: MetalManualGlowMarkState] = [:]
        for syl in qhcLine.syllables { fullLineManual[ObjectIdentifier(syl)] = .all }
        renderer.setLines([qhcLine], config: config, manualGlowGlyphs: fullLineManual, manualGlowVersion: 4)
        XCTAssertEqual(renderer.debugRowTexts(at: 0).count, 2)
        XCTAssertTrue(renderer.debugRowWidths(at: 0).allSatisfy { $0 <= 338.5 })

        // 4. 多人对唱（存在右对齐主唱行）时主唱行自动套用 0.85 行宽系数
        let soloLine = makeZhLine(id: "solo", text: "有没有谁救救我救救我", durations: Array(repeating: 0.2, count: 10), rightAligned: false)
        renderer.setLines([soloLine], config: config, manualGlowGlyphs: [:], manualGlowVersion: 5)
        let soloRowCount = renderer.debugRowTexts(at: 0).count

        let duetLeft = makeZhLine(id: "duet-l", text: "有没有谁救救我救救我", durations: Array(repeating: 0.2, count: 10), rightAligned: false)
        let duetRight = makeZhLine(id: "duet-r", text: "救救我", durations: [0.2, 0.2, 0.2], rightAligned: true)
        renderer.setLines([duetLeft, duetRight], config: config, manualGlowGlyphs: [:], manualGlowVersion: 6)
        let duetWidths = renderer.debugRowWidths(at: 0)
        XCTAssertGreaterThanOrEqual(renderer.debugRowTexts(at: 0).count, soloRowCount)
        XCTAssertTrue(duetWidths.allSatisfy { $0 <= 338.0 * 0.85 + 1.0 }, "对唱歌曲主唱行宽应受 0.85 系数约束")
    }

    func testPlaybackProgressAnchorSmoothnessAndJitterRejection() {
        // 1. 模拟系统 Apple Music 0.75s 轮询伴随 ±90ms XPC 抖动：单调锚点应完全吸收小抖动，保证严格 1.000s/秒
        var anchor = PlaybackProgressAnchor.zero.reconciled(
            reportedPos: 10.0,
            durationSec: 238.4,
            isAdvancing: true,
            hostNow: 100.0,
            discontinuity: true
        )
        let polls: [(host: Double, reported: Double)] = [
            (100.75, 10.68), // -70ms XPC 抖动
            (101.50, 11.59), // +90ms XPC 抖动
            (102.25, 12.17), // -80ms XPC 抖动
            (103.00, 13.06), // +60ms XPC 抖动
        ]
        for poll in polls {
            anchor = anchor.reconciled(
                reportedPos: poll.reported,
                durationSec: 238.4,
                isAdvancing: true,
                hostNow: poll.host,
                discontinuity: false
            )
        }
        // 小抖动内不重置原单调锚点，任意时刻推算值严格等于真实流逝秒数
        XCTAssertEqual(anchor.interpolatedTime(at: 103.50), 13.50, accuracy: 1e-6)
        XCTAssertEqual(anchor.interpolatedTime(at: 104.00), 14.00, accuracy: 1e-6)

        // 2. 中等负向漂移（-0.25s）刚跨过整秒边界时绝不允许显示秒数向后倒跳（14 -> 13）
        let nudged = anchor.reconciled(
            reportedPos: 13.80,
            durationSec: 238.4,
            isAdvancing: true,
            hostNow: 104.05,
            discontinuity: false
        )
        XCTAssertGreaterThanOrEqual(nudged.interpolatedTime(at: 104.05), 14.0, "连续播放下轻微负漂移不得回跳上一整秒")

        // 3. 外部大幅拖动（>0.65s）立即硬对齐，暂停时立即冻结
        let jumped = nudged.reconciled(
            reportedPos: 45.2,
            durationSec: 238.4,
            isAdvancing: true,
            hostNow: 104.50,
            discontinuity: false
        )
        XCTAssertEqual(jumped.interpolatedTime(at: 104.50), 45.2, accuracy: 1e-6)
        let paused = jumped.reconciled(
            reportedPos: 45.7,
            durationSec: 238.4,
            isAdvancing: false,
            hostNow: 105.00,
            discontinuity: false
        )
        XCTAssertEqual(paused.interpolatedTime(at: 112.00), 45.7, accuracy: 1e-6)

        // 4. 非整数总时长（238.4s）下，已播与剩余秒数始终同帧翻转且之和恒等于总整秒数 238
        for t in [10.0, 10.2, 10.6, 10.95, 11.0, 237.9, 238.4] {
            let parts = PlaybackProgressAnchor.displayTimeComponents(positionSec: t, durationSec: 238.4)
            XCTAssertEqual(parts.elapsedSec + parts.remainingSec, 238, "elapsed+remaining 应在任意毫秒严格恒等于总整秒")
        }
        let early10 = PlaybackProgressAnchor.displayTimeComponents(positionSec: 10.2, durationSec: 238.4)
        let late10 = PlaybackProgressAnchor.displayTimeComponents(positionSec: 10.8, durationSec: 238.4)
        XCTAssertEqual(early10.elapsedSec, late10.elapsedSec)
        XCTAssertEqual(early10.remainingSec, late10.remainingSec, "同一秒内剩余时间不应提前错拍翻秒")
    }

    func testAudioSpectrumBeatExtractorIsolatesKickAndRejectsVocals() {
        func makeSineBuffer(
            sampleRate: Double,
            durationSec: Double,
            components: [(freq: Double, amp: Float)],
            rampMs: Double = 0
        ) -> [Float] {
            let count = max(1, Int(round(sampleRate * durationSec)))
            let rampSamples = max(0, Int(round(sampleRate * rampMs * 0.001)))
            var out = [Float](repeating: 0, count: count)
            for i in 0..<count {
                let t = Double(i) / sampleRate
                var s: Float = 0
                for c in components {
                    s += c.amp * Float(sin(2.0 * Double.pi * c.freq * t))
                }
                if rampSamples > 0 && i < rampSamples {
                    s *= Float(i) / Float(rampSamples)
                }
                out[i] = s
            }
            return out
        }

        // 同时验证 44.1kHz / 48kHz 标准无损与 96kHz Hi-Res FLAC 采样率下的真三频段分频（20–300Hz / 300–3500Hz / 3500–24000Hz）
        for sr in [44100.0, 48000.0, 96000.0] {
            // 1. 纯中频人声/旋律（650Hz + 1400Hz）：命中 Mid 频段，Bass 与 Hi 保持低串扰
            let midExtractor = AudioSpectrumBeatExtractor(sampleRate: sr)
            let midVocal = makeSineBuffer(
                sampleRate: sr,
                durationSec: 0.12,
                components: [(650.0, 0.20), (1400.0, 0.16)],
                rampMs: 3.0
            )
            let midBands = midExtractor.processMonoArray(midVocal)
            XCTAssertGreaterThan(midBands.mid, 0.50, "中频人声应在 300–3500Hz 清晰呈现 (sr=\(sr))")
            XCTAssertLessThan(midBands.bass, 0.08, "纯中频段不应显著串入 20–300Hz 低频 (sr=\(sr))")
            XCTAssertLessThan(midBands.hi, 0.12, "纯中频段不应显著串入高频 (sr=\(sr))")

            // 2. 低频段（65Hz 底鼓 + 120Hz 贝斯/低音钢琴）：在 20–300Hz 清晰响应
            let bassExtractor = AudioSpectrumBeatExtractor(sampleRate: sr)
            let lowBass = makeSineBuffer(
                sampleRate: sr,
                durationSec: 0.12,
                components: [(65.0, 0.28), (120.0, 0.16)],
                rampMs: 3.0
            )
            let bassBands = bassExtractor.processMonoArray(lowBass)
            XCTAssertGreaterThan(bassBands.bass, 0.55, "20–300Hz 低频底鼓与贝斯线应清晰触发 (sr=\(sr))")
            XCTAssertLessThan(bassBands.hi, 0.05, "低频信号不应串入高频带 (sr=\(sr))")

            // 3. 高频镲片/空气感（6500Hz + 11000Hz）：命中 Hi 频段驱动饱和度呼吸
            let hiExtractor = AudioSpectrumBeatExtractor(sampleRate: sr)
            let cymbal = makeSineBuffer(
                sampleRate: sr,
                durationSec: 0.12,
                components: [(6500.0, 0.12), (11000.0, 0.10)],
                rampMs: 3.0
            )
            let hiBands = hiExtractor.processMonoArray(cymbal)
            XCTAssertGreaterThan(hiBands.hi, 0.55, "3500–24000Hz 高频镲片应在 Hi 通道清晰呈现 (sr=\(sr))")
            XCTAssertLessThan(hiBands.bass, 0.05, "高频信号不应串入低频带 (sr=\(sr))")

            // 4. 切回静默后三频段快速归零
            let silence = [Float](repeating: 0, count: Int(sr * 0.12))
            let tailBands = bassExtractor.processMonoArray(silence)
            XCTAssertLessThan(tailBands.bass, 0.08, "静默后 4 帧滑窗应快速衰减回落 (sr=\(sr))")
        }
    }

    func testAppleMusicFallbackPulseHasClearKickContrastAndTempoEstimation() {
        // 1. 1 秒内必须存在清晰的底鼓起峰与拍间暗谷对比（彻底告别原先 5.15s 几乎静止的慢正弦）
        var minBass: Float = 1.0
        var maxBass: Float = 0.0
        for step in 0..<100 {
            let t = Double(step) * 0.01 // 0.00s .. 0.99s
            let b = AudioBeatAnalyzer.computeAppleFallbackLFO(timeSec: t, bpm: 108.0, sectionEnergy: 1.0)
            minBass = min(minBass, b.bass)
            maxBass = max(maxBass, b.bass)
        }
        XCTAssertGreaterThan(maxBass, 0.55, "联动兜底底鼓峰值应清晰可见")
        XCTAssertLessThan(minBass, 0.15, "拍间应有足够暗谷留出律动起伏对比")
        XCTAssertGreaterThan(maxBass / max(0.01, minBass), 4.0)

        // 2. 曲速折叠：超快曲目自动折半防晃眼
        XCTAssertEqual(AudioBeatAnalyzer.normalizedVisualBPM(172.0), 86.0, accuracy: 1e-6)
        XCTAssertEqual(AudioBeatAnalyzer.normalizedVisualBPM(52.0), 104.0, accuracy: 1e-6)

        // 3. 歌词估算曲速：慢抒情 vs 快节奏
        func makeLines(sylPerLine: Int, lineDur: Double, gap: Double) -> [MetalLyricLine] {
            var res: [MetalLyricLine] = []
            var cursor = 1.0
            for idx in 0..<6 {
                var syls: [MetalLyricSyllable] = []
                let step = lineDur / Double(sylPerLine)
                for s in 0..<sylPerLine {
                    syls.append(MetalLyricSyllable(
                        id: "s-\(idx)-\(s)",
                        text: "字",
                        startTime: cursor + Double(s) * step,
                        endTime: cursor + Double(s + 1) * step,
                        lang: .zh,
                        hasTrailingSpace: false
                    ))
                }
                res.append(MetalLyricLine(
                    id: "l-\(idx)",
                    index: idx,
                    startTime: cursor,
                    endTime: cursor + lineDur,
                    role: .lead,
                    alignmentRight: false,
                    translation: nil,
                    syllables: syls
                ))
                cursor += lineDur + gap
            }
            return res
        }
        let slowBPM = AudioBeatAnalyzer.estimateBPMFromLyrics(makeLines(sylPerLine: 6, lineDur: 4.0, gap: 1.0))
        let fastBPM = AudioBeatAnalyzer.estimateBPMFromLyrics(makeLines(sylPerLine: 14, lineDur: 2.8, gap: 0.4))
        XCTAssertLessThan(slowBPM, 92.0)
        XCTAssertGreaterThan(fastBPM, 112.0)
    }

    func testArtworkCacheUpgradesLowResAndBlocksDowngrade() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-art-upgrade-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        // 构造 1200x1200 高清封面文件
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        let bigImg = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 1200), format: fmt).image { ctx in
            UIColor.systemOrange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 1200, height: 1200))
        }
        let bigUrl = tempDir.appendingPathComponent("cover-hd.jpg")
        try XCTUnwrap(bigImg.jpegData(compressionQuality: 0.9)).write(to: bigUrl, options: .atomic)

        let cache = ArtworkCacheActor(cacheDirectory: tempDir)

        // 1. 列表先以 320px 加载缩略图
        let thumb = await cache.loadArtwork(urlString: bigUrl.absoluteString, bridgeBaseURL: "", maxPixelSize: 320)
        let thumbPx = ArtworkCacheActor.imagePixelMaxSide(of: try XCTUnwrap(thumb.image))
        XCTAssertLessThanOrEqual(thumbPx, 322)

        // 2. 进入全屏播放器以 640px 请求同一 URL：必须升级为高清大图，绝不能直接返回 320px 模糊缓存
        let hd = await cache.loadArtwork(urlString: bigUrl.absoluteString, bridgeBaseURL: "", maxPixelSize: 640)
        let hdPx = ArtworkCacheActor.imagePixelMaxSide(of: try XCTUnwrap(hd.image))
        XCTAssertGreaterThanOrEqual(hdPx, 600, "播放页请求高清封面时必须升级替换列表 320px 缓存")

        // 3. 回到列表再次以 320px 请求：禁止用小图覆盖已缓存的高清大图
        _ = await cache.loadArtwork(urlString: bigUrl.absoluteString, bridgeBaseURL: "", maxPixelSize: 320)
        let cachedAfterListOpt = await cache.cachedImage(for: bigUrl.absoluteString, minPixelSize: 640)
        let cachedAfterList = try XCTUnwrap(cachedAfterListOpt)
        XCTAssertGreaterThanOrEqual(ArtworkCacheActor.imagePixelMaxSide(of: cachedAfterList), 600, "列表小图不得降级覆盖已有高清缓存")

        // 4. 原图本身仅 200x200 时应标记为原图满分辨率，后续请求 640px 可直接命中缓存
        let smallImg = UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200), format: fmt).image { ctx in
            UIColor.systemCyan.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
        }
        let smallUrl = tempDir.appendingPathComponent("cover-small.jpg")
        try XCTUnwrap(smallImg.jpegData(compressionQuality: 0.9)).write(to: smallUrl, options: .atomic)
        _ = await cache.loadArtwork(urlString: smallUrl.absoluteString, bridgeBaseURL: "", maxPixelSize: 320)
        let smallHit = await cache.cachedImage(for: smallUrl.absoluteString, minPixelSize: 640)
        XCTAssertNotNil(smallHit, "本身小于阈值的原图应视为满分辨率命中缓存")
    }

    func testLyricClockOffsetDoesNotShiftRawAudioBeatClock() {
        var fakeNow = 100.0
        let clock = MetalPlaybackClock(nowProvider: { fakeNow })
        clock.loadExternal(durationSec: 200.0, initialPositionSec: 12.0, isPlaying: true)
        clock.setTimeOffset(0.35)

        fakeNow = 101.0
        let rawSec = clock.getRawTime(nowSec: fakeNow)
        let lyricSec = clock.lyricTime(fromRawSec: rawSec)

        XCTAssertEqual(rawSec, 13.0, accuracy: 1e-6, "纯音频基准时钟不应掺入 +100ms 提前量或用户歌词偏移")
        XCTAssertEqual(lyricSec, 13.0 + MetalPlaybackClock.nativeLyricLeadSec + 0.35, accuracy: 1e-6)
    }

    func testAudioTapRingBufferAlignsPreBufferedKickToAudibleRawTime() {
        let analyzer = AudioBeatAnalyzer()
        let gen = analyzer.debugActiveGeneration()
        let perfNow = 500.0

        // 模拟 AVPlayer MTAudioProcessingTap 提前 300ms 解码：10.00..10.28 静默，10.30 出现清晰底鼓，10.34..10.45 回落
        for step in 0..<46 {
            let mt = 10.00 + Double(step) * 0.01
            let bass: Float = (step >= 30 && step <= 33) ? 0.90 : 0.0
            analyzer.pushTimedLiveFrame(
                generation: gen,
                mediaTimeSec: mt,
                bass: bass,
                mid: 0.2,
                hi: 0.1,
                nowSec: perfNow
            )
        }

        // 1. 当前听觉时刻仅 10.05s（距底鼓还有 250ms）：绝不能提前抢闪
        var earlyPeak: Float = 0
        for step in 0..<8 {
            let b = analyzer.sampleFrame(
                dtSec: 1.0 / 60.0,
                timeSec: 10.0 + Double(step) * 0.01,
                playbackTimeSec: 10.00 + Double(step) * 0.01,
                isPlaying: true,
                nowPerfSec: perfNow + 0.05
            )
            earlyPeak = max(earlyPeak, b.bass)
        }
        XCTAssertLessThan(earlyPeak, 0.05, "提前 250ms 预缓冲的底鼓不得提前抢拍闪动")

        // 2. 当听觉时刻推进到 10.28..10.33s（底鼓真实入耳瞬间）：精准亮起
        var onBeatPeak: Float = 0
        for step in 0..<6 {
            let b = analyzer.sampleFrame(
                dtSec: 1.0 / 60.0,
                timeSec: 10.28 + Double(step) * 0.01,
                playbackTimeSec: 10.28 + Double(step) * 0.01,
                isPlaying: true,
                nowPerfSec: perfNow + 0.30
            )
            onBeatPeak = max(onBeatPeak, b.bass)
        }
        XCTAssertGreaterThan(onBeatPeak, 0.45, "当 rawAudioSec 抵达底鼓媒体时刻时应精准踩点亮起")
    }

    func testLowMaleVoiceE2G2A2AndSustainedBassSuppression() {
        // 验证 MediaCoreUI 同款分频段非对称峰值衰减（Bass /50 快于 Mid /100 快于 Hi /1000）与 Perlin 五次 smootherstep 曲线
        XCTAssertEqual(AudioBeatAnalyzer.quinticSmootherstep(0.0), 0.0, accuracy: 1e-6)
        XCTAssertEqual(AudioBeatAnalyzer.quinticSmootherstep(0.5), 0.5, accuracy: 1e-6)
        XCTAssertEqual(AudioBeatAnalyzer.quinticSmootherstep(1.0), 1.0, accuracy: 1e-6)
        XCTAssertLessThan(AudioBeatAnalyzer.quinticSmootherstep(0.15), 0.03, "极低底噪区应被五次曲线柔和压净")

        let analyzer = AudioBeatAnalyzer()
        let gen = analyzer.debugActiveGeneration()
        let perfNow = 800.0
        // 0.00..0.05s 三频段同时打到 0.90 峰值，0.06..1.20s 回落为 0
        for step in 0..<120 {
            let mt = Double(step) * 0.01
            let v: Float = step <= 5 ? 0.90 : 0.0
            analyzer.pushTimedLiveFrame(
                generation: gen,
                mediaTimeSec: mt,
                bass: v,
                mid: v,
                hi: v,
                nowSec: perfNow
            )
        }

        // 先驱动至峰值，再推进 30 帧（0.50s @ 60Hz）观察三频段衰减速率层级
        var latest = AudioBeatAnalyzer.Bands.zero
        for frame in 0..<36 {
            let t = Double(frame) * (1.0 / 60.0)
            latest = analyzer.sampleFrame(
                dtSec: 1.0 / 60.0,
                timeSec: t,
                playbackTimeSec: t,
                isPlaying: true,
                nowPerfSec: perfNow + 0.1
            )
        }
        XCTAssertTrue(latest.isLive)
        XCTAssertLessThan(latest.bass, latest.mid, "Bass (/50) 衰减应快于 Mid (/100)")
        XCTAssertLessThan(latest.mid, latest.hi, "Mid (/100) 衰减应快于 Hi (/1000)")
        XCTAssertGreaterThan(latest.hi, 0.85, "Hi (/1000) 应在 0.5s 后仍保持缓慢漂浮余韵")
    }

    func testSungLyricsStayLiftedAfterLineEndsAndResetOnSeekBack() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let renderer = try MetalLyricRenderer(device: device, colorPixelFormat: .bgra8Unorm)
        let config = EngineConfigModel.default
        let layout = MetalStageLayout(
            contentLeftPx: 0,
            contentWidthPx: 402,
            showTranslation: false,
            mobileTypography: true,
            widescreen: false
        )
        _ = renderer.resize(cssWidth: 402, cssHeight: 874, drawableWidth: 804, drawableHeight: 1748, config: config)
        _ = renderer.setStageLayout(layout, config: config)

        let line0 = MetalLyricLine(
            id: "l0",
            index: 0,
            startTime: 1.0,
            endTime: 3.0,
            role: .lead,
            alignmentRight: false,
            syllables: [
                MetalLyricSyllable(id: "s0", text: "微", startTime: 1.0, endTime: 1.5, lang: .zh, hasTrailingSpace: false),
                MetalLyricSyllable(id: "s1", text: "光", startTime: 1.5, endTime: 2.0, lang: .zh, hasTrailingSpace: false),
                MetalLyricSyllable(id: "s2", text: "靠", startTime: 2.0, endTime: 2.5, lang: .zh, hasTrailingSpace: false),
                MetalLyricSyllable(id: "s3", text: "近", startTime: 2.5, endTime: 3.0, lang: .zh, hasTrailingSpace: false),
            ]
        )
        let line1 = MetalLyricLine(
            id: "l1",
            index: 1,
            startTime: 3.2,
            endTime: 6.0,
            role: .lead,
            alignmentRight: false,
            syllables: [
                MetalLyricSyllable(id: "s4", text: "下", startTime: 3.2, endTime: 4.0, lang: .zh, hasTrailingSpace: false),
                MetalLyricSyllable(id: "s5", text: "一", startTime: 4.0, endTime: 5.0, lang: .zh, hasTrailingSpace: false),
                MetalLyricSyllable(id: "s6", text: "句", startTime: 5.0, endTime: 6.0, lang: .zh, hasTrailingSpace: false),
            ]
        )
        renderer.setLines([line0, line1], config: config, manualGlowGlyphs: [:], manualGlowVersion: 1)

        // 1. 开唱前（0.5s）：所有字处于基线 0pt
        let beforeLifts = renderer.debugStepAndSampleOrdinaryLiftY(at: 0, nowSec: 0.5, dtSec: 1.0 / 60.0)
        XCTAssertTrue(beforeLifts.allSatisfy { abs($0) < 1e-4 })

        // 2. 整句唱完并继续播放 2.5 秒（nowSec = 5.5s，已切换到下一句）：已唱完的第一句所有字必须保持抬起位（-2.0pt），绝不回落
        var lifts: [Double] = []
        var t = 1.0
        while t <= 5.5 {
            lifts = renderer.debugStepAndSampleOrdinaryLiftY(at: 0, nowSec: t, dtSec: 1.0 / 60.0)
            t += 1.0 / 60.0
        }
        XCTAssertEqual(lifts.count, 4)
        for liftY in lifts {
            XCTAssertEqual(liftY, -MetalWordSpring.settledLiftPx, accuracy: 0.02, "整行唱完后已唱字应保持抬起不回落")
        }

        // 3. 进度条回退到开唱前（0.2s）：平滑回落至 0pt
        var seekBackLifts: [Double] = []
        for _ in 0..<240 {
            seekBackLifts = renderer.debugStepAndSampleOrdinaryLiftY(at: 0, nowSec: 0.2, dtSec: 1.0 / 60.0)
        }
        XCTAssertTrue(seekBackLifts.allSatisfy { abs($0) < 0.02 }, "回退至开唱前应自然回落至基线 0pt")
    }

    @MainActor
    func testPerTrackLyricSourcePrefIsIsolatedAndDefaultsToAuto() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("glow-pertrack-src-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteName = "glow.pertrack.src.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        // 模拟老版本升级：旧版全局 localLyricSourceKey 曾被切到 qq
        defaults.set(LyricSourcePref.qq.rawValue, forKey: "glowmusic.localLyricSource.v1")

        let lib = LibraryStore(storageDirectory: dir)
        let store = PlayerStore(library: lib, defaults: defaults)
        XCTAssertEqual(store.bridgeSettings.lyricSourcePref, .auto, "升级到单曲独立词源后默认全局词源应归位为自动最优")

        let trackA = TrackItem(id: "ne:1001", rawId: "1001", backend: "netease", title: "晴天", artist: "周杰伦", album: "叶惠美", durationSec: 269, artworkUrl: "")
        let trackB = TrackItem(id: "ne:1002", rawId: "1002", backend: "netease", title: "七里香", artist: "周杰伦", album: "七里香", durationSec: 299, artworkUrl: "")

        store.setLyricSourcePref(.qq, for: trackA)
        XCTAssertEqual(store.lyricSourcePref(for: trackA), .qq, "歌曲 A 单独切到 QQ 音乐 QRC 应生效")
        XCTAssertEqual(store.lyricSourcePref(for: trackB), .auto, "换到歌曲 B 时必须保持自动最优，不受歌曲 A 影响")
        XCTAssertEqual(store.bridgeSettings.lyricSourcePref, .auto, "单曲切词源不得污染全局默认词源")

        // 重新初始化后单曲词源记忆仍保留，其他歌曲依旧自动最优
        let reloaded = PlayerStore(library: lib, defaults: defaults)
        XCTAssertEqual(reloaded.lyricSourcePref(for: trackA), .qq)
        XCTAssertEqual(reloaded.lyricSourcePref(for: trackB), .auto)
    }

    func testGlyphAtlasIntegerIndexBindingMatchesLyricsAndTranslations() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let renderer = try MetalLyricRenderer(device: device, colorPixelFormat: .bgra8Unorm)
        let config = EngineConfigModel.default
        let layout = MetalStageLayout(
            contentLeftPx: 0,
            contentWidthPx: 402,
            showTranslation: true,
            mobileTypography: true,
            widescreen: false
        )
        _ = renderer.resize(cssWidth: 402, cssHeight: 874, drawableWidth: 804, drawableHeight: 1748, config: config)
        _ = renderer.setStageLayout(layout, config: config)

        let line = MetalLyricLine(
            id: "l-idx",
            index: 0,
            startTime: 0,
            endTime: 4,
            role: .lead,
            alignmentRight: false,
            translation: "你好世界测试翻译",
            syllables: [
                MetalLyricSyllable(id: "s0", text: "Hello", startTime: 0, endTime: 2, lang: .en, hasTrailingSpace: true),
                MetalLyricSyllable(id: "s1", text: "World", startTime: 2, endTime: 4, lang: .en, hasTrailingSpace: false),
            ]
        )
        renderer.setLines([line], config: config, manualGlowGlyphs: [:], manualGlowVersion: 1)

        let check1 = renderer.debugVerifyBoundGlyphIndices()
        XCTAssertEqual(check1.boundMain, 10)
        XCTAssertEqual(check1.boundTrans, 8)
        XCTAssertEqual(check1.mismatched, 0, "正文与译文字形整数下标必须 100% 精准绑定")
        XCTAssertTrue(check1.hasSpecials, "间奏点与滚动条特殊字形下标必须已绑定")

        // 视口尺寸变化触发字号与图集重建后，所有字形索引必须自动重绑且零失配
        let wideLayout = MetalStageLayout(
            contentLeftPx: 0,
            contentWidthPx: 820,
            showTranslation: true,
            mobileTypography: false,
            widescreen: true
        )
        _ = renderer.resize(cssWidth: 820, cssHeight: 1100, drawableWidth: 1640, drawableHeight: 2200, config: config)
        _ = renderer.setStageLayout(wideLayout, config: config)

        let check2 = renderer.debugVerifyBoundGlyphIndices()
        XCTAssertEqual(check2.boundMain, 10)
        XCTAssertEqual(check2.boundTrans, 8)
        XCTAssertEqual(check2.mismatched, 0, "图集重建后整数索引必须自动重绑")
        XCTAssertTrue(check2.hasSpecials)
    }

    func testF39TtmlStructuralValidationRejectsHtmlAndMalformedXml() {
        // 1. 拒绝 HTML 报错页、截断残缺 XML、错误根标签、XHTML 命名空间与空/纯音乐内容
        XCTAssertFalse(NativeLyricsService.validateTtmlCandidate("<!DOCTYPE html><html><body><p>404 Not Found</p></body></html>"))
        XCTAssertFalse(NativeLyricsService.validateTtmlCandidate("<tt><body><div><p begin=\"0s\" end=\"2s\">截断未闭合"))
        XCTAssertFalse(NativeLyricsService.validateTtmlCandidate("<svg><body><p>Not TTML</p></body></svg>"))
        XCTAssertFalse(NativeLyricsService.validateTtmlCandidate("<tt xmlns=\"http://www.w3.org/1999/xhtml\"><body><p>Wrong NS</p></body></tt>"))
        XCTAssertFalse(NativeLyricsService.validateTtmlCandidate("<tt><body><div><p begin=\"0s\" end=\"2s\">   </p></div></body></tt>"))
        XCTAssertFalse(NativeLyricsService.validateTtmlCandidate(""))

        // 2. 放行标准 TTML、带命名空间前缀 TTML 与合法行级 TTML
        let validStandard = """
        <?xml version="1.0" encoding="UTF-8"?>
        <tt xmlns="http://www.w3.org/ns/ttml"><body><div>
          <p begin="00:01.000" end="00:04.000"><span begin="00:01.000" end="00:02.500">微光</span><span begin="00:02.500" end="00:04.000">靠近</span></p>
        </div></body></tt>
        """
        XCTAssertTrue(NativeLyricsService.validateTtmlCandidate(validStandard))

        let validPrefixed = """
        <t:tt xmlns:t="http://www.w3.org/ns/ttml"><t:body><t:div>
          <t:p begin="0s" end="3s">行级正常歌词</t:p>
        </t:div></t:body></t:tt>
        """
        XCTAssertTrue(NativeLyricsService.validateTtmlCandidate(validPrefixed))
    }

    func testF24GlyphAtlasFallbackScalingAndAtomicSwap() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        // 在受限 512x512 纹理上限下塞入 120 个大号不重复汉字，验证自动降倍率/保底装箱且保留特殊图元不崩溃
        var requests: [MetalGlyphRequest] = []
        for code in 0x4E00..<(0x4E00 + 120) {
            if let scalar = UnicodeScalar(code) {
                requests.append(MetalGlyphRequest(char: String(scalar), fontSize: 36, fontWeight: 700))
            }
        }
        let snapshot = try XCTUnwrap(
            MetalGlyphAtlas.bakeSnapshot(
                device: device,
                requests: requests,
                mobileTypography: true,
                maxTexSize: 512
            )
        )
        XCTAssertLessThanOrEqual(snapshot.atlasScale, 1.0, "受限纹理下应自动降倍率或保底装箱")
        XCTAssertGreaterThanOrEqual(snapshot.dotGlyphIndex, 0, "特殊图元 __DOT__ 必须优先保留")
        XCTAssertGreaterThanOrEqual(snapshot.pillGlyphIndex, 0, "特殊图元 __PILL__ 必须优先保留")
        XCTAssertGreaterThan(snapshot.glyphTable.count, 10)
    }

    @MainActor
    func testAsyncLoadTrackCancelsStaleRapidSwitchAndCommitsLatestPrebakedAtlas() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal device unavailable in test environment")
        }
        let stage = MetalLyricStageController()
        let view = stage.makeOrReuseMTKView()
        stage.updateOptions(pausedVisual: true)
        defer { view.isPaused = true }

        // 快速连切 3 首歌：仅最后一首（track-c）允许最终上屏
        stage.loadTrack(
            id: "track-a",
            durationSec: 60,
            coverDataUrl: nil,
            lyricFormat: .lrc,
            lyricContent: "[00:01]第一首歌\n[00:04]会被快速取消",
            translationLrc: nil,
            manualGlowTrackKey: nil,
            albumPalette: .defaultDarkVelvet
        )
        stage.loadTrack(
            id: "track-b",
            durationSec: 60,
            coverDataUrl: nil,
            lyricFormat: .lrc,
            lyricContent: "[00:01]第二首歌\n[00:04]也会被取消\n[00:07]第三行",
            translationLrc: nil,
            manualGlowTrackKey: nil,
            albumPalette: .defaultDarkVelvet
        )
        stage.loadTrack(
            id: "track-c",
            durationSec: 60,
            coverDataUrl: nil,
            lyricFormat: .lrc,
            lyricContent: "[00:01]最终曲目首句\n[00:04]最终曲目第二句\n[00:07]最终曲目第三句\n[00:10]最终曲目第四句",
            translationLrc: "[00:01]Final Line 1",
            manualGlowTrackKey: nil,
            albumPalette: .defaultDarkVelvet
        )

        await stage.waitForPendingTrackLoad()
        XCTAssertEqual(stage.scroll.states.count, 4, "快速连切后应只提交最新曲目（4 行）的异步排版与预烘焙图集")
    }

    func testPreviewKickOnsetBPMAndCircularPhaseLock() {
        // 1. 构造 118.0 BPM 与 92.0 BPM 的真实底鼓脉冲序列（10ms 帧步长，持续 12 秒），验证梳状自相关精确恢复真实 BPM
        for targetBpm in [92.0, 118.0, 128.0] {
            let periodSec = 60.0 / targetBpm
            let totalFrames = 1200
            var env = [Float](repeating: 0, count: totalFrames)
            for i in 0..<totalFrames {
                let t = Double(i) * 0.010
                let posInBeat = t.truncatingRemainder(dividingBy: periodSec)
                if posInBeat < 0.045 {
                    env[i] = Float(exp(-posInBeat / 0.020))
                }
            }
            let detected = AudioBeatAnalyzer.estimateBPMFromKickOnsets(env, hopSec: 0.010)
            XCTAssertEqual(detected, targetBpm, accuracy: 0.8, "梳状自相关应精准锁定 \(targetBpm) BPM")
        }

        // 2. 多句循环均值锁相：即使首句是弱起半拍（+0.25s），其余主唱乐句集中在 +0.12s 正拍网格时，圆周均值应锚定在 0.12s 附近
        let bpm = 120.0 // period = 0.50s
        let lineStarts = [1.37, 3.12, 5.13, 7.11, 9.12, 11.12, 13.13]
        let anchor = AudioBeatAnalyzer.estimateBeatPhaseAnchor(leadLineStarts: lineStarts, bpm: bpm)
        XCTAssertEqual(anchor, 0.12, accuracy: 0.03, "多句循环均值应跳过首句弱起干扰，锚定至主导重拍网格")
    }

    func testAppleMusicLinkageWithoutLivePCMProducesZeroBeatPulse() {
        let analyzer = AudioBeatAnalyzer()
        analyzer.markLiveAudioInactive()
        analyzer.setTrackMetadata(bpm: 120.0)
        // 无实时 MTAudioProcessingTap PCM（如 Apple Music DRM 联动）时，即使处于播放态也必须严格输出零律动
        for step in 0..<60 {
            let t = Double(step) * (1.0 / 60.0)
            let b = analyzer.sampleFrame(
                dtSec: 1.0 / 60.0,
                timeSec: t,
                playbackTimeSec: t,
                isPlaying: true,
                nowPerfSec: 100.0 + t
            )
            XCTAssertFalse(b.isLive)
            XCTAssertEqual(b.bass, 0, accuracy: 1e-6, "Apple Music 联动不应产生模拟鼓点背景律动")
            XCTAssertEqual(b.mid, 0, accuracy: 1e-6)
            XCTAssertEqual(b.hi, 0, accuracy: 1e-6)
        }
    }

    func testSelectMirrorTargetsPreservesDistinctUrlsOnSameHost() async {
        let clock = MutableTestClock(now: Date(timeIntervalSince1970: 2_000))
        let service = NativeLyricsService(nowProvider: { clock.now })
        let id1 = URL(string: "https://cdn.example/ttml/111111.ttml")!
        let id2 = URL(string: "https://cdn.example/ttml/222222.ttml")!
        let dup1 = URL(string: "https://cdn.example/ttml/111111.ttml")!

        let sel = await service.selectMirrorTargets(from: [id1, id2, dup1])
        XCTAssertEqual(sel.targets, [id1, id2], "同镜像域名下不同候选 appleId 路径必须全部保留，仅去重完全相同 URL")
        XCTAssertNil(sel.probeHost)
    }

    @MainActor
    func testCanReuseSnapshotRejectsMismatchAfterOverflowAndMeasurerOffsetsMatch() throws {
        // 1) 单 CTLine O(N) 字素偏移测量校验（中英混排单调递增且落在总宽内）
        let measurer = MetalTextMeasurer()
        let sample = "天青色等烟雨 Hello"
        let (totalW, offsets) = measurer.measureGraphemeOffsets(sample, fontSize: 34, fontWeight: 700)
        XCTAssertEqual(offsets.count, sample.count)
        XCTAssertGreaterThan(totalW, 100)
        XCTAssertEqual(offsets.first ?? -1, 0, accuracy: 0.5)
        for i in 1..<offsets.count {
            XCTAssertGreaterThanOrEqual(offsets[i], offsets[i - 1] - 0.1)
            XCTAssertLessThanOrEqual(offsets[i], totalW + 0.5)
        }

        // 2) 图集溢出降级快照在字号或新字变更时严禁误复用导致空白歌词
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            return
        }
        let renderer = try MetalLyricRenderer(device: device, colorPixelFormat: .bgra8Unorm)
        _ = renderer
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 16, height: 16, mipmapped: false)
        let dummyTex = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let kA = MetalGlyphAtlas.keyOf(char: "天", fontSize: 34, fontWeight: 700)
        let kB = MetalGlyphAtlas.keyOf(char: "青", fontSize: 34, fontWeight: 700)
        let overflowSnapshot = MetalGlyphAtlas.BakedSnapshot(
            glyphTable: [],
            glyphIndexByKey: [kA: 0],
            dotGlyphIndex: -1,
            pillGlyphIndex: -1,
            atlasWidth: 16,
            atlasHeight: 16,
            atlasScale: 1.0,
            mobileTypography: true,
            sharpTexture: dummyTex,
            droppedGlyphCount: 1,
            requestedKeys: [kA, kB]
        )
        let lib = try MetalLyricShaderLibrary.makeLibrary(device: device)
        let pDesc = MTLRenderPipelineDescriptor()
        pDesc.vertexFunction = lib.makeFunction(name: "fullscreenVertex")
        pDesc.fragmentFunction = lib.makeFunction(name: "kawaseDownFragment")
        pDesc.colorAttachments[0].pixelFormat = .r8Unorm
        let pipe = try device.makeRenderPipelineState(descriptor: pDesc)
        let samp = try XCTUnwrap(device.makeSamplerState(descriptor: MTLSamplerDescriptor()))
        let atlas = MetalGlyphAtlas(
            device: device,
            commandQueue: queue,
            downPipeline: pipe,
            upPipeline: pipe,
            linearSampler: samp,
            measurer: measurer
        )
        let sameReqs = [
            MetalGlyphRequest(char: "天", fontSize: 34, fontWeight: 700),
            MetalGlyphRequest(char: "青", fontSize: 34, fontWeight: 700),
        ]
        XCTAssertTrue(atlas.canReuseSnapshot(overflowSnapshot, for: sameReqs, mobileTypography: true))

        let changedFontReqs = [
            MetalGlyphRequest(char: "天", fontSize: 30, fontWeight: 700),
        ]
        XCTAssertFalse(atlas.canReuseSnapshot(overflowSnapshot, for: changedFontReqs, mobileTypography: true), "字号变更后不得误复用溢出旧快照")

        let newGlyphReqs = [
            MetalGlyphRequest(char: "天", fontSize: 34, fontWeight: 700),
            MetalGlyphRequest(char: "雨", fontSize: 34, fontWeight: 700),
        ]
        XCTAssertFalse(atlas.canReuseSnapshot(overflowSnapshot, for: newGlyphReqs, mobileTypography: true), "新增未收录字形时不得误复用溢出旧快照")
    }

    @MainActor
    func testLibraryFavoriteSetCacheStaysConsistent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("glow-fav-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = LibraryStore(storageDirectory: dir)
        let track = TrackItem(
            id: "ne:998877",
            rawId: "998877",
            backend: "netease",
            title: "青花瓷",
            artist: "周杰伦",
            album: "我很忙",
            durationSec: 239,
            artworkUrl: ""
        )
        XCTAssertFalse(store.isFavorite(track))
        store.toggleFavorite(track)
        XCTAssertTrue(store.isFavorite(track))
        store.removeFavorite(track)
        XCTAssertFalse(store.isFavorite(track))
        store.toggleFavorite(track)
        XCTAssertTrue(store.isFavorite(track))
        store.clearAll()
        XCTAssertFalse(store.isFavorite(track))
    }

    func testIpadWidescreenTypographyMatchesSpecsAndCompactRemainsUnchanged() {
        let leadLine = MetalLyricLine(
            id: "l0",
            index: 0,
            startTime: 1.0,
            endTime: 4.0,
            role: .lead,
            alignmentRight: false,
            translation: "Glow approaches",
            syllables: [
                MetalLyricSyllable(id: "s0", text: "微光靠近", startTime: 1.0, endTime: 4.0, lang: .zh, hasTrailingSpace: false)
            ]
        )
        let backingLine = MetalLyricLine(
            id: "l1",
            index: 1,
            startTime: 4.5,
            endTime: 6.0,
            role: .backing,
            alignmentRight: true,
            translation: "Echo",
            syllables: [
                MetalLyricSyllable(id: "s1", text: "回响", startTime: 4.5, endTime: 6.0, lang: .zh, hasTrailingSpace: false)
            ]
        )

        // iPad 横屏右栏宽约 620pt（左栏占 ~45%，验证 leftInset 不再被截断在 40% 且字号达 48/32/28/15pt）
        let ipadLayout = MetalStageLayout(
            contentLeftPx: 540,
            contentWidthPx: 620,
            showTranslation: true,
            mobileTypography: true,
            widescreen: true
        )
        let ipadReqs = MetalLyricRenderer.collectGlyphRequests(
            for: [leadLine, backingLine],
            stageLayout: ipadLayout,
            cssWidth: 1210
        )
        let ipadSizes = Set(ipadReqs.map { $0.fontSize })
        XCTAssertTrue(ipadSizes.contains(48.0), "iPad 宽屏主歌词字号应为 48pt，实际：\(ipadSizes)")
        XCTAssertTrue(ipadSizes.contains(32.0), "iPad 宽屏和声字号应为 32pt，实际：\(ipadSizes)")
        XCTAssertTrue(ipadSizes.contains(28.0), "iPad 宽屏主译文字号应为 28pt，实际：\(ipadSizes)")
        XCTAssertTrue(ipadSizes.contains(15.0), "iPad 宽屏和声译文字号应为 15pt，实际：\(ipadSizes)")

        // iPhone 紧凑屏（393pt）必须 100% 保持原字号标尺（34/23/20/14pt）
        let phoneLayout = MetalStageLayout(
            contentLeftPx: 0,
            contentWidthPx: 393,
            showTranslation: true,
            mobileTypography: true,
            widescreen: false
        )
        let phoneReqs = MetalLyricRenderer.collectGlyphRequests(
            for: [leadLine, backingLine],
            stageLayout: phoneLayout,
            cssWidth: 393
        )
        let phoneSizes = Set(phoneReqs.map { $0.fontSize })
        XCTAssertTrue(phoneSizes.contains(34.0))
        XCTAssertTrue(phoneSizes.contains(23.0))
        XCTAssertTrue(phoneSizes.contains(20.0))
        XCTAssertTrue(phoneSizes.contains(14.0))
    }

    @MainActor
    func testSystemVolumeControllerBidirectionalSyncAndEchoSuppression() {
        var clockSec: CFTimeInterval = 100.0
        var writtenToSystem: [Float] = []
        let controller = SystemVolumeController(
            initialVolume: 0.35,
            initialRouteName: "AirPods Pro",
            observeSystemSession: false,
            nowProvider: { clockSec },
            systemWriter: { writtenToSystem.append($0) }
        )

        var observedByPlayer: [Float] = []
        controller.onVolumeChanged = { observedByPlayer.append($0) }

        // 1. 硬件按键调大系统音量：实时同步至滑块显示值
        controller.handleExternalSystemVolume(0.62)
        XCTAssertEqual(controller.volume, 0.62, accuracy: 1e-4)
        XCTAssertEqual(observedByPlayer.last ?? -1, 0.62, accuracy: 1e-4)

        // 2. 用户拖动滑块期间，滞后的系统 KVO 回弹不得覆盖手指位置
        controller.beginUserDrag()
        controller.setUserVolume(0.80)
        XCTAssertEqual(controller.volume, 0.80, accuracy: 1e-4)
        XCTAssertEqual(writtenToSystem.last ?? -1, 0.80, accuracy: 1e-4)

        controller.handleExternalSystemVolume(0.64)
        XCTAssertEqual(controller.volume, 0.80, accuracy: 1e-4, "拖动中滞后 KVO 回弹不得抢回旧音量")

        // 3. 松手提交精确终值，且 0.30s 稳定窗内依然过滤滞后回弹，超窗后恢复跟随硬件音量键
        controller.endUserDrag(finalValue: 1.0)
        XCTAssertEqual(controller.volume, 1.0, accuracy: 1e-4)
        XCTAssertEqual(writtenToSystem.last ?? -1, 1.0, accuracy: 1e-4)

        clockSec += 0.12
        controller.handleExternalSystemVolume(0.82)
        XCTAssertEqual(controller.volume, 1.0, accuracy: 1e-4, "松手稳定窗内应屏蔽自身写入的旧回弹")

        clockSec += 0.35
        controller.handleExternalSystemVolume(0.45)
        XCTAssertEqual(controller.volume, 0.45, accuracy: 1e-4, "超过稳定窗后硬件按键应立即接管更新")

        // 4. 点按喇叭步进按钮与边界钳位
        let stepped = controller.stepUserVolume(delta: -0.60)
        XCTAssertEqual(stepped, 0.0, accuracy: 1e-4)
        XCTAssertEqual(writtenToSystem.last ?? -1, 0.0, accuracy: 1e-4)
    }

    @MainActor
    func testHapticsManagerModeFilteringPersistenceAndForegroundGuard() {
        let suiteName = "glowmusic.haptics.test.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("无法创建隔离 UserDefaults")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var isForeground = true
        var emitted: [HapticsManager.Event] = []
        let haptics = HapticsManager(
            defaults: defaults,
            isForegroundProvider: { isForeground },
            eventSink: { emitted.append($0) }
        )

        // 1. 默认档位为适中：核心交互触发，播控/Tab 保持克制不震
        XCTAssertEqual(haptics.mode, .standard)
        XCTAssertTrue(haptics.trigger(.lyricTap))
        XCTAssertTrue(haptics.trigger(.sliderBoundary))
        XCTAssertFalse(haptics.trigger(.transportPrimary))
        XCTAssertFalse(haptics.trigger(.tabSwitch))
        XCTAssertEqual(emitted, [.lyricTap, .sliderBoundary])

        // 2. 切至丰富档并持久化：播控与 Tab 也开始触发
        haptics.mode = .rich
        XCTAssertTrue(haptics.trigger(.transportPrimary))
        XCTAssertTrue(haptics.trigger(.tabSwitch))
        XCTAssertEqual(emitted, [.lyricTap, .sliderBoundary, .transportPrimary, .tabSwitch])

        let restored = HapticsManager(defaults: defaults, isForegroundProvider: { true }, eventSink: { _ in })
        XCTAssertEqual(restored.mode, .rich, "触感档位应自动持久化")

        // 3. 退后台 / 锁屏状态一律静默，绝不在口袋误震
        isForeground = false
        XCTAssertFalse(haptics.trigger(.lyricTap))
        XCTAssertFalse(haptics.trigger(.transportPrimary))

        // 4. 关闭档全局静音
        isForeground = true
        haptics.mode = .off
        XCTAssertFalse(haptics.trigger(.lyricTap))
        XCTAssertFalse(haptics.trigger(.favoriteAdded))
        XCTAssertFalse(haptics.trigger(.actionError))
    }

    /// 验证间奏三点严格 > 7.0s 门槛、±1.3 错位锚点弹性聚散、整数周期呼吸与人声前 1.8s 三段预热脉冲
    func testInterludeStateMachineThresholdBreathingOffsetAnchorsAndPreVocalPulse() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("当前环境无 Metal 设备")
        }

        // 1. 验证 Metal 着色器运行时编译零报错（含新 3 层父子公转与双 Scrim uniform 布局）
        let shaderLib = try MetalLyricShaderLibrary.makeLibrary(device: device)
        XCTAssertNotNil(shaderLib.makeFunction(name: "fluidFragment"))
        XCTAssertNotNil(shaderLib.makeFunction(name: "fluidCompositeFragment"))

        // 2. 触发门槛验证：前奏 6.8s（不触发）、曲中间奏 7.0s（不触发）、曲中间奏 12.0s（触发）
        let renderer = try MetalLyricRenderer(device: device)
        let l1 = MetalLyricLine(
            id: "l1", index: 0, startTime: 6.8, endTime: 10.0, role: .lead,
            syllables: [MetalLyricSyllable(id: "s1", text: "第一句", startTime: 6.8, endTime: 10.0, lang: .zh, hasTrailingSpace: false)]
        )
        let l2 = MetalLyricLine(
            id: "l2", index: 1, startTime: 17.0, endTime: 20.0, role: .lead,
            syllables: [MetalLyricSyllable(id: "s2", text: "第二句", startTime: 17.0, endTime: 20.0, lang: .zh, hasTrailingSpace: false)]
        )
        let l3 = MetalLyricLine(
            id: "l3", index: 2, startTime: 32.0, endTime: 35.0, role: .lead,
            syllables: [MetalLyricSyllable(id: "s3", text: "第三句", startTime: 32.0, endTime: 35.0, lang: .zh, hasTrailingSpace: false)]
        )
        renderer.setLines([l1, l2, l3], config: .default, manualGlowGlyphs: [:], manualGlowVersion: 0)
        XCTAssertEqual(renderer.interludes.count, 1, "仅严格大于 7.0s 的间奏段应插入三点")
        let mid = try XCTUnwrap(renderer.interludes.first)
        XCTAssertEqual(mid.previousLineIndex, 1)
        XCTAssertEqual(mid.nextLineIndex, 2)
        XCTAssertEqual(mid.startTime, 20.1, accuracy: 1e-6)
        XCTAssertEqual(mid.endTime, 32.0, accuracy: 1e-6)

        // 3. 整数呼吸周期应在 endTime - 1.8 精准收口至 0.9×，随后 1.0s 蓄力膨至 1.2×，再 0.3s 弹缩至 0.2× 并 0.5s 淡出
        let cueStart = mid.endTime - 1.8 // 30.2s
        let atCueStart = MetalLyricRenderer.sampleInterludeDots(
            nowSec: cueStart - 0.001, interlude: mid, startX: 28, anchorY: 200, widescreen: false
        )
        XCTAssertEqual(atCueStart.count, 3)
        XCTAssertEqual(atCueStart[1].scale, 0.90, accuracy: 0.015, "整数呼吸周期结束时应稳稳落回 0.9×")

        // 蓄力峰值（endTime - 0.8 = 31.2s）：三点均膨胀至 1.2× 且左右点受 ±1.3 错位锚点向外张开（间距 > 20pt）
        let atPeak = MetalLyricRenderer.sampleInterludeDots(
            nowSec: cueStart + 0.999, interlude: mid, startX: 28, anchorY: 200, widescreen: false
        )
        XCTAssertEqual(atPeak.count, 3)
        XCTAssertEqual(atPeak[1].scale, 1.20, accuracy: 0.01)
        XCTAssertEqual(atPeak[1].alpha, 1.0, accuracy: 0.01)
        let peakSpacing = atPeak[2].centerX - atPeak[1].centerX
        XCTAssertEqual(peakSpacing, 20.0 + 1.3 * 12.0 * 0.2, accuracy: 0.15, "1.2× 时左右点应向外弹性张开")

        // 弹缩落底（endTime - 0.5 = 31.5s）：缩至 0.2× 且左右点向中心显著聚拢，同时仍在 0.5s 淡出窗口内保留残余透明度
        let atShrunk = MetalLyricRenderer.sampleInterludeDots(
            nowSec: cueStart + 1.30, interlude: mid, startX: 28, anchorY: 200, widescreen: false
        )
        XCTAssertEqual(atShrunk.count, 3)
        XCTAssertEqual(atShrunk[1].scale, 0.20, accuracy: 0.015)
        XCTAssertGreaterThan(atShrunk[1].alpha, 0.15)
        XCTAssertLessThan(atShrunk[1].alpha, 0.65)
        let shrunkSpacing = atShrunk[2].centerX - atShrunk[1].centerX
        XCTAssertEqual(shrunkSpacing, 20.0 - 1.3 * 12.0 * 0.8, accuracy: 0.15, "0.2× 退场时左右点应向几何中心聚拢")

        // 淡出结束（endTime - 0.3 = 31.7s）：彻底退场
        let afterFade = MetalLyricRenderer.sampleInterludeDots(
            nowSec: mid.endTime - 0.29, interlude: mid, startX: 28, anchorY: 200, widescreen: false
        )
        XCTAssertTrue(afterFade.isEmpty)

        // 4. 逐点充能顺序验证：开场 1.0s 缓冲后，第 1 点先于第 2、3 点点亮
        let earlyCharge = MetalLyricRenderer.sampleInterludeDots(
            nowSec: mid.startTime + 2.5, interlude: mid, startX: 28, anchorY: 200, widescreen: false
        )
        XCTAssertEqual(earlyCharge.count, 3)
        XCTAssertGreaterThan(earlyCharge[0].alpha, earlyCharge[1].alpha + 0.15)
        XCTAssertEqual(earlyCharge[2].alpha, 0.25, accuracy: 0.02)
    }

    /// 验证歌词层进慢出快非对称交错、切歌强缓出贝塞尔曲线与 2×2 环境饱和度/模糊度分级矩阵
    func testLyricsLayerAsymmetricTransitionAndBackdropCurves() {
        // 1. 歌词进场：0.05s 尚在 0.10s 延迟内保持 alpha=0（零撞车），同时位移已启动滑落；0.28s 淡入完成；0.30s 位移归零
        let enterAtDelay = MetalLyricRenderer.sampleLyricsLayerTransition(
            entering: true, elapsed: 0.05, startAlpha: 0.0, startOffsetY: 130.0
        )
        XCTAssertEqual(enterAtDelay.alpha, 0.0, accuracy: 1e-6)
        XCTAssertLessThan(enterAtDelay.offsetY, 130.0)
        XCTAssertGreaterThan(enterAtDelay.offsetY, 30.0)

        let enterMid = MetalLyricRenderer.sampleLyricsLayerTransition(
            entering: true, elapsed: 0.19, startAlpha: 0.0, startOffsetY: 130.0
        )
        XCTAssertEqual(enterMid.alpha, 0.50, accuracy: 0.05)

        let enterEnd = MetalLyricRenderer.sampleLyricsLayerTransition(
            entering: true, elapsed: 0.30, startAlpha: 0.0, startOffsetY: 130.0
        )
        XCTAssertEqual(enterEnd.alpha, 1.0, accuracy: 1e-6)
        XCTAssertEqual(enterEnd.offsetY, 0.0, accuracy: 1e-6)

        // 2. 歌词退场：0.0s 零延迟，0.05s 已过半，0.10s 彻底清空
        let exitMid = MetalLyricRenderer.sampleLyricsLayerTransition(
            entering: false, elapsed: 0.05, startAlpha: 1.0, startOffsetY: 0.0
        )
        XCTAssertEqual(exitMid.alpha, 0.50, accuracy: 0.05)
        let exitEnd = MetalLyricRenderer.sampleLyricsLayerTransition(
            entering: false, elapsed: 0.10, startAlpha: 1.0, startOffsetY: 0.0
        )
        XCTAssertEqual(exitEnd.alpha, 0.0, accuracy: 1e-6)

        // 3. 切歌 Crossfade 强缓出曲线 cubic-bezier(0.0, 0.0, 0.3, 1.0)
        let crossfadeQuarter = MetalLyricRenderer.evalCubicBezier(x1: 0.0, y1: 0.0, x2: 0.3, y2: 1.0, t: 0.25)
        let crossfadeHalf = MetalLyricRenderer.evalCubicBezier(x1: 0.0, y1: 0.0, x2: 0.3, y2: 1.0, t: 0.50)
        XCTAssertGreaterThan(crossfadeQuarter, 0.50)
        XCTAssertGreaterThan(crossfadeHalf, 0.80)

        // 4. 2×2 环境分级矩阵（竖/横屏 × 封面/歌词）
        let pCover = MetalLyricRenderer.backdropEnvironmentTargets(isLandscape: false, lyricsMode: 0.0)
        let pLyrics = MetalLyricRenderer.backdropEnvironmentTargets(isLandscape: false, lyricsMode: 1.0)
        let lCover = MetalLyricRenderer.backdropEnvironmentTargets(isLandscape: true, lyricsMode: 0.0)
        let lLyrics = MetalLyricRenderer.backdropEnvironmentTargets(isLandscape: true, lyricsMode: 1.0)
        XCTAssertEqual(pCover.satScale, 1.0, accuracy: 1e-6)
        XCTAssertEqual(pCover.blurRadius, 160.0, accuracy: 1e-6)
        XCTAssertEqual(pLyrics.satScale, 2.0 / 2.4, accuracy: 1e-6)
        XCTAssertEqual(pLyrics.blurRadius, 85.0, accuracy: 1e-6)
        XCTAssertEqual(lCover.satScale, 2.9 / 2.4, accuracy: 1e-6)
        XCTAssertEqual(lCover.blurRadius, 200.0, accuracy: 1e-6)
        XCTAssertEqual(lLyrics.satScale, 1.0, accuracy: 1e-6)
        XCTAssertEqual(lLyrics.blurRadius, 120.0, accuracy: 1e-6)
    }

    /// 验证自由滑词 0.12s 去模糊/复模糊曲线、增强对比度零模糊、松手起算 3.0s（惯性不续命）与下次切行自然吸回（暂停不硬拽）
    func testBrowseScrollUnblurTimingReleaseTimerAndNextLineSnapBack() {
        let scroll = MetalCascadeSpringScrollEngine()
        let lineYs = [0.0, 80, 160, 240, 320, 400, 480]
        scroll.reset(lineLayoutYs: lineYs, viewportHeight: 800, totalContentHeight: 900)

        // 首帧锚定在第 2 行，非当前行已进入 3/2/3/4pt 景深模糊
        scroll.step(
            dtSec: 1.0 / 60.0, nowPerfSec: 1.0, activeLineIndex: 2,
            lineLayoutYs: lineYs, config: .default, interludeFocus: nil, isPlaying: true
        )
        XCTAssertEqual(scroll.states[4].blur, 3.0, accuracy: 1e-6)
        XCTAssertEqual(scroll.states[5].blur, 4.0, accuracy: 1e-6)

        // 1. t=2.00s 手指开始拖动：立即触发 0.12s 去模糊动画，0.06s 处在过渡中，0.12s 彻底归零
        scroll.beginUserDrag(nowPerfSec: 2.00)
        scroll.applyUserScroll(deltaY: 100, nowPerfSec: 2.00, direct: true, isInertia: false)
        scroll.step(
            dtSec: 1.0 / 120.0, nowPerfSec: 2.00, activeLineIndex: 2,
            lineLayoutYs: lineYs, config: .default, interludeFocus: nil, isPlaying: true
        )
        scroll.step(
            dtSec: 0.06, nowPerfSec: 2.06, activeLineIndex: 2,
            lineLayoutYs: lineYs, config: .default, interludeFocus: nil, isPlaying: true
        )
        XCTAssertGreaterThan(scroll.states[5].blur, 0.2, "0.06s 时应在 0.12s 去模糊曲线中段")
        XCTAssertLessThan(scroll.states[5].blur, 3.9)

        scroll.step(
            dtSec: 0.06, nowPerfSec: 2.12, activeLineIndex: 2,
            lineLayoutYs: lineYs, config: .default, interludeFocus: nil, isPlaying: true
        )
        XCTAssertEqual(scroll.states[5].blur, 0.0, accuracy: 1e-6, "0.12s 后应彻底去模糊")
        XCTAssertEqual(scroll.states[0].blur, 0.0, accuracy: 1e-6)

        // 2. t=2.50s 松手，随后 t=3.80s 惯性仍在滑行（isInertia=true）：严禁重置松手 3.0s 计时器
        scroll.endUserDrag(nowPerfSec: 2.50)
        scroll.applyUserScroll(deltaY: 45, nowPerfSec: 3.80, direct: true, isInertia: true)
        scroll.step(
            dtSec: 1.0 / 60.0, nowPerfSec: 5.40, activeLineIndex: 3,
            lineLayoutYs: lineYs, config: .default, interludeFocus: nil, isPlaying: true
        )
        XCTAssertTrue(scroll.isBrowsing, "松手 2.90s 时仍在冷却期内，即使切到第 3 行也不得吸回")
        XCTAssertFalse(scroll.allowAnimateToNextLineAfterScroll)

        // 3. t=5.55s（距松手 3.05s，虽距惯性仅 1.75s）：计时器解锁，但未切行前不硬拽；暂停态更永不硬拽
        scroll.step(
            dtSec: 1.0 / 60.0, nowPerfSec: 5.55, activeLineIndex: 3,
            lineLayoutYs: lineYs, config: .default, interludeFocus: nil, isPlaying: false
        )
        XCTAssertTrue(scroll.allowAnimateToNextLineAfterScroll, "3.0s 严格从松手时刻起算，不受惯性滑行续命")
        XCTAssertTrue(scroll.isBrowsing, "3.0s 到期瞬间若未发生切行，不强制硬拽")

        scroll.step(
            dtSec: 1.0 / 60.0, nowPerfSec: 9.00, activeLineIndex: 4,
            lineLayoutYs: lineYs, config: .default, interludeFocus: nil, isPlaying: false
        )
        XCTAssertTrue(scroll.isBrowsing, "暂停浏览歌词时永不把用户硬拉回去")

        // 4. 恢复播放且下一句切行到来（第 3 -> 第 4 行）：立即自然吸回并在 0.12s 内恢复景深模糊
        scroll.step(
            dtSec: 1.0 / 60.0, nowPerfSec: 9.10, activeLineIndex: 4,
            lineLayoutYs: lineYs, config: .default, interludeFocus: nil, isPlaying: true
        )
        XCTAssertFalse(scroll.isBrowsing, "冷却解锁后播放态下次切行应自然吸回")
        scroll.step(
            dtSec: 0.12, nowPerfSec: 9.22, activeLineIndex: 4,
            lineLayoutYs: lineYs, config: .default, interludeFocus: nil, isPlaying: true
        )
        XCTAssertEqual(scroll.states[4].blur, 0.0, accuracy: 1e-6)
        XCTAssertEqual(scroll.states[5].blur, 2.0, accuracy: 1e-6, "吸回后 0.12s 应恢复 2pt 景深模糊")
        XCTAssertEqual(scroll.states[3].blur, 3.0, accuracy: 1e-6, "已唱行 0.12s 应恢复 3pt 景深模糊")

        // 5. 开启系统「增强对比度」时，全行景深模糊在 0.12s 内平滑豁免归零
        scroll.step(
            dtSec: 1.0 / 60.0, nowPerfSec: 9.25, activeLineIndex: 4,
            lineLayoutYs: lineYs, config: .default, interludeFocus: nil, isPlaying: true, isHighContrast: true
        )
        scroll.step(
            dtSec: 0.12, nowPerfSec: 9.37, activeLineIndex: 4,
            lineLayoutYs: lineYs, config: .default, interludeFocus: nil, isPlaying: true, isHighContrast: true
        )
        XCTAssertEqual(scroll.states[3].blur, 0.0, accuracy: 1e-6)
        XCTAssertEqual(scroll.states[5].blur, 0.0, accuracy: 1e-6)
    }

    /// 验证封面同步内存镜像与压缩原图字节 LRU：
    /// 列表 320px 渲染后可零 await 同步拿到预览图；升级播放页 800px 复用本地原图字节零二次拉网；内存警告后同步镜像彻底清空。
    func testArtworkSyncMirrorSupportsImmediateThumbnailAndZeroRefetchUpgrade() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("glow-art-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1.0
        let bigImg = UIGraphicsImageRenderer(size: CGSize(width: 1000, height: 1000), format: fmt).image { ctx in
            UIColor.systemYellow.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 1000, height: 1000))
        }
        let bigJpeg = try XCTUnwrap(bigImg.jpegData(compressionQuality: 0.88))

        let fetchCounter = OSAllocatedUnfairLock(initialState: 0)
        let testUrlStr = "https://mock-art.glowmusic.local/talking-to-the-moon-\(UUID().uuidString).jpg"

        ArtworkTestURLProtocol.handler = { req in
            fetchCounter.withLock { $0 += 1 }
            let resp = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: [
                    "Content-Type": "image/jpeg",
                    "Cache-Control": "no-store"
                ]
            )!
            return (resp, bigJpeg)
        }
        defer { ArtworkTestURLProtocol.handler = nil }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [ArtworkTestURLProtocol.self]
        let mockSession = URLSession(configuration: cfg)
        let cache = ArtworkCacheActor(cacheDirectory: tempDir, urlSession: mockSession)

        // 1. 列表首屏按 320px 拉取
        let listRes = await cache.loadArtwork(urlString: testUrlStr, bridgeBaseURL: "", maxPixelSize: 320, includePalette: false)
        XCTAssertNotNil(listRes.image)
        XCTAssertEqual(fetchCounter.withLock { $0 }, 1)

        // 2. 同步镜像立即命中 320px 缩略图（meetsTarget == false 提示后台仍需升 800px 高清）
        let thumbSync = try XCTUnwrap(cache.bestAvailableCachedImageSync(for: testUrlStr, targetPixelSize: 800))
        XCTAssertFalse(thumbSync.meetsTarget)
        XCTAssertLessThanOrEqual(ArtworkCacheActor.imagePixelMaxSide(of: thumbSync.image), 322)

        // 3. 播放页按 800px 升级解码 + 取色：即使服务端下发 no-store，也必须命中内存 rawDataCache 零二次拉网
        let hdRes = await cache.loadArtwork(urlString: testUrlStr, bridgeBaseURL: "", maxPixelSize: 800, includePalette: true)
        XCTAssertGreaterThanOrEqual(ArtworkCacheActor.imagePixelMaxSide(of: try XCTUnwrap(hdRes.image)), 790)
        XCTAssertEqual(fetchCounter.withLock { $0 }, 1, "列表缩略图升级播放页高清图不得二次发起网络下载")

        let hdSync = try XCTUnwrap(cache.bestAvailableCachedImageSync(for: testUrlStr, targetPixelSize: 800))
        XCTAssertTrue(hdSync.meetsTarget)
        XCTAssertNotNil(cache.cachedPaletteSync(for: testUrlStr))

        // 4. 内存警告必须同步清空只读镜像，避免残留悬挂引用
        await cache.handleMemoryWarning()
        XCTAssertNil(cache.bestAvailableCachedImageSync(for: testUrlStr, targetPixelSize: 800))
    }

    /// 验证 playTrack 切歌与重播封面零闪灰占位：
    /// 1) 列表已加载 320px 缩略图时，playTrack 同步帧内立即保留缩略图上屏并在后台无感升 800px；
    /// 2) 重播同曲或切换同专辑曲目时全程复用高清实例，绝不先置 nil 触发重新加载；
    /// 3) 切换至冷缓存异曲时立即清旧图，避免错显上一首封面。
    @MainActor
    func testPlayTrackSeedsCachedThumbnailSynchronouslyAndPreservesSameCoverWithoutNilFlash() async throws {
        try await withIsolatedStorage { directory, defaults in
            let artDir = directory.appendingPathComponent("art-fixture", isDirectory: true)
            try FileManager.default.createDirectory(at: artDir, withIntermediateDirectories: true)

            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1.0
            let goldImg = UIGraphicsImageRenderer(size: CGSize(width: 1000, height: 1000), format: fmt).image { ctx in
                UIColor.systemOrange.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 1000, height: 1000))
            }
            let blueImg = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 600), format: fmt).image { ctx in
                UIColor.systemBlue.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 600))
            }
            let goldUrl = artDir.appendingPathComponent("gold-\(UUID().uuidString).jpg")
            let blueUrl = artDir.appendingPathComponent("blue-\(UUID().uuidString).jpg")
            try XCTUnwrap(goldImg.jpegData(compressionQuality: 0.9)).write(to: goldUrl, options: .atomic)
            try XCTUnwrap(blueImg.jpegData(compressionQuality: 0.9)).write(to: blueUrl, options: .atomic)

            // 模拟列表页先按 320px 缓存封面
            _ = await ArtworkCacheActor.shared.loadArtwork(
                urlString: goldUrl.absoluteString,
                bridgeBaseURL: "",
                maxPixelSize: 320,
                includePalette: false
            )

            let trackA = TrackItem(
                id: "local:gold-1",
                rawId: "gold-1",
                backend: "local",
                title: "Talking to the Moon",
                artist: "Bruno Mars",
                album: "Doo-Wops & Hooligans",
                durationSec: 218,
                artworkUrl: goldUrl.absoluteString,
                inlineLyricFormat: .lrc,
                inlineLyricContent: "[00:00.00]I know you're somewhere out there"
            )
            let trackB = TrackItem(
                id: "local:gold-2",
                rawId: "gold-2",
                backend: "local",
                title: "Grenade",
                artist: "Bruno Mars",
                album: "Doo-Wops & Hooligans",
                durationSec: 222,
                artworkUrl: goldUrl.absoluteString,
                inlineLyricFormat: .lrc,
                inlineLyricContent: "[00:00.00]Easy come, easy go"
            )
            let trackC = TrackItem(
                id: "local:blue-cold",
                rawId: "blue-cold",
                backend: "local",
                title: "Cold Track",
                artist: "Other Artist",
                album: "Other Album",
                durationSec: 180,
                artworkUrl: blueUrl.absoluteString,
                inlineLyricFormat: .lrc,
                inlineLyricContent: "[00:00.00]Cold line"
            )

            let player = PlayerStore(library: LibraryStore(storageDirectory: directory), defaults: defaults)
            defer { player.audio.stopForTrackSwitch() }

            // 1) 从列表点击播放：同步帧内（无需 await）即持有 320px 封面，零灰音符占位
            player.playTrack(trackA, inQueue: [trackA, trackB, trackC], at: 0, openFullPlayer: true)
            let immediateThumb = try XCTUnwrap(player.currentArtworkImage, "列表已缓存缩略图时，playTrack 同步帧内不得置 nil 闪占位")
            XCTAssertLessThanOrEqual(ArtworkCacheActor.imagePixelMaxSide(of: immediateThumb), 322)

            // 2) 等待后台无感升级为 800/1024px 高清图
            var upgradedImage: UIImage?
            for _ in 0..<40 {
                if let img = player.currentArtworkImage, ArtworkCacheActor.imagePixelMaxSide(of: img) >= 790 {
                    upgradedImage = img
                    break
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
            let hdImage = try XCTUnwrap(upgradedImage, "后台应将列表 320px 封面无感升级至高清分辨率")

            // 3) 重播同一首歌：同步帧内保持同一高清封面实例，绝不清零重新加载
            player.playTrack(trackA, inQueue: [trackA, trackB, trackC], at: 0, openFullPlayer: true)
            XCTAssertTrue(player.currentArtworkImage === hdImage, "重播同一首歌不得清空或重新加载已有高清封面")

            // 4) 切换至同专辑另一首歌（相同 artworkUrl）：同步帧内同样直接复用高清封面
            player.playTrack(trackB, inQueue: [trackA, trackB, trackC], at: 1, openFullPlayer: true)
            XCTAssertTrue(player.currentArtworkImage === hdImage, "切至同专辑曲目应直接复用当前高清封面")

            // 5) 切换至未入内存的冷缓存新曲：同步帧内清空旧封面，避免错误沿用上一首封面
            player.playTrack(trackC, inQueue: [trackA, trackB, trackC], at: 2, openFullPlayer: true)
            XCTAssertNil(player.currentArtworkImage, "切至未缓存的不同封面新曲时应立即清空旧图")
        }
    }

}

private final class ArtworkTestURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class TestMemoryCredentialBackend: CredentialBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    var failWrites = false

    func readData(service: String, account: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storage["\(service)|\(account)"]
    }

    func writeData(_ data: Data, service: String, account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if failWrites { return false }
        storage["\(service)|\(account)"] = data
        return true
    }

    func deleteData(service: String, account: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: "\(service)|\(account)")
        return true
    }
}

private final class MutableTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(now: Date) {
        self.current = now
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        current = current.addingTimeInterval(seconds)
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
