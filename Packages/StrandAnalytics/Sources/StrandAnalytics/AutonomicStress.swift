import Foundation
import WhoopProtocol

// AutonomicStress.swift — NOOP Pro's second-generation daytime stress engine.
//
// Same 0–3 scale and the same validated "+15 bpm over the calm floor reads HIGH" anchor as
// `DaytimeStress`, but scored on 15-minute epochs with four changes aimed at the places the hourly
// engine is known to be wrong:
//
//   1. METABOLIC CORRECTION instead of an on/off motion mask. The hourly engine masks an hour only
//      when 30 % of it was walking; anything gentler (pottering, cooking, a slow stroll) still raises
//      HR and is read as stress. Here each epoch's HR is compared to the HR this person runs at THAT
//      activity level: a calm floor plus a personal HR-per-g slope fitted from the day's own still
//      and lightly active epochs, taken at the calm end (lower quartile) so a stressful afternoon
//      cannot teach the model that high HR is normal. What is left, the "additional heart rate", is
//      the classic ambulatory marker of psychological load (Myrtek et al. 2004; Verkuil et al. 2016).
//   2. HRV ONLY WHERE IT CAN BE TRUSTED. `DaytimeStress` keeps daytime RMSSD out of the score because
//      off-wrist R-R is artifact-dominated. This engine lets an epoch's RMSSD in only when the epoch is
//      STILL (wrist motion near the day's rest level), the beats are beat-accurate rather than a banked
//      record decomposition (`HRVAnalyzer.beatValuesAreTrustworthy`), the stream is not over-counted
//      (`successiveDiffIsTrustworthy`), most beats survived cleaning, and there are enough of them. It
//      is scored in ln-RMSSD against the day's HR-calm still epochs with a robust (MAD) spread and a
//      0.25 ln-unit floor, clipped at ±3, at HALF the weight of the HR term and scaled by quality.
//   3. FOUR STATES, not three bands: restorative / relaxed / engaged / stressed, plus honest
//      non-scores for exercise, post-exercise recovery and missing data.
//   4. EPISODES AND BOUNCE-BACK: contiguous stressed runs, how long each took to settle, and a day
//      verdict, which is what `StressResilience` builds on.
//
// Purely additive: nothing here changes `DaytimeStress`, the daily stress score, Charge, Effort, Rest
// or Body Age. Approximate and non-clinical; an epoch without enough signal is reported, never guessed.
public enum AutonomicStress {

    // MARK: - Tunables

    /// Scored unit, in seconds (15 minutes, the grain Oura's daytime stress graph uses).
    public static let epochSeconds: Int = 900
    /// HR samples an epoch needs before its mean is trusted (5 minutes at 1 Hz).
    public static let minEpochHRSamples: Int = 300
    /// Waking window on the local clock, the same 06:00–22:00 `DaytimeStress` uses.
    public static let wakingStartHour: Int = DaytimeStress.wakingStartHour
    public static let wakingEndHour: Int = DaytimeStress.wakingEndHour

    /// An epoch at least this fraction ambulatory (above `WorkoutDetector.motionThreshold`) is exercise.
    public static let exerciseActiveFraction: Double = 0.5
    /// After an exercise epoch, up to this many epochs are held as post-exercise recovery while their
    /// excess HR is still above `recoveryExcessBPM`.
    public static let recoveryEpochs: Int = 2
    public static let recoveryExcessBPM: Double = 8.0

    /// The validated HIGH margin carried over from `DaytimeStress`: +15 bpm of excess HR reads 2.0.
    public static let highMarginBPM: Double = DaytimeStress.baselineRelativeHighMarginBPM
    /// HR-per-g slope bounds and the fallback used when the day has too few lightly active epochs to
    /// fit one. 80 bpm/g ≈ +25 bpm for a 0.3 g walk, the codebase's walking range.
    public static let slopeMinBPMPerG: Double = 20
    public static let slopeMaxBPMPerG: Double = 150
    public static let slopeDefaultBPMPerG: Double = 80
    /// Minimum activity above the rest level (g) for an epoch to inform the slope fit.
    public static let slopeMinActivityDelta: Double = 0.02
    /// Epochs needed before the slope (or the HRV reference) is fitted from the day.
    public static let minFitEpochs: Int = 4

