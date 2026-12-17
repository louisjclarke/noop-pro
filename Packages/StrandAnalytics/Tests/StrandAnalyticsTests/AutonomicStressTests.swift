import XCTest
import WhoopProtocol
@testable import StrandAnalytics

/// Synthetic days for `AutonomicStress`. Every check that matters is made against a VARYING input
/// (several injected stress sizes, the same HR with and without motion, the same HR with and without an
/// HRV drop), not one matched value, per the repository's rule for physiological signals.
final class AutonomicStressTests: XCTestCase {

    // MARK: Synthetic day builder

    /// Deterministic generator so the tests never flake.
    struct LCG {
        var s: UInt64
        mutating func next() -> Double {
            s = s &* 6364136223846793005 &+ 1442695040888963407
            return Double(s >> 11) / Double(1 << 53)
        }
        /// Roughly normal (Irwin–Hall sum of twelve uniforms).
        mutating func normal(_ sd: Double) -> Double {
            var sum = 0.0
            for _ in 0..<12 { sum += next() }
            return (sum - 6.0) * sd
        }
    }

    /// One stretch of the day: [start, end) in seconds after local midnight.
    struct Segment {
        let start: Int, end: Int
        var dHR: Double = 0
        var motion: Double = 0.05
        var rmssdFactor: Double = 1
    }

    static let h = 3600

    /// 06:00–22:00 at 1 Hz on day 0 (UTC, tz 0). Base HR 65, rest motion 0.05 g, RMSSD ≈ 45 ms.
    static func day(_ segments: [Segment], gravity: Bool = true, bankedRR: Bool = false,
                    seed: UInt64 = 7) -> (hr: [HRSample], rr: [RRInterval], g: [GravitySample]) {
        var rng = LCG(s: seed)
        let start = 6 * h, end = 22 * h
        func seg(_ t: Int) -> Segment {
            segments.last { t >= $0.start && t < $0.end } ?? Segment(start: 0, end: 0)
        }
        var hr: [HRSample] = []
        var g: [GravitySample] = []
        hr.reserveCapacity(end - start)
        for t in start..<end {
            let s = seg(t)
            hr.append(HRSample(ts: t, bpm: Int((65 + s.dHR + rng.normal(2.0)).rounded())))
            if gravity {
                // Alternating x makes `activitySeries` read exactly `motion` g per record.
                g.append(GravitySample(ts: t, x: t % 2 == 0 ? 0 : s.motion, y: 0, z: 1))
            }
        }
        var rr: [RRInterval] = []
        var tf = Double(start)
        var bankTs = start
        var inRecord = 0
        while tf < Double(end) {
            let s = seg(Int(tf))
            let meanRR = 60_000 / (65 + s.dHR)
            let ms = max(300, meanRR + rng.normal(45 * s.rmssdFactor / 2.0.squareRoot()))
            let ts: Int
            if bankedRR {
                // A banked record: ten beats stamped on one coarse timestamp.
                if inRecord == 0 { bankTs = Int(tf) }
                ts = bankTs
                inRecord = (inRecord + 1) % 10
            } else {
                ts = Int(tf)
            }
            rr.append(RRInterval(ts: ts, rrMs: Int(ms.rounded())))
            tf += ms / 1000
        }
        return (hr, rr, g)
    }

    static func analyze(_ d: (hr: [HRSample], rr: [RRInterval], g: [GravitySample]),
                        floor: Double? = nil) -> AutonomicStress.Result {
        AutonomicStress.analyze(hr: d.hr, rr: d.rr, gravity: d.g, tzOffsetSeconds: 0, personalFloorHR: floor)
    }

    static func epochs(_ r: AutonomicStress.Result, from: Int, to: Int) -> [AutonomicStress.Epoch] {
        r.epochs.filter { $0.startTs >= from && $0.startTs < to }
    }

    static func meanLevel(_ es: [AutonomicStress.Epoch]) -> Double {
        let l = es.compactMap(\.level)
        return l.reduce(0, +) / Double(max(l.count, 1))
    }

    // MARK: Engine

    func testEmptyInputIsEmpty() {
        XCTAssertEqual(AutonomicStress.analyze(hr: [], rr: []), .empty)
    }

    func testCalmDeskDayReadsCalm() {
        let r = Self.analyze(Self.day([]))
        XCTAssertEqual(r.epochs.count, 64)                       // 16 waking hours × 4
        XCTAssertTrue(r.episodes.isEmpty)
        XCTAssertEqual(r.minutes[.stressed] ?? 0, 0)
        XCTAssertNotEqual(r.verdict, .stressful)
        XCTAssertFalse(r.sustained)
        XCTAssertEqual(r.calmFloorHR ?? 0, 65, accuracy: 1.5)
        XCTAssertGreaterThan(r.hrvCoverage, 0.5, "beat-accurate still epochs should use HRV")
    }

