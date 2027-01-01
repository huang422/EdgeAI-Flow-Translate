import XCTest
@testable import FlowTranslateCore

final class TranslationRouteTests: XCTestCase {

    private func models(_ fast: TranslationRoute.Availability, _ accurate: TranslationRoute.Availability)
        -> [TranslationRoute.Model?]? {
        TranslationRoute(source: "en", target: "zh-Hant", fast: fast, accurate: accurate).map { [$0.live, $0.final] }
    }

    func testBothModelsMakeTwoSpeeds() {
        XCTAssertEqual(models(.installed, .installed), [.fast, .accurate])
        XCTAssertEqual(models(.downloadable, .installed), [.fast, .accurate])
    }

    func testWithoutAnInstalledAccurateModelTheFastOneDoesBoth() {
        for accurate in [TranslationRoute.Availability.downloadable, .unsupported] {
            XCTAssertEqual(models(.installed, accurate), [.fast, .fast])
            XCTAssertEqual(models(.downloadable, accurate), [.fast, .fast])
        }
    }

    func testTheAccurateModelNeverTranslatesLiveText() {
        XCTAssertEqual(models(.unsupported, .installed), [nil, .accurate])
        XCTAssertEqual(models(.unsupported, .downloadable), [nil, .accurate])
    }

    func testAnUnsupportedPairHasNoRoute() {
        XCTAssertNil(models(.unsupported, .unsupported))
    }

    func testOlderSystemsUseOneModel() {
        let route = TranslationRoute(system: "en", target: "zh-Hant")
        XCTAssertEqual(route.first, .system)
        XCTAssertEqual(route.final, .system)
        XCTAssertFalse(route.isTwoSpeed)
    }

    // MARK: - Pause after a failure

    func testGateRestsAfterAFailureAndDoublesUpToEightMinutes() {
        var gate = AccurateModelGate(), now: TimeInterval = 0
        XCTAssertTrue(gate.isOpen(at: now))
        for pause in [60.0, 120, 240, 480, 480] {
            gate.record(characters: 0, seconds: 6, at: now)
            XCTAssertFalse(gate.isOpen(at: now + pause - 0.1))
            now += pause
            XCTAssertTrue(gate.isOpen(at: now))
        }
        gate.record(characters: 30, seconds: 1.2, at: now)
        gate.record(characters: 0, seconds: 6, at: now)
        XCTAssertTrue(gate.isOpen(at: now + 60))
    }

    func testOnlyAnUnusuallySlowAnswerClosesTheGate() {
        // The slowest answers in real use, and the same sentences just past the limit.
        for (characters, usual, slow) in [(7, 0.9, 2.0), (43, 2.08, 4.2), (71, 3.2, 5.1)] {
            var gate = AccurateModelGate()
            gate.record(characters: 20, seconds: 1, at: 0)
            gate.record(characters: characters, seconds: usual, at: usual + 1)
            XCTAssertTrue(gate.isOpen(at: usual + 1))
            gate.record(characters: characters, seconds: slow, at: usual + slow + 2)
            XCTAssertFalse(gate.isOpen(at: usual + slow + 2))
        }
    }

    func testLoadingTheModelAgainIsNotSlow() {
        // The first sentence of a meeting, then one after a pause: both load the model.
        var gate = AccurateModelGate()
        for end in [10.0, 40] {
            gate.record(characters: 12, seconds: 2.28, at: end)
            XCTAssertTrue(gate.isOpen(at: end))
        }
        // Right after that, the same time is too long.
        gate.record(characters: 12, seconds: 2.28, at: 43)
        XCTAssertFalse(gate.isOpen(at: 43))
    }
}