    /// HRV term weight relative to the HR term (before quality scaling).
    public static let hrvWeight: Double = 0.5
    /// Floor on the ln-RMSSD spread: 0.25 ln units is roughly a 25 % change, about one typical
    /// day-to-day SD, so tiny spreads on very regular days cannot turn noise into large z-scores.
    public static let minLnRMSSDSpread: Double = 0.25
    public static let maxHRVZ: Double = 3.0
    /// Clean beats an epoch needs before its RMSSD is used, and the beat count that earns full quality.
    public static let minHRVBeats: Int = 120
    public static let fullQualityBeats: Int = 400
    /// Share of beats that must survive cleaning.
    public static let minCleanFraction: Double = 0.7
    /// Stillness for HRV: ambulatory share below this, mean motion within `stillActivityDelta` of rest.
    public static let stillActiveFraction: Double = 0.1
    public static let stillActivityDelta: Double = 0.04
    /// An epoch's excess HR must be within this of zero for it to help define the calm HRV reference.
    public static let calmReferenceExcessBPM: Double = 5.0

    /// State cut points on the 0–3 scale. Relaxed spans the 1.5 baseline; engaged starts ≈ +7 bpm of
    /// excess HR, stressed at the validated +15 bpm (2.0, the shared HIGH band floor).
    public static let restorativeBelow: Double = 1.2
    public static let engagedFrom: Double = 1.75
    public static let stressedFrom: Double = DaytimeStress.highBandFloor

    /// Stressed epochs in a row that make an episode (30 min) and a sustained flag (45 min, trailing).
    public static let minEpisodeEpochs: Int = 2
    public static let sustainedEpochs: Int = 3
    /// Scored minutes a day needs before it gets a verdict.
    public static let minVerdictMinutes: Int = 120

    // MARK: - Output

    public enum State: String, Equatable, Sendable, CaseIterable {
        case restorative, relaxed, engaged, stressed
        /// Exercise: not scored, HR is metabolic.
        case active
        /// The epochs just after exercise while HR is still coming down.
        case recovering
        /// Not enough heart rate to score.
        case noData

        public var isScored: Bool {
            switch self {
            case .restorative, .relaxed, .engaged, .stressed: return true
            case .active, .recovering, .noData: return false
            }
        }

        public static func forLevel(_ level: Double) -> State {
            if level < AutonomicStress.restorativeBelow { return .restorative }
            if level < AutonomicStress.engagedFrom { return .relaxed }
            if level < AutonomicStress.stressedFrom { return .engaged }
            return .stressed
        }
    }

    public struct Epoch: Equatable, Sendable {
        /// Wall-clock unix seconds at the start of the epoch.
        public let startTs: Int
        /// Local minute of day (0–1439) at the start of the epoch.
        public let localMinute: Int
        public let state: State
        /// 0–3 level, nil unless scored.
        public let level: Double?
        public let meanHR: Double?
        /// HR the activity level explains (calm floor + slope × activity), nil without HR.
        public let expectedHR: Double?
        /// meanHR − expectedHR, nil without HR.
        public let excessHR: Double?
        /// RMSSD when it passed every trust gate and was used, else nil.
        public let rmssd: Double?
        /// 0–1 quality the HRV term was weighted by (0 when unused).
        public let hrvQuality: Double
        /// Mean wrist activity (g, L2 change between records), nil without gravity.
        public let activity: Double?
        /// Share of the raw score from HRV, 0–1 (0 when HRV was not used). For "what drove this".
        public let hrvShare: Double

        public init(startTs: Int, localMinute: Int, state: State, level: Double?, meanHR: Double?,
                    expectedHR: Double?, excessHR: Double?, rmssd: Double?, hrvQuality: Double,
                    activity: Double?, hrvShare: Double) {
            self.startTs = startTs; self.localMinute = localMinute; self.state = state
            self.level = level; self.meanHR = meanHR; self.expectedHR = expectedHR
            self.excessHR = excessHR; self.rmssd = rmssd; self.hrvQuality = hrvQuality
            self.activity = activity; self.hrvShare = hrvShare
        }
    }