    /// Three rest-time stress responses of different size must come out graded and in order.
    func testTracksGradedStressSizes() {
        let h = Self.h
        let r = Self.analyze(Self.day([
            Segment(start: 9 * h, end: 10 * h, dHR: 8),
            Segment(start: 13 * h, end: 14 * h, dHR: 18),
            Segment(start: 17 * h, end: 18 * h, dHR: 28),
        ]))
        let small = Self.meanLevel(Self.epochs(r, from: 9 * h, to: 10 * h))
        let mid = Self.meanLevel(Self.epochs(r, from: 13 * h, to: 14 * h))
        let big = Self.meanLevel(Self.epochs(r, from: 17 * h, to: 18 * h))
        let calm = Self.meanLevel(Self.epochs(r, from: 7 * h, to: 8 * h))
        XCTAssertLessThan(calm, small)
        XCTAssertLessThan(small, mid)
        XCTAssertLessThan(mid, big)
        XCTAssertTrue(Self.epochs(r, from: 9 * h, to: 10 * h).allSatisfy { $0.state == .engaged || $0.state == .relaxed })
        XCTAssertTrue(Self.epochs(r, from: 13 * h, to: 14 * h).allSatisfy { $0.state == .stressed })
        XCTAssertTrue(Self.epochs(r, from: 17 * h, to: 18 * h).allSatisfy { $0.state == .stressed })
        XCTAssertEqual(r.episodes.count, 2)
        XCTAssertEqual(r.episodes.first?.minutes, 60)
        XCTAssertNotNil(r.episodes.first?.settleMinutes)
        XCTAssertGreaterThan(r.episodes[1].peakLevel, r.episodes[0].peakLevel)
    }

    func testExerciseIsActiveNotStress() {
        let h = Self.h
        let r = Self.analyze(Self.day([Segment(start: 12 * h, end: 13 * h, dHR: 35, motion: 0.35,
                                               rmssdFactor: 0.4)]))
        let walk = Self.epochs(r, from: 12 * h, to: 13 * h)
        XCTAssertTrue(walk.allSatisfy { $0.state == .active })
        XCTAssertTrue(walk.allSatisfy { $0.level == nil })
        XCTAssertTrue(r.episodes.isEmpty)
    }

    func testRecoveryAfterExerciseIsHeldBack() {
        let h = Self.h
        let r = Self.analyze(Self.day([
            Segment(start: 12 * h, end: 13 * h, dHR: 35, motion: 0.35),
            Segment(start: 13 * h, end: 13 * h + 900, dHR: 15),   // HR still coming down, wrist still
        ]))
        XCTAssertEqual(Self.epochs(r, from: 13 * h, to: 13 * h + 900).first?.state, .recovering)
    }

    /// The SAME heart-rate rise reads as stress when the wrist is still and as metabolic when the wrist
    /// shows light activity: the correction the hourly engine's on/off mask cannot make.
    func testLightActivityExplainsHeartRate() {
        let h = Self.h
        // Light activity across the afternoon gives the slope fit something to learn from.
        let busy: [Segment] = (0..<6).map {
            Segment(start: (14 + $0) * h, end: (14 + $0) * h + 1800, dHR: 10, motion: 0.13)
        }
        let moving = Self.analyze(Self.day(busy))
        let still = Self.analyze(Self.day(busy.map {
            Segment(start: $0.start, end: $0.end, dHR: $0.dHR, motion: 0.05)
        }))
        let movingLevel = Self.meanLevel(busy.flatMap { Self.epochs(moving, from: $0.start, to: $0.end) })
        let stillLevel = Self.meanLevel(busy.flatMap { Self.epochs(still, from: $0.start, to: $0.end) })
        XCTAssertTrue(moving.slopeFitted)
        XCTAssertLessThan(movingLevel, AutonomicStress.engagedFrom)
        XCTAssertGreaterThan(stillLevel, movingLevel + 0.2)
    }

    /// Same HR, one afternoon with HRV halved at rest: that afternoon must read higher.
    func testRestingHRVDropRaisesLevel() {
        let h = Self.h
        let control = Self.analyze(Self.day([]))
        let dropped = Self.analyze(Self.day([Segment(start: 15 * h, end: 16 * h, rmssdFactor: 0.45)]))
        let c = Self.meanLevel(Self.epochs(control, from: 15 * h, to: 16 * h))
        let d = Self.meanLevel(Self.epochs(dropped, from: 15 * h, to: 16 * h))
        XCTAssertGreaterThan(d, c + 0.2)
        XCTAssertTrue(Self.epochs(dropped, from: 15 * h, to: 16 * h).allSatisfy { $0.hrvShare > 0.3 })
    }

    /// Banked beats (one timestamp per record) must never reach the score.
    func testBankedBeatsAreRefused() {
        let r = Self.analyze(Self.day([], bankedRR: true))
        XCTAssertEqual(r.hrvCoverage, 0)
        XCTAssertTrue(r.epochs.allSatisfy { $0.rmssd == nil })
        XCTAssertFalse(r.epochs.isEmpty)
    }

    /// Without gravity: no slope, no exercise state, no HRV (stillness is unknown), HR still scored.
    func testNoGravityFallsBackToHeartRateOnly() {
        let r = Self.analyze(Self.day([Segment(start: 13 * Self.h, end: 14 * Self.h, dHR: 20)], gravity: false))
        XCTAssertFalse(r.slopeFitted)
        XCTAssertEqual(r.hrvCoverage, 0)
        XCTAssertTrue(Self.epochs(r, from: 13 * Self.h, to: 14 * Self.h).allSatisfy { $0.state == .stressed })
    }

