import MediaPlayer
import MetalKit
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

        let analyzer = AudioBeatAnalyzer()
        var playingSample = AudioBeatAnalyzer.Bands.zero
        for step in 0..<20 {
            playingSample = analyzer.sampleFrame(dtSec: 1.0 / 60.0, timeSec: Double(step) * 0.1, isPlaying: true)
        }
        XCTAssertGreaterThan(playingSample.bass, 0.05)

        var pausedSample = playingSample
        for _ in 0..<120 {
            pausedSample = analyzer.sampleFrame(dtSec: 1.0 / 60.0, timeSec: 5.0, isPlaying: false)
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

        // Hyphenated chants like "오-오-오-오" and "Eh-eh-eh" must NEVER trigger automatic long-note effects,
        // while apostrophe contractions like "don't" remain unaffected.
        let hyphenTtml = """
        <tt><body><div>
          <p begin="0s" end="4.8s"><span begin="0.0s" end="0.4s">오-</span><span begin="0.4s" end="0.8s">오-</span><span begin="0.8s" end="1.2s">오-</span><span begin="1.2s" end="1.6s">오</span> <span begin="1.6s" end="2.1s">Eh-</span><span begin="2.1s" end="2.6s">eh-</span><span begin="2.6s" end="3.2s">eh</span> <span begin="3.2s" end="4.8s">don't</span></p>
        </div></body></tt>
        """
        let hyphenLines = MetalLyricParser.parseTTML(hyphenTtml)
        let hyphenResolved = MetalLongNoteEngine.resolveLineLongNoteUnits(line: hyphenLines[0], config: .default)
        XCTAssertEqual(hyphenResolved.list.map(\.text), ["오-오-오-오", "Eh-eh-eh", "don't"])
        XCTAssertFalse(hyphenResolved.list[0].isLongNote)
        XCTAssertFalse(hyphenResolved.list[1].isLongNote)
        XCTAssertTrue(hyphenResolved.list[2].isLongNote)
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