    public struct Episode: Equatable, Sendable {
        public let startTs: Int
        /// Wall-clock end (exclusive).
        public let endTs: Int
        public let peakLevel: Double
        public let meanLevel: Double
        /// Mean excess HR across the episode (bpm).
        public let meanExcessHR: Double
        /// Minutes from the episode's end until the first relaxed-or-better epoch, nil if the day ended
        /// (or ran out of scored epochs) first.
        public let settleMinutes: Int?
        public var minutes: Int { (endTs - startTs) / 60 }
    }

    public enum Verdict: String, Equatable, Sendable {
        case restored, balanced, stressful, insufficient
    }

    public struct Result: Equatable, Sendable {
        public let epochs: [Epoch]
        public let episodes: [Episode]
        public let minutes: [State: Int]
        public let verdict: Verdict
        /// 0–100: the mean of how far each scored epoch sat above the 1.5 baseline, as a share of the
        /// way to 3. 0 = never above baseline.
        public let load: Double?
        /// Mean level over scored epochs.
        public let dayMean: Double?
        /// Trailing stressed run (epochs) when it is at least `sustainedEpochs`, else 0.
        public let sustainedEpochs: Int
        /// Calm floor (bpm) and HR-per-g slope the day was scored against.
        public let calmFloorHR: Double?
        public let slopeBPMPerG: Double
        /// Whether the slope was fitted from the day (false: default or no gravity).
        public let slopeFitted: Bool
        /// Share of scored epochs whose HRV passed every gate and contributed.
        public let hrvCoverage: Double
        /// Whether the floor came from the caller's personal baseline rather than the day.
        public let usedPersonalFloor: Bool

        public var scoredMinutes: Int {
            State.allCases.filter(\.isScored).reduce(0) { $0 + (minutes[$1] ?? 0) }
        }
        public var sustained: Bool { sustainedEpochs > 0 }
        /// Median minutes the day's episodes took to settle, nil without a settled episode.
        public var medianSettleMinutes: Double? {
            AutonomicStress.median(episodes.compactMap { $0.settleMinutes.map(Double.init) })
        }

        public static let empty = Result(epochs: [], episodes: [], minutes: [:], verdict: .insufficient,
                                         load: nil, dayMean: nil, sustainedEpochs: 0, calmFloorHR: nil,
                                         slopeBPMPerG: AutonomicStress.slopeDefaultBPMPerG, slopeFitted: false,
                                         hrvCoverage: 0, usedPersonalFloor: false)
    }

    // MARK: - Public API

