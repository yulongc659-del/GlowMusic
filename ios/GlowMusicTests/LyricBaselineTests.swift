import XCTest

final class LyricBaselineTests: XCTestCase {
    func testTTMLSyntheticCorpus() throws {
        let fixtures = try SharedFixtures.decode("lyrics.json", as: LyricFixtures.self)
        for sample in fixtures.samples {
            let parsed = MetalLyricParser.parseTTML(try SharedFixtures.ttml(sample.file))
            let syllables = parsed.flatMap(\.syllables)
            XCTAssertEqual(parsed.count, sample.lines, sample.file)
            XCTAssertEqual(syllables.count, sample.swiftSyllables ?? sample.syllables, sample.file)
            if sample.swiftSyllables != nil {
                XCTAssertFalse(syllables.contains { $0.text == "\u{200B}" })
                XCTAssertTrue(syllables.contains { $0.text == "斑\u{200B}点" })
            }
            XCTAssertEqual(parsed.map(\.startTime), parsed.map(\.startTime).sorted(), sample.file)
            XCTAssertTrue(syllables.allSatisfy { $0.startTime.isFinite && $0.endTime > $0.startTime })
            if let unique = sample.uniqueTokens {
                XCTAssertEqual(Set(syllables.map(\.text)).count, unique)
            }
        }
    }

    func testDuetRolesAndTranslations() throws {
        let fixtures = try SharedFixtures.decode("lyrics.json", as: LyricFixtures.self)
        let lines = MetalLyricParser.parseTTML(try SharedFixtures.ttml(fixtures.samples[1].file))
        XCTAssertEqual(lines.filter { $0.alignmentRight == true }.count, fixtures.duet.rightAligned)
        XCTAssertEqual(lines.filter { $0.role == .backing }.count, fixtures.duet.backing)
        XCTAssertEqual(lines.filter { $0.translation?.isEmpty == false }.count, fixtures.duet.allTranslations)
        XCTAssertEqual(lines.first { $0.startTime == fixtures.duet.inlineLineStart && $0.role == .lead }?.translation,
                       fixtures.duet.inlineTranslation)
    }

    func testThresholdsAndGrouping() throws {
        let fixture = try SharedFixtures.decode("lyrics.json", as: LyricFixtures.self)
        let lines = MetalLyricParser.parseTTML(try SharedFixtures.ttml(fixture.samples[0].file))
        var config = EngineConfigModel.default
        XCTAssertEqual(config.zhBaseDurationSec, fixture.thresholds.hanBaseSec)
        XCTAssertEqual(config.zhStepDurationSec, fixture.thresholds.hanStepSec)
        XCTAssertEqual(config.enWordDurationSec, fixture.thresholds.englishSec)
        let units = lines.flatMap { MetalLongNoteEngine.resolveLineLongNoteUnits(line: $0, config: config).list }
        XCTAssertEqual(units.filter(\.isLongNote).map(\.text), fixture.thresholds.unit)
        config.zhTriggerMode = .char
        let chars = lines.flatMap { MetalLongNoteEngine.resolveLineLongNoteUnits(line: $0, config: config).list }
        XCTAssertEqual(chars.filter { $0.lang == .zh && $0.isLongNote }.map(\.text), fixture.thresholds.charHan)
    }

    func testClockRawTimeAndOffset() throws {
        let fixture = try SharedFixtures.decode("timing.json", as: TimingFixtures.self).clock
        let clock = MetalPlaybackClock(nowProvider: { 1 })
        clock.loadExternal(durationSec: fixture.duration, initialPositionSec: fixture.position)
        for (offset, expected) in zip(fixture.pausedOffsets, fixture.expectedLyricTimes) {
            clock.setTimeOffset(offset)
            XCTAssertEqual(clock.getRawTime(), fixture.position, accuracy: 1e-9)
            XCTAssertEqual(clock.getTime(), expected, accuracy: 1e-9)
        }
        clock.loadExternal(durationSec: fixture.duration, initialPositionSec: fixture.position, isPlaying: true)
        for (seconds, expected) in zip(fixture.progressionSeconds, fixture.expectedRawTimes) {
            XCTAssertEqual(clock.getRawTime(nowSec: 1 + seconds), expected, accuracy: 1e-9)
        }
    }

    func testSweepHoldWrapAndLongGap() throws {
        let fixture = try SharedFixtures.decode("timing.json", as: TimingFixtures.self).sweep
        let spans = fixture.spans.map {
            MetalSweepSpan(rowIndex: $0.rowIndex, startTime: $0.startTime, endTime: $0.endTime,
                           startX: $0.startX, endX: $0.endX, wordLength: $0.wordLength, glyphCount: $0.glyphCount)
        }
        let feather = max(MetalLongNoteConstants.lyricSweepFeatherPt, fixture.fontSize * 0.82)
        let sweep = MetalLyricSweep.build(spans: spans, feather: feather)
        XCTAssertEqual(sweep.glyphRuns, fixture.glyphRuns)
        XCTAssertEqual(sweep.runs.map(\.rowIndex), [0, 1, 1])
        for sample in fixture.samples {
            sweep.update(nowSec: sample.time)
            XCTAssertEqual(sweep.runs.count, sample.fronts.count)
            for (run, expected) in zip(sweep.runs, sample.fronts) {
                XCTAssertEqual(run.frontX, expected, accuracy: 1e-9)
            }
        }
    }

