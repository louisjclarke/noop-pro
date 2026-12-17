import SwiftUI
import StrandAnalytics
import StrandDesign
import WhoopProtocol

// NOOP Pro: the Stress screen's "Stress states" card, built on `AutonomicStress` (15-minute states with
// movement-corrected heart rate and quality-gated HRV) and `StressResilience` (two-week read). Additive: it
// sits beside the hourly timeline and changes no existing number.

/// Reads and scores past days for resilience, memoised per strap and local day. A finished day's streams
/// do not change except by a backfill, so the memo holds for the life of the process; today is never
/// cached here, the screen scores it fresh on every load.
@MainActor
final class AutonomicStressHistory {
    static let shared = AutonomicStressHistory()
    private var days: [String: AutonomicStress.Result] = [:]

    static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// The resilience read for the window ending today, or nil when there is not enough history.
    func resilience(repo: Repository, today: AutonomicStress.Result, startOfToday: Date,
                    calendar: Calendar = .current, personalFloorHR: Double?) async -> StressResilience.Result? {
        Self.dayFormatter.timeZone = calendar.timeZone
        let hrvByDay: [String: Double] = Dictionary(
            repo.days.compactMap { d in d.avgHrv.map { (d.day, $0) } }, uniquingKeysWith: { _, b in b })

        var window: [StressResilience.Day] = []
        for back in stride(from: StressResilience.windowDays - 1, through: 1, by: -1) {
            guard !Task.isCancelled,
                  let dayStart = calendar.date(byAdding: .day, value: -back, to: startOfToday),
                  let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) else { return nil }
            let label = Self.dayFormatter.string(from: dayStart)
            let key = "\(repo.deviceId)|\(label)|\(personalFloorHR.map { String(Int($0.rounded())) } ?? "-")"
            let result: AutonomicStress.Result
            if let cached = days[key] {
                result = cached
            } else {
                let from = Int(dayStart.timeIntervalSince1970)
                let to = Int(dayEnd.timeIntervalSince1970) - 1
                let tz = calendar.timeZone.secondsFromGMT(for: dayStart.addingTimeInterval(12 * 3600))
                guard let hr = await StressLoadCancellation.read({
                    await repo.hrSamples(from: from, to: to, limit: 200_000)
                }), let rr = await StressLoadCancellation.read({
                    await repo.rrIntervals(from: from, to: to, limit: 200_000)
                }), let gravity = await StressLoadCancellation.read({
                    await repo.gravitySamplesUnion(from: from, to: to, limit: 200_000)
                }) else { return nil }
                result = await runUnescalated {
                    AutonomicStress.analyze(hr: hr, rr: rr, gravity: gravity, tzOffsetSeconds: tz,
                                            personalFloorHR: personalFloorHR)
                }
                days[key] = result
            }
            window.append(StressResilience.Day(result, nightlyHRV: hrvByDay[label]))
        }
        window.append(StressResilience.Day(today, nightlyHRV: hrvByDay[Self.dayFormatter.string(from: startOfToday)]))

        // Reference nights: the 60 before the window opened.
        guard let windowStart = calendar.date(byAdding: .day, value: -(StressResilience.windowDays - 1),
                                              to: startOfToday),
              let refStart = calendar.date(byAdding: .day, value: -60, to: windowStart) else { return nil }
        let lo = Self.dayFormatter.string(from: refStart), hi = Self.dayFormatter.string(from: windowStart)
        let reference = repo.days.filter { $0.day >= lo && $0.day < hi }.compactMap(\.avgHrv)
        return StressResilience.compute(days: window, referenceNightlyHRV: reference)
    }
}