    /// Score one local day.
    ///
    /// - Parameters:
    ///   - hr / rr / gravity: the day's streams, any order. Empty gravity disables the metabolic slope
    ///     and the exercise and stillness gates (HRV is then never used, since stillness is unknowable).
    ///   - tzOffsetSeconds: seconds east of UTC, for the waking window and labels.
    ///   - personalFloorHR: a personal daytime calm floor (e.g. the `daytime_hr` rolling baseline). When
    ///     nil the floor is the day's own lower-quintile HR across its stiller epochs.
    public static func analyze(hr: [HRSample], rr: [RRInterval], gravity: [GravitySample] = [],
                               tzOffsetSeconds: Int = 0, personalFloorHR: Double? = nil) -> Result {
        guard !hr.isEmpty else { return .empty }

        // 1) Bucket everything into epochs keyed by LOCAL epoch start.
        func key(_ ts: Int) -> Int { DaytimeStress.floorDiv(ts + tzOffsetSeconds, epochSeconds) * epochSeconds }
        var hrBy: [Int: [Double]] = [:]
        for s in hr { hrBy[key(s.ts), default: []].append(Double(s.bpm)) }
        var rrBy: [Int: [RRInterval]] = [:]
        for s in rr { rrBy[key(s.ts), default: []].append(s) }
        var actBy: [Int: (sum: Double, active: Int, n: Int)] = [:]
        let hasGravity = !gravity.isEmpty
        if hasGravity {
            for p in WorkoutDetector.activitySeries(gravity) {
                var e = actBy[key(p.ts)] ?? (0, 0, 0)
                e.sum += p.intensity
                e.n += 1
                if p.intensity > WorkoutDetector.motionThreshold { e.active += 1 }
                actBy[key(p.ts)] = e
            }
        }

        struct Raw {
            let local: Int
            let meanHR: Double?
            let activity: Double?
            let activeFrac: Double
            let hrv: (rmssd: Double, quality: Double)?
        }
        var raws: [Raw] = []
        for local in hrBy.keys.sorted() where isWaking(local) {
            let hrs = hrBy[local] ?? []
            let meanHR = hrs.count >= minEpochHRSamples ? hrs.reduce(0, +) / Double(hrs.count) : nil
            var activity: Double? = nil
            var activeFrac: Double = 0
            if let act = actBy[local], act.n > 0 {
                let count = Double(act.n)
                activity = act.sum / count
                activeFrac = Double(act.active) / count
            }
            raws.append(Raw(local: local, meanHR: meanHR, activity: activity, activeFrac: activeFrac,
                            hrv: trustedHRV(rrBy[local] ?? [])))
        }
        guard raws.contains(where: { $0.meanHR != nil }) else { return .empty }

        // 2) Rest level, calm floor and slope, from non-exercise epochs with HR.
        let exercise: (Raw) -> Bool = { hasGravity && $0.activeFrac >= exerciseActiveFraction }
        let candidates = raws.filter { $0.meanHR != nil && !exercise($0) }
        let acts = candidates.compactMap(\.activity).sorted()
        let rest = acts.isEmpty ? 0 : DaytimeStress.quantile(acts, 0.25)
        let stillCut = acts.isEmpty ? Double.infinity : DaytimeStress.quantile(acts, 0.5)

        let floor: Double
        if let personalFloorHR, personalFloorHR.isFinite, personalFloorHR > 0 {
            floor = personalFloorHR
        } else {
            let still = candidates.filter { ($0.activity ?? 0) <= stillCut }.compactMap(\.meanHR).sorted()
            let pool = still.isEmpty ? candidates.compactMap(\.meanHR).sorted() : still
            guard !pool.isEmpty else { return .empty }
            floor = DaytimeStress.quantile(pool, 0.2)
        }

        var slope = slopeDefaultBPMPerG
        var slopeFitted = false
        if hasGravity {
            let ratios = candidates.compactMap { r -> Double? in
                guard let h = r.meanHR, let a = r.activity, a - rest > slopeMinActivityDelta else { return nil }
                return (h - floor) / (a - rest)
            }.sorted()
            if ratios.count >= minFitEpochs {
                slope = min(max(DaytimeStress.quantile(ratios, 0.25), slopeMinBPMPerG), slopeMaxBPMPerG)
                slopeFitted = true
            }
        }
        func expected(_ a: Double?) -> Double {
            guard hasGravity else { return floor }
            let above: Double = Swift.max(0.0, (a ?? rest) - rest)
            return floor + slope * above
        }
        func isStill(_ r: Raw) -> Bool {
            guard hasGravity, r.activeFrac < stillActiveFraction, let a = r.activity else { return false }
            return a <= rest + stillActivityDelta
        }

        // 3) HRV reference: ln-RMSSD of still, trusted epochs whose HR is at its expected level.
        let calmLn = candidates.compactMap { r -> Double? in
            guard isStill(r), let h = r.meanHR, let v = r.hrv,
                  abs(h - expected(r.activity)) < calmReferenceExcessBPM else { return nil }
            return log(v.rmssd)
        }
        var lnRef: Double?
        var lnSpread = minLnRMSSDSpread
        if calmLn.count >= minFitEpochs, let m = median(calmLn) {
            lnRef = m
            let mad = median(calmLn.map { abs($0 - m) }) ?? 0
            lnSpread = max(minLnRMSSDSpread, 1.4826 * mad)
        }

        // 4) Score.
        let sigma = DaytimeStress.marginToSigma(marginBPM: highMarginBPM, atBand: stressedFrom)
        var epochs: [Epoch] = []
        epochs.reserveCapacity(raws.count)
        var lastExercise: Int?
        var expectedLocal = raws.first?.local ?? 0
        for r in raws {
            // A gap with no HR at all is still a no-data epoch, so the strip shows the hole.
            while expectedLocal < r.local {
                if isWaking(expectedLocal) {
                    epochs.append(blank(expectedLocal, tzOffsetSeconds))
                }
                expectedLocal += epochSeconds
            }
            expectedLocal = r.local + epochSeconds
            let wall = r.local - tzOffsetSeconds
            let minute = (DaytimeStress.floorDiv(r.local, 60) % 1440 + 1440) % 1440
            guard let h = r.meanHR else {
                epochs.append(blank(r.local, tzOffsetSeconds, activity: r.activity))
                continue
            }
            let exp = expected(r.activity)
            let excess = h - exp
            func unscored(_ s: State) -> Epoch {
                Epoch(startTs: wall, localMinute: minute, state: s, level: nil, meanHR: h, expectedHR: exp,
                      excessHR: excess, rmssd: nil, hrvQuality: 0, activity: r.activity, hrvShare: 0)
            }
            if exercise(r) {
                lastExercise = r.local
                epochs.append(unscored(.active))
                continue
            }
            if let le = lastExercise, r.local - le <= recoveryEpochs * epochSeconds, excess > recoveryExcessBPM {
                epochs.append(unscored(.recovering))
                continue
            }
            let hrTerm: Double = excess / sigma
            var hrvTerm = 0.0
            var usedRMSSD: Double?
            var quality = 0.0
            if let ref = lnRef, isStill(r), let v = r.hrv {
                let rawZ: Double = (ref - log(v.rmssd)) / lnSpread
                let z: Double = Swift.min(Swift.max(rawZ, -maxHRVZ), maxHRVZ)
                hrvTerm = hrvWeight * v.quality * z
                usedRMSSD = v.rmssd
                quality = v.quality
            }
            let level = DaytimeStress.squash(hrTerm + hrvTerm)
            let total: Double = abs(hrTerm) + abs(hrvTerm)
            epochs.append(Epoch(startTs: wall, localMinute: minute, state: State.forLevel(level), level: level,
                                meanHR: h, expectedHR: exp, excessHR: excess, rmssd: usedRMSSD,
                                hrvQuality: quality, activity: r.activity,
                                hrvShare: total > 0 ? abs(hrvTerm) / total : 0))
        }

        return summarise(epochs, floor: floor, slope: slope, slopeFitted: slopeFitted,
                         usedPersonalFloor: personalFloorHR != nil && personalFloorHR!.isFinite && personalFloorHR! > 0)
    }