    func testOrdinaryAndEmphasisGoldenAt30_60_120Hz() throws {
        let timing = try SharedFixtures.decode("timing.json", as: TimingFixtures.self).springs
        let golden = try SharedFixtures.decode("springs-golden.json", as: SpringGolden.self)
        XCTAssertEqual(golden.rates.map(\.rate), timing.rates)
        let config = EngineConfigModel.default
        let tuning = MetalWordSpring.Tuning(config: config)

        func compare(_ measured: [Double], _ expected: [Double], _ label: String) {
            XCTAssertEqual(measured.count, expected.count)
            for (value, target) in zip(measured, expected) {
                XCTAssertEqual(value, target, accuracy: 1e-9, label)
            }
        }
        for row in golden.rates {
            XCTAssertEqual(row.ordinary.count, timing.checkpointsSec.count)
            XCTAssertEqual(row.word.map(\.name), timing.scenarios.map(\.name))
            let hz = Double(row.rate)
            let release = Int((timing.releaseOrdinarySec * hz).rounded())
            var spring = MetalOrdinaryLiftSpring()
            var tick = 0
            for (index, checkpoint) in timing.checkpointsSec.enumerated() {
                let sampleTick = Int((checkpoint * hz).rounded())
                while tick < sampleTick {
                    spring.step(target: tick < release ? 1 : 0, dt: 1 / hz)
                    tick += 1
                }
                compare([spring.value, spring.velocity], row.ordinary[index], "\(hz) Hz, t=\(checkpoint)")
            }

            for (scenario, word) in zip(timing.scenarios, row.word) {
                XCTAssertEqual(word.samples.count, timing.checkpointsSec.count)
                let lang: MetalLangTag = scenario.lang == "zh" ? .zh : .en
                let threshold = MetalLongNoteEngine.computeUnitThreshold(lang: lang, charCount: scenario.glyphCount, config: config)
                let strength = MetalLongNoteEngine.computeEmphasisFactor(lang: lang, duration: scenario.duration,
                                                                        threshold: threshold, config: config)
                let interval = MetalWordSpring.Timing(duration: scenario.duration, glyphCount: scenario.glyphCount)
                for (index, checkpoint) in timing.checkpointsSec.enumerated() {
                    let age = (checkpoint * hz).rounded() / hz
                    var values = [MetalWordSpring.sampleGlow(timing: interval, age: age, tuning: tuning, emphasisFactor: strength)]
                    for glyph in 0..<scenario.glyphCount {
                        let pose = MetalWordSpring.sampleGlyph(timing: interval, age: age, index: glyph,
                                                               tuning: tuning, emphasisFactor: strength)
                        values.append(contentsOf: [pose.expansion, pose.liftY])
                    }
                    compare(values, word.samples[index], "\(scenario.name), \(hz) Hz, t=\(age)")
                }
            }
        }
    }

    func testDirectScrollPreservesGestureDistanceAndResumes() throws {
        let scroll = MetalCascadeSpringScrollEngine()
        let lineYs = [12.0, 80, 160, 240, 320, 400, 480, 560]
        scroll.reset(lineLayoutYs: lineYs, viewportHeight: 320, totalContentHeight: 740)
        let before = try XCTUnwrap(scroll.states.first?.y)
        scroll.applyUserScroll(deltaY: 36, nowPerfSec: 1, direct: true)
        scroll.step(dtSec: 1.0 / 120, nowPerfSec: 1, activeLineIndex: 0, lineLayoutYs: lineYs,
                    config: .default, interludeFocus: nil)
        XCTAssertTrue(scroll.isBrowsing)
        XCTAssertEqual(try XCTUnwrap(scroll.states.first?.y), before - 36, accuracy: 1e-6)
        scroll.exitBrowsing(targetLineIdx: 3)
        XCTAssertFalse(scroll.isBrowsing)
        XCTAssertEqual(try XCTUnwrap(scroll.states.first?.y), before - 36, accuracy: 1e-6)
    }

    @MainActor
    func testLibraryRoundTripInTemporaryDirectory() async throws {
        try await withIsolatedStorage { directory, _ in
            let track = BuiltInDemoTracks.all[0]
            let library = LibraryStore(storageDirectory: directory)
            library.toggleFavorite(track)
            library.recordRecent(track)
            let reopened = LibraryStore(storageDirectory: directory)
            XCTAssertTrue(reopened.isFavorite(track))
            XCTAssertEqual(reopened.recent.map(\.canonicalKey), [track.canonicalKey])
            reopened.removeFavorite(track)
            XCTAssertTrue(LibraryStore(storageDirectory: directory).favorites.isEmpty)
        }
    }
}