struct AutonomicStressCard: View {
    let result: AutonomicStress.Result
    /// nil while it is loading or when there is not enough history; `resilienceLoaded` tells them apart.
    let resilience: StressResilience.Result?
    let resilienceLoaded: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: NoopMetrics.gap) {
            SectionHeader("Stress states", overline: "Intraday")
            NoopCard(tint: StressRamp.calm) {
                VStack(alignment: .leading, spacing: NoopMetrics.cardInnerSpacing) {
                    HStack(spacing: NoopMetrics.rowSpacing) {
                        Text("Today").strandOverline()
                        StatePill("Experimental", tone: .neutral, showsDot: false)
                        Spacer()
                        if let v = verdictPill { v }
                    }
                    strip
                    stateMinutes
                    if !result.episodes.isEmpty {
                        Divider().overlay(StrandPalette.hairline)
                        episodes
                    }
                    Divider().overlay(StrandPalette.hairline)
                    resilienceSection
                    Text("Each 15 minutes is scored from heart rate above what your movement explains, so walking and chores are not counted as stress. HRV is added only when you were still and the beats were clean (\(hrvMinutes) min today). Resilience weighs two weeks of daytime balance, overnight HRV against your own earlier nights, and how quickly stress settled. A personal trend, not a diagnosis.")
                        .font(StrandFont.footnote)
                        .foregroundStyle(StrandPalette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: Pieces

    private var hrvMinutes: Int {
        result.epochs.filter { $0.rmssd != nil }.count * AutonomicStress.epochSeconds / 60
    }

    private var verdictPill: StatePill? {
        switch result.verdict {
        case .restored: return StatePill("Restored", tone: .accent)
        case .balanced: return StatePill("Balanced", tone: .positive)
        case .stressful: return StatePill("Stressful", tone: .warning)
        case .insufficient: return nil
        }
    }

    /// One thin bar per 15 minutes across the waking day, coloured by level; exercise, recovery and gaps
    /// are drawn as quiet neutrals so they never read as calm.
    private var strip: some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                let n: Int = Swift.max(result.epochs.count, 1)
                let w: CGFloat = geo.size.width / CGFloat(n)
                HStack(spacing: 0) {
                    ForEach(Array(result.epochs.enumerated()), id: \.offset) { _, e in
                        Rectangle()
                            .fill(color(for: e))
                            .frame(width: max(w - 1, 0.5))
                            .frame(width: w)
                    }
                }
            }
            .frame(height: 22)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            if let first = result.epochs.first, let last = result.epochs.last {
                HStack {
                    Text(verbatim: time(first.startTs)).font(StrandFont.footnote)
                    Spacer()
                    Text(verbatim: time(last.startTs + AutonomicStress.epochSeconds)).font(StrandFont.footnote)
                }
                .foregroundStyle(StrandPalette.textTertiary)
            }
        }
    }

    private func color(for e: AutonomicStress.Epoch) -> Color {
        if let l = e.level { return StressRamp.color(l) }
        switch e.state {
        case .active: return StrandPalette.textTertiary.opacity(0.45)
        case .recovering: return StrandPalette.textTertiary.opacity(0.25)
        default: return StrandPalette.hairline
        }
    }

    private var stateMinutes: some View {
        HStack(alignment: .top, spacing: NoopMetrics.rowSpacing) {
            stateTile("Restorative", .restorative, StressRamp.color(0.6))
            stateTile("Relaxed", .relaxed, StressRamp.color(1.5))
            stateTile("Engaged", .engaged, StressRamp.color(1.9))
            stateTile("Stressed", .stressed, StressRamp.color(2.7))
        }
    }

    private func stateTile(_ title: LocalizedStringKey, _ s: AutonomicStress.State, _ c: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Circle().fill(c).frame(width: 7, height: 7)
                Text(title).font(StrandFont.caption).foregroundStyle(StrandPalette.textSecondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            Text(verbatim: duration(result.minutes[s] ?? 0))
                .font(StrandFont.bodyNumber)
                .foregroundStyle(StrandPalette.textPrimary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var episodes: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Episodes").strandOverline()
            ForEach(Array(result.episodes.suffix(3).enumerated()), id: \.offset) { _, ep in
                HStack {
                    Text("\(time(ep.startTs)) – \(time(ep.endTs)) · peak \(StressTrace.formatLevel(ep.peakLevel))")
                        .font(StrandFont.subhead)
                        .foregroundStyle(StrandPalette.textPrimary)
                    Spacer()
                    if let m = ep.settleMinutes {
                        Text("settled in \(m) min").font(StrandFont.caption)
                            .foregroundStyle(StrandPalette.textTertiary)
                    } else {
                        Text("still elevated").font(StrandFont.caption)
                            .foregroundStyle(StressRamp.tense)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var resilienceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Resilience").strandOverline()
                Spacer()
                if let r = resilience {
                    StatePill(levelTitle(r.level), tone: levelTone(r.level))
                    Text(verbatim: String(Int(r.score.rounded())))
                        .font(StrandFont.bodyNumber)
                        .foregroundStyle(StrandPalette.textPrimary)
                }
            }
            if let r = resilience {
                componentBar("Daytime balance", r.daytimeBalance)
                componentBar("Overnight recovery", r.overnightRecovery)
                if let b = r.bounceBack { componentBar("Bounce-back", b) }
            } else if resilienceLoaded {
                Text("Needs five scored days in the last two weeks.")
                    .font(StrandFont.footnote)
                    .foregroundStyle(StrandPalette.textTertiary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
    }

    private func componentBar(_ title: LocalizedStringKey, _ v: Double) -> some View {
        let share: Double = Swift.min(Swift.max(v, 0.0), 1.0)
        // High share = good, so it is drawn at the calm end of the stress ramp.
        let tint: Color = StressRamp.color(3.0 * (1.0 - share))
        return VStack(alignment: .leading, spacing: 3) {
            Text(title).font(StrandFont.caption).foregroundStyle(StrandPalette.textSecondary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(StrandPalette.hairline)
                    Capsule().fill(tint)
                        .frame(width: geo.size.width * CGFloat(share))
                }
            }
            .frame(height: 6)
        }
    }

    private func levelTitle(_ l: StressResilience.Level) -> LocalizedStringKey {
        switch l {
        case .limited: return "Limited"
        case .adequate: return "Adequate"
        case .solid: return "Solid"
        case .strong: return "Strong"
        case .exceptional: return "Exceptional"
        }
    }

    private func levelTone(_ l: StressResilience.Level) -> StrandTone {
        switch l {
        case .limited: return .warning
        case .adequate: return .neutral
        case .solid: return .positive
        case .strong, .exceptional: return .accent
        }
    }

    // MARK: Formatting

    private func time(_ ts: Int) -> String {
        Date(timeIntervalSince1970: TimeInterval(ts)).formatted(date: .omitted, time: .shortened)
    }

    private static let durationFormatter: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.allowedUnits = [.hour, .minute]
        f.unitsStyle = .abbreviated
        f.zeroFormattingBehavior = .dropAll
        return f
    }()

    private func duration(_ minutes: Int) -> String {
        guard minutes > 0 else { return "0" }
        return Self.durationFormatter.string(from: TimeInterval(minutes * 60)) ?? "\(minutes)"
    }
}