    func testPersonalFloorIsUsed() {
        let r = Self.analyze(Self.day([]), floor: 50)
        XCTAssertTrue(r.usedPersonalFloor)
        XCTAssertEqual(r.calmFloorHR, 50)
        // A 65 bpm day against a 50 bpm floor is a full +15 bpm: the validated HIGH anchor.
        XCTAssertGreaterThan(r.dayMean ?? 0, AutonomicStress.stressedFrom - 0.3)
    }

    func testSustainedTrailingRun() {
        let h = Self.h
        let r = Self.analyze(Self.day([Segment(start: 20 * h, end: 22 * h, dHR: 25)]))
        XCTAssertTrue(r.sustained)
        XCTAssertEqual(r.sustainedEpochs, 8)
        XCTAssertNil(r.episodes.last?.settleMinutes, "the day ended before it settled")
    }

    func testStateCutPointsMatchTheValidatedAnchor() {
        // +15 bpm of excess HR, no HRV term, lands exactly on the stressed floor.
        let sigma = DaytimeStress.marginToSigma(marginBPM: AutonomicStress.highMarginBPM,
                                                atBand: AutonomicStress.stressedFrom)
        XCTAssertEqual(DaytimeStress.squash(15 / sigma), AutonomicStress.stressedFrom, accuracy: 1e-9)
        XCTAssertEqual(AutonomicStress.State.forLevel(1.5), .relaxed)
        XCTAssertEqual(AutonomicStress.State.forLevel(1.0), .restorative)
        XCTAssertEqual(AutonomicStress.State.forLevel(1.9), .engaged)
        XCTAssertEqual(AutonomicStress.State.forLevel(2.0), .stressed)
    }

    // MARK: Resilience

    static func rDay(stressed: Int, restorative: Int, scored: Int = 600, settle: Double? = nil,
                     hrv: Double? = 50) -> StressResilience.Day {
        StressResilience.Day(stressedMinutes: stressed, restorativeMinutes: restorative, scoredMinutes: scored,
                             medianSettleMinutes: settle, nightlyHRV: hrv)
    }

    func testResilienceNeedsEnoughDays() {
        let days = (0..<4).map { _ in Self.rDay(stressed: 30, restorative: 30) }
        XCTAssertNil(StressResilience.compute(days: days, referenceNightlyHRV: Array(repeating: 50, count: 30)))
    }

    func testResilienceNeutralWeekReadsMiddle() {
        let days = (0..<14).map { _ in Self.rDay(stressed: 60, restorative: 60) }
        let r = StressResilience.compute(days: days, referenceNightlyHRV: Array(repeating: 50, count: 30))!
        XCTAssertEqual(r.daytimeBalance, 0.5, accuracy: 1e-9)
        XCTAssertEqual(r.overnightRecovery, 0.5, accuracy: 1e-6)
        XCTAssertNil(r.bounceBack)
        XCTAssertEqual(r.score, 50, accuracy: 1e-6)
        XCTAssertEqual(r.level, .solid)
    }

    func testResilienceTracksBetterAndWorseFortnights() {
        let ref = (0..<30).map { 45 + Double($0 % 5) * 2 }
        let good = (0..<14).map { _ in Self.rDay(stressed: 20, restorative: 120, settle: 15, hrv: 58) }
        let poor = (0..<14).map { _ in Self.rDay(stressed: 180, restorative: 10, settle: 120, hrv: 38) }
        let mid = (0..<14).map { _ in Self.rDay(stressed: 60, restorative: 60, settle: 60, hrv: 49) }
        let g = StressResilience.compute(days: good, referenceNightlyHRV: ref)!
        let p = StressResilience.compute(days: poor, referenceNightlyHRV: ref)!
        let m = StressResilience.compute(days: mid, referenceNightlyHRV: ref)!
        XCTAssertLessThan(p.score, m.score)
        XCTAssertLessThan(m.score, g.score)
        XCTAssertEqual(p.level, .limited)
        XCTAssertEqual(g.level, .exceptional)
        XCTAssertTrue(g.overnightReferenced)
    }

    func testResilienceWithoutReferenceReadsOvernightNeutral() {
        let days = (0..<7).map { _ in Self.rDay(stressed: 10, restorative: 100, hrv: 80) }
        let r = StressResilience.compute(days: days, referenceNightlyHRV: [])!
        XCTAssertFalse(r.overnightReferenced)
        XCTAssertEqual(r.overnightRecovery, 0.5)
    }

    func testResilienceDayFromEngineResult() {
        let h = Self.h
        let res = Self.analyze(Self.day([Segment(start: 13 * h, end: 14 * h, dHR: 20)]))
        let d = StressResilience.Day(res, nightlyHRV: 50)
        XCTAssertEqual(d.stressedMinutes, 60)
        XCTAssertEqual(d.scoredMinutes, res.scoredMinutes)
        XCTAssertEqual(d.nightlyHRV, 50)
    }
}
