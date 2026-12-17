import Foundation
import XCTest

private final class FixtureBundleToken {}

enum SharedFixtures {
    static func data(_ relativePath: String) throws -> Data {
        let bundle = Bundle(for: FixtureBundleToken.self)
        let resources = try XCTUnwrap(bundle.resourceURL)
        return try Data(contentsOf: resources.appendingPathComponent("fixtures/" + relativePath))
    }

    static func decode<T: Decodable>(_ relativePath: String, as type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: data(relativePath))
    }

    static func ttml(_ file: String) throws -> String {
        try XCTUnwrap(String(data: data("ttml/" + file), encoding: .utf8))
    }
}

struct LyricFixtures: Decodable {
    struct Thresholds: Decodable {
        let hanBaseSec: Double
        let hanStepSec: Double
        let englishSec: Double
        let unit: [String]
        let charHan: [String]
    }
    struct Sample: Decodable {
        let file: String
        let lines: Int
        let syllables: Int
        let swiftSyllables: Int?
        let uniqueTokens: Int?
    }
    struct Duet: Decodable {
        let rightAligned: Int
        let backing: Int
        let inlineLineStart: Double
        let inlineTranslation: String
        let allTranslations: Int
    }
    struct Regressions: Decodable {
        let lineAndTranslation: String
        let untimedSpan: String
        let prefixed: String
        let siblingBacking: String
        let charModeText: String
        let charModeSecPerGlyph: Int
    }
    let thresholds: Thresholds
    let samples: [Sample]
    let duet: Duet
    let regressions: Regressions
}

struct TimingFixtures: Decodable {
    struct Clock: Decodable {
        let position: Double
        let duration: Double
        let pausedOffsets: [Double]
        let expectedLyricTimes: [Double]
        let progressionSeconds: [Double]
        let expectedRawTimes: [Double]
    }
    struct Sweep: Decodable {
        struct Span: Decodable {
            let rowIndex: Int
            let startTime: Double
            let endTime: Double
            let startX: Double
            let endX: Double
            let wordLength: Int
            let glyphCount: Int
        }
        struct Sample: Decodable {
            let time: Double
            let fronts: [Double]
        }
        let fontSize: Double
        let spans: [Span]
        let glyphRuns: [Int]
        let samples: [Sample]
    }
    struct Springs: Decodable {
        struct Scenario: Decodable {
            let name: String
            let lang: String
            let duration: Double
            let glyphCount: Int
        }
        let rates: [Int]
        let checkpointsSec: [Double]
        let releaseOrdinarySec: Double
        let scenarios: [Scenario]
    }
    let clock: Clock
    let sweep: Sweep
    let springs: Springs
}

struct SpringGolden: Decodable {
    struct Rate: Decodable {
        struct Word: Decodable {
            let name: String
            let samples: [[Double]]
        }
        let rate: Int
        let ordinary: [[Double]]
        let word: [Word]
    }
    let rates: [Rate]
}

func withIsolatedStorage<T>(
    _ body: @MainActor (URL, UserDefaults) async throws -> T
) async throws -> T {
    let name = "com.glowmusic.tests." + UUID().uuidString
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer {
        defaults.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(at: folder)
    }
    return try await body(folder, defaults)
}
