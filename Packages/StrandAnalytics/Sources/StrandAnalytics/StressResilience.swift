import Foundation

// StressResilience.swift — a two-week read of how well the wearer absorbs daytime stress.
//
// Oura's "Resilience" asks the same question from the same three angles, and this is an independent,
// transparent version of it built on `AutonomicStress` days:
//
//   • DAYTIME BALANCE — restorative time against stressed time, per scored day.
//   • OVERNIGHT RECOVERY — nightly HRV (ln) over the window against the wearer's own earlier nights.
//   • BOUNCE-BACK — how quickly stress episodes settled back to relaxed.
//
// Each component is 0–1 (0.5 = neutral), weighted 0.4 / 0.4 / 0.2 and scaled to 0–100. Bounce-back is
// left out (and the weights renormalised) when the window had no settled episode, so a calm fortnight is
// not marked down for lacking stress to recover from. The weights and cut points are a heuristic, not a
// validated scale: this is a personal trend, not a clinical measure, and it is never fed into recovery,
// Charge or Body Age (those already read overnight HRV and resting HR, which would double-count them).
public enum StressResilience {

    public static let windowDays = 14
    /// Scored days the window needs before a score is shown.
    public static let minDays = 5
    /// Earlier nights needed before overnight recovery is judged against them rather than read neutral.
    public static let minReferenceNights = 7
    public static let weightBalance = 0.4, weightOvernight = 0.4, weightBounce = 0.2
    /// Settle time that earns full bounce-back marks, and the time at which it earns none.
    public static let bestSettleMinutes = 15.0, worstSettleMinutes = 120.0
    /// Logistic steepness mapping the mean ln-HRV z onto 0–1.
    public static let overnightSteepness = 1.5

    public struct Day: Equatable, Sendable {
        public let stressedMinutes: Int
        public let restorativeMinutes: Int
        public let scoredMinutes: Int
        public let medianSettleMinutes: Double?
        /// That night's HRV (RMSSD, ms), nil when there was no reading.
        public let nightlyHRV: Double?
        public init(stressedMinutes: Int, restorativeMinutes: Int, scoredMinutes: Int,
                    medianSettleMinutes: Double?, nightlyHRV: Double?) {
            self.stressedMinutes = stressedMinutes; self.restorativeMinutes = restorativeMinutes
            self.scoredMinutes = scoredMinutes; self.medianSettleMinutes = medianSettleMinutes
            self.nightlyHRV = nightlyHRV
        }

        /// Convenience: one `AutonomicStress` day plus that night's HRV.
        public init(_ r: AutonomicStress.Result, nightlyHRV: Double?) {
            self.init(stressedMinutes: r.minutes[.stressed] ?? 0,
                      restorativeMinutes: r.minutes[.restorative] ?? 0,
                      scoredMinutes: r.scoredMinutes, medianSettleMinutes: r.medianSettleMinutes,
                      nightlyHRV: nightlyHRV)
        }
    }

    public enum Level: String, Equatable, Sendable, CaseIterable {
        case limited, adequate, solid, strong, exceptional

        public static func forScore(_ s: Double) -> Level {
            if s < 30 { return .limited }
            if s < 45 { return .adequate }
            if s < 60 { return .solid }
            if s < 75 { return .strong }
            return .exceptional
        }
    }

    public struct Result: Equatable, Sendable {
        public let score: Double
        public let level: Level
        public let daytimeBalance: Double
        public let overnightRecovery: Double
        /// nil when no episode settled inside the window.
        public let bounceBack: Double?
        public let daysUsed: Int
        /// False when there were too few earlier nights and overnight recovery read neutral.
        public let overnightReferenced: Bool
    }

    /// - Parameters:
    ///   - days: the window, oldest → newest (only the last `windowDays` are read).
    ///   - referenceNightlyHRV: nightly HRV from the nights BEFORE the window (e.g. the previous 30–60).
    public static func compute(days: [Day], referenceNightlyHRV: [Double]) -> Result? {
        let window = Array(days.suffix(windowDays))
        let scoredDays = window.filter { $0.scoredMinutes >= AutonomicStress.minVerdictMinutes }
        guard scoredDays.count >= minDays else { return nil }

        let balance = scoredDays.map { d -> Double in
            0.5 + 0.5 * Double(d.restorativeMinutes - d.stressedMinutes) / Double(d.scoredMinutes)
        }.reduce(0, +) / Double(scoredDays.count)

        let ref = referenceNightlyHRV.filter { $0.isFinite && $0 > 0 }.map { log($0) }
        let nights = window.compactMap(\.nightlyHRV).filter { $0.isFinite && $0 > 0 }.map { log($0) }
        var overnight = 0.5
        var referenced = false
        if ref.count >= minReferenceNights, !nights.isEmpty {
            let m = ref.reduce(0, +) / Double(ref.count)
            let sd = (ref.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(ref.count)).squareRoot()
            let spread = max(sd, 0.05)
            let z = nights.map { ($0 - m) / spread }.reduce(0, +) / Double(nights.count)
            overnight = 1 / (1 + exp(-overnightSteepness * z))
            referenced = true
        }

        let settle = AutonomicStress.median(window.compactMap(\.medianSettleMinutes))
        let bounce = settle.map {
            min(max(1 - ($0 - bestSettleMinutes) / (worstSettleMinutes - bestSettleMinutes), 0), 1)
        }

        var num = weightBalance * balance + weightOvernight * overnight
        var den = weightBalance + weightOvernight
        if let bounce { num += weightBounce * bounce; den += weightBounce }
        let score = min(max(num / den * 100, 0), 100)
        return Result(score: score, level: .forScore(score), daytimeBalance: balance,
                      overnightRecovery: overnight, bounceBack: bounce, daysUsed: scoredDays.count,
                      overnightReferenced: referenced)
    }
}