    // MARK: - Summary

    static func summarise(_ epochs: [Epoch], floor: Double?, slope: Double, slopeFitted: Bool,
                          usedPersonalFloor: Bool) -> Result {
        let epochMin = epochSeconds / 60
        var minutes: [State: Int] = [:]
        for e in epochs { minutes[e.state, default: 0] += epochMin }

        let scored = epochs.filter { $0.level != nil }
        let levels = scored.compactMap(\.level)
        // Spelled out with explicit types: the one-expression forms exceeded the type checker's time limit
        // on the Xcode 16 toolchain.
        let n = Double(levels.count)
        var levelSum = 0.0
        var aboveSum = 0.0
        for l in levels {
            levelSum += l
            aboveSum += Swift.max(0.0, l - 1.5) / 1.5
        }
        let dayMean: Double? = levels.isEmpty ? nil : levelSum / n
        let load: Double? = levels.isEmpty ? nil : aboveSum / n * 100.0
        let withHRV = Double(scored.filter { $0.rmssd != nil }.count)
        let hrvCoverage: Double = scored.isEmpty ? 0.0 : withHRV / Double(scored.count)

        // Episodes: runs of stressed epochs that are also adjacent in time.
        var episodes: [Episode] = []
        var i = 0
        while i < epochs.count {
            guard epochs[i].state == .stressed else { i += 1; continue }
            var j = i
            while j + 1 < epochs.count, epochs[j + 1].state == .stressed,
                  epochs[j + 1].startTs - epochs[j].startTs == epochSeconds { j += 1 }
            if j - i + 1 >= minEpisodeEpochs {
                let run = epochs[i...j]
                let lv: [Double] = run.compactMap(\.level)
                let ex: [Double] = run.compactMap(\.excessHR)
                let lvMean: Double = lv.isEmpty ? 0 : lv.reduce(0.0, +) / Double(lv.count)
                let exMean: Double = ex.isEmpty ? 0 : ex.reduce(0.0, +) / Double(ex.count)
                let end = epochs[j].startTs + epochSeconds
                var settle: Int?
                var k = j + 1
                while k < epochs.count {
                    if let l = epochs[k].level, l < engagedFrom { settle = (epochs[k].startTs - end) / 60; break }
                    k += 1
                }
                episodes.append(Episode(startTs: epochs[i].startTs, endTs: end,
                                        peakLevel: lv.max() ?? 0,
                                        meanLevel: lvMean,
                                        meanExcessHR: exMean,
                                        settleMinutes: settle))
            }
            i = j + 1
        }

        // Sustained: walk back over scored epochs from the latest.
        var run = 0
        for e in scored.reversed() {
            if e.state == .stressed { run += 1 } else { break }
        }

        let stressed = minutes[.stressed] ?? 0
        let restorative = minutes[.restorative] ?? 0
        let scoredMin = scored.count * epochMin
        let verdict: Verdict
        if scoredMin < minVerdictMinutes {
            verdict = .insufficient
        } else if stressed >= 90 && stressed > 2 * restorative {
            verdict = .stressful
        } else if restorative >= 60 && restorative > stressed {
            verdict = .restored
        } else {
            verdict = .balanced
        }

        return Result(epochs: epochs, episodes: episodes, minutes: minutes, verdict: verdict, load: load,
                      dayMean: dayMean, sustainedEpochs: run >= sustainedEpochs ? run : 0,
                      calmFloorHR: floor, slopeBPMPerG: slope, slopeFitted: slopeFitted,
                      hrvCoverage: hrvCoverage, usedPersonalFloor: usedPersonalFloor)
    }

    // MARK: - Helpers

    /// RMSSD for one epoch's beats, or nil unless every trust gate passes. Quality grows with the clean
    /// beat count and the share of beats that survived cleaning.
    static func trustedHRV(_ beats: [RRInterval]) -> (rmssd: Double, quality: Double)? {
        guard beats.count >= minHRVBeats else { return nil }
        let sorted = beats.sorted { $0.ts < $1.ts }
        let ts = sorted.map(\.ts)
        let ms = sorted.map { Double($0.rrMs) }
        let verdict = HRVAnalyzer.classifyCoverage(
            coverage: HRVAnalyzer.rrCoverage(tsSec: ts, rrMs: ms),
            collapsed: HRVAnalyzer.collapsedCoverage(tsSec: ts, rrMs: ms))
        guard HRVAnalyzer.successiveDiffIsTrustworthy(verdict),
              HRVAnalyzer.beatValuesAreTrustworthy(
                beatAccurateFraction: HRVAnalyzer.beatAccurateFraction(tsSec: ts, rrMs: ms)) else { return nil }
        let res = HRVAnalyzer.analyze(rawRR: ms)
        guard let rmssd = res.rmssd, rmssd > 0, res.nClean >= minHRVBeats, res.nInput > 0 else { return nil }
        let cleanFrac = Double(res.nClean) / Double(res.nInput)
        guard cleanFrac >= minCleanFraction else { return nil }
        let countPart: Double = Swift.min(1.0, Double(res.nClean) / Double(fullQualityBeats))
        let cleanPart: Double = Swift.min(1.0, (cleanFrac - minCleanFraction) / (1.0 - minCleanFraction) * 0.5 + 0.5)
        let quality: Double = countPart * cleanPart
        return (rmssd, quality)
    }

    static func isWaking(_ localEpochStart: Int) -> Bool {
        let hour = (DaytimeStress.floorDiv(localEpochStart, 3600) % 24 + 24) % 24
        return hour >= wakingStartHour && hour < wakingEndHour
    }

    static func blank(_ local: Int, _ tz: Int, activity: Double? = nil) -> Epoch {
        Epoch(startTs: local - tz, localMinute: (DaytimeStress.floorDiv(local, 60) % 1440 + 1440) % 1440,
              state: .noData, level: nil, meanHR: nil, expectedHR: nil, excessHR: nil, rmssd: nil,
              hrvQuality: 0, activity: activity, hrvShare: 0)
    }

    static func median(_ xs: [Double]) -> Double? {
        let s = xs.filter(\.isFinite).sorted()
        guard !s.isEmpty else { return nil }
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }
}
