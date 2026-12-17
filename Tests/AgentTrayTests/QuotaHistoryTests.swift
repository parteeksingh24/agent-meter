import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AgentTray
@testable import AgentTrayCore

private let now = Date(timeIntervalSince1970: 1_791_400_000)
private let hour: TimeInterval = 3_600
private let day: TimeInterval = 86_400
private let key = MetricKey(provider: .claude, scopeID: "account", metric: "allowance.weekly")

private func allowance(used: Double, resetsAt: Date?, window: Int?) throws -> Allowance {
    try Allowance(usedPercent: used, resetsAt: resetsAt, windowMinutes: window)
}

/// The allowance the chart is drawn for, as the provider last reported it
private func item(window: Int?, resetsAt: Date?, used: Double = 60, stale: Bool = false, observedAt: Date = now) throws -> AllowanceItem {
    let allowance = try allowance(used: used, resetsAt: resetsAt, window: window)
    let reading = MetricReading(key: key, label: "Weekly", value: .allowance(allowance), observedAt: observedAt)
    return AllowanceItem(state: MetricState(key: key, sourceID: "fixture", lastGood: reading, outcome: .reported, attemptedAt: observedAt),
                         reading: reading, allowance: allowance, isStale: stale)
}

private func sample(at time: Date, used: Double, resetsAt: Date?, window: Int? = 10_080) throws -> QuotaSample {
    let reading = MetricReading(key: key, label: "Weekly", value: .allowance(try allowance(used: used, resetsAt: resetsAt, window: window)), observedAt: time)
    return QuotaSample(attemptedAt: time, reading: reading, segment: 0)
}

/// Five-minute polls from `start` through `end`, using `used(elapsed)` for each reading
private func polls(from start: Date, through end: Date, resetsAt: Date?, window: Int? = 10_080,
                   used: (TimeInterval) -> Double) throws -> [QuotaSample] {
    try stride(from: 0, through: end.timeIntervalSince(start), by: 300).map {
        try sample(at: start.addingTimeInterval($0), used: used($0), resetsAt: resetsAt, window: window)
    }
}

@Suite("Quota history window")
struct QuotaWindowTests {
    @Test("A weekly chart spans the provider's current window, so last week's samples are neither drawn nor selectable")
    func weeklyWindow() throws {
        let reset = now.addingTimeInterval(2 * day)
        let opened = reset.addingTimeInterval(-7 * day)
        let lastWeek = try sample(at: now.addingTimeInterval(-6 * day), used: 80, resetsAt: opened)
        let recent = try polls(from: now.addingTimeInterval(-2 * hour), through: now, resetsAt: reset) { 60 + $0 / 1_800 }
        let history = QuotaHistory(item: try item(window: 10_080, resetsAt: reset), samples: [lastWeek] + recent, now: now)

        #expect(history.domain == opened...reset)
        #expect(history.upcomingReset == reset)
        #expect(history.points.count == recent.count)
        let newest = try #require(history.points.last)
        #expect(history.step(from: newest.time, key: .home)?.time == now.addingTimeInterval(-2 * hour))
    }

    @Test("A reset six days out still shows the whole window, ending at the reset")
    func earlyInTheWeek() throws {
        let reset = now.addingTimeInterval(6 * day)
        let samples = try polls(from: now.addingTimeInterval(-hour), through: now, resetsAt: reset) { _ in 10 }
        let history = QuotaHistory(item: try item(window: 10_080, resetsAt: reset), samples: samples, now: now)
        #expect(history.domain == now.addingTimeInterval(-day)...reset)
        #expect(history.upcomingReset == reset)
    }

    @Test("Unknown duration, a past, or a distant reset: the chart looks back a week and ends now",
          arguments: [
            (window: Int?.none, resetIn: 2 * day),
            (window: 10_080, resetIn: -hour),
            (window: 10_080, resetIn: 10 * day),
          ])
    func noWindow(window: Int?, resetIn: TimeInterval) throws {
        let reset = now.addingTimeInterval(resetIn)
        let samples = try polls(from: now.addingTimeInterval(-hour), through: now, resetsAt: reset, window: window) { _ in 50 }
        let history = QuotaHistory(item: try item(window: window, resetsAt: reset), samples: samples, now: now)
        #expect(history.domain == now.addingTimeInterval(-7 * day)...now)
        #expect(history.upcomingReset == nil)
    }

    @Test("Five-hour and daily windows span their own window, from its opening to its reset")
    func shortWindows() throws {
        let soon = now.addingTimeInterval(2 * hour)
        let fiveHour = QuotaHistory(item: try item(window: 300, resetsAt: soon), samples: [], now: now)
        #expect(fiveHour.domain == now.addingTimeInterval(-3 * hour)...soon)
        #expect(fiveHour.upcomingReset == soon)

        let later = now.addingTimeInterval(12 * hour)
        let daily = QuotaHistory(item: try item(window: 1_440, resetsAt: later), samples: [], now: now)
        #expect(daily.domain == now.addingTimeInterval(-12 * hour)...later)
        #expect(daily.upcomingReset == later)
    }

    @Test("Earlier windows' readings are neither points nor values on a five-hour chart")
    func noCurrentSamples() throws {
        let reset = now.addingTimeInterval(2 * hour)
        let opened = now.addingTimeInterval(-3 * hour)
        let earlier = try polls(from: opened.addingTimeInterval(-2 * hour), through: opened.addingTimeInterval(-600), resetsAt: opened, window: 300) { _ in 40 }
        for samples in [[], earlier] {
            let history = QuotaHistory(item: try item(window: 300, resetsAt: reset), samples: samples, now: now)
            #expect(history.domain == opened...reset)
            #expect(history.points.isEmpty)
            #expect(history.drawn.isEmpty)
            #expect(history.isolated.isEmpty)
            #expect(history.bridges.isEmpty)
            #expect(history.gaps.isEmpty)
            #expect(history.current == nil)
            #expect(history.estimate == nil)
            #expect(history.step(from: nil, key: .end) == nil)
        }
    }

    @Test("A stale reading still spans its current window, without a current point or estimate")
    func staleWindow() throws {
        let fiveHourReset = now.addingTimeInterval(2 * hour + 24 * 60)
        let fiveHourSamples = try polls(from: now.addingTimeInterval(-hour), through: now, resetsAt: fiveHourReset, window: 300) { _ in 30 }
        let fiveHour = QuotaHistory(item: try item(window: 300, resetsAt: fiveHourReset, stale: true), samples: fiveHourSamples, now: now)
        #expect(fiveHour.domain == now.addingTimeInterval(-2 * hour - 36 * 60)...fiveHourReset)
        #expect(fiveHour.upcomingReset == fiveHourReset)
        #expect(fiveHour.current == nil)
        #expect(fiveHour.estimate == nil)

        let weeklyReset = now.addingTimeInterval(2 * day)
        let weekly = QuotaHistory(item: try item(window: 10_080, resetsAt: weeklyReset, stale: true), samples: [], now: now)
        #expect(weekly.domain == now.addingTimeInterval(-5 * day)...weeklyReset)
        #expect(weekly.upcomingReset == weeklyReset)
    }

    @Test("A missing or past five-hour reset looks back five hours and ends now",
          arguments: [TimeInterval?.none, -hour])
    func shortFallback(resetIn: TimeInterval?) throws {
        let reset = resetIn.map { now.addingTimeInterval($0) }
        let samples = try polls(from: now.addingTimeInterval(-hour), through: now, resetsAt: reset, window: 300) { _ in 30 }
        let history = QuotaHistory(item: try item(window: 300, resetsAt: reset), samples: samples, now: now)
        #expect(history.domain == now.addingTimeInterval(-5 * hour)...now)
        #expect(history.upcomingReset == nil)
        #expect(history.estimate == nil)
    }

    @Test("A five-hour chart ticks each hour and keeps now and the reset")
    func hourlyTicks() throws {
        // `now` is 400 s past an hour in every whole-hour time zone
        let reset = now.addingTimeInterval(2 * hour)
        let history = QuotaHistory(item: try item(window: 300, resetsAt: reset), samples: [], now: now)
        let hourAfterOpening = now.addingTimeInterval(-2 * hour - 400)
        #expect(history.axisTicks == [hourAfterOpening, hourAfterOpening.addingTimeInterval(hour),
                                      hourAfterOpening.addingTimeInterval(3 * hour), now, reset])
        #expect(history.axisLabel(now) == "now")
        #expect(history.axisLabel(reset) == Format.clock(reset))
    }
}

@Suite("Quota history estimate")
struct QuotaEstimateTests {
    /// A window of `minutes`, five hours by default, that resets `resetIn` from now, polled through the last hour at `used`
    private func history(resetIn: TimeInterval, used: Double, minutes: Int = 300) throws -> QuotaHistory {
        let reset = now.addingTimeInterval(resetIn)
        let samples = try polls(from: now.addingTimeInterval(-hour), through: now, resetsAt: reset, window: minutes) { _ in used }
        return QuotaHistory(item: try item(window: minutes, resetsAt: reset, used: used), samples: samples, now: now)
    }

    @Test("No estimate in a window's first half hour")
    func early() throws {
        #expect(try history(resetIn: 5 * hour - 29 * 60, used: 5).estimate == nil)
    }

    @Test("The window's average rate so far, carried to the reset", arguments: [
        // Half an hour in, 5% used: 10% an hour for five hours
        (resetIn: 4.5 * hour, used: 5.0, left: 50.0),
        // Three hours in, 30% used
        (resetIn: 2 * hour, used: 30.0, left: 50.0),
        // Three hours in, 15% used: 100 − 15 × 5 / 3
        (resetIn: 2 * hour, used: 15.0, left: 75.0),
    ])
    func rate(resetIn: TimeInterval, used: Double, left: Double) throws {
        let history = try history(resetIn: resetIn, used: used)
        let estimate = try #require(history.estimate)
        #expect(estimate.time == now.addingTimeInterval(resetIn))
        #expect(abs(estimate.left - left) < 1e-9)
        #expect(!estimate.hitsFloor)
        #expect(estimate.announcedRunOut == nil)
    }

    @Test("A rate that runs out before the reset ends on the floor when it gets there, and says so rounded down to 5 minutes")
    func runsOut() throws {
        // Three hours in, 80% used: the last 20% goes in 45 minutes. `now` is 100 s past a 5-minute mark
        let estimate = try #require(try history(resetIn: 2 * hour, used: 80).estimate)
        #expect(abs(estimate.time.timeIntervalSince(now) - 45 * 60) < 1e-3)
        #expect(estimate.left == 0)
        #expect(estimate.hitsFloor)
        #expect(estimate.announcedRunOut == now.addingTimeInterval(45 * 60 - 100))
    }

    @Test("An unused or used-up window has no estimate", arguments: [0.0, 100.0])
    func flat(used: Double) throws {
        let history = try history(resetIn: 2 * hour, used: used)
        #expect(history.current != nil)
        #expect(history.estimate == nil)
    }

    @Test("A rate that lands on or rounds to 0% at the reset never draws an in-plot ~0% label")
    func neverDrawsZeroPercentLabel() throws {
        // Exactly 0% left at reset: 60% used at 3h of 5h
        let exact = try #require(try history(resetIn: 2 * hour, used: 60).estimate)
        #expect(exact.hitsFloor)
        #expect(exact.time == now.addingTimeInterval(2 * hour))
        #expect(exact.left == 0)
        #expect(exact.announcedRunOut == nil)
        #expect(!exact.showsPlotLabel)

        // 0.33% left at reset rounds to "0%" in Format.percent, so it also skips the plot label
        let sliver = try #require(try history(resetIn: 2 * hour, used: 59.8).estimate)
        #expect(!sliver.hitsFloor)
        #expect(!sliver.showsPlotLabel)
    }

    /// Five-minute polls from `from` to `to` after a five-hour window opened three hours ago. `overshoot` is how far past
    /// 100% each reading's average rate lands at the reset
    private func paced(from: TimeInterval, to: TimeInterval = 3 * hour, overshoot: (TimeInterval) -> Double) throws -> [QuotaSample] {
        let opened = now.addingTimeInterval(-3 * hour)
        return try polls(from: opened.addingTimeInterval(from), through: opened.addingTimeInterval(to), resetsAt: now.addingTimeInterval(2 * hour), window: 300) {
            (100 + overshoot(from + $0)) * (from + $0) / (5 * hour)
        }
    }

    private func estimate(_ samples: [QuotaSample]) throws -> QuotaHistory.Estimate {
        let last = try #require(samples.last?.reading)
        guard case .allowance(let allowance) = last.value else { throw UsageError.invalidValue }
        return try #require(QuotaHistory(item: try item(window: allowance.windowMinutes, resetsAt: allowance.resetsAt, used: allowance.usedPercent, observedAt: last.observedAt), samples: samples, now: now).estimate)
    }

    @Test("A small overshoot draws the floor ray without announcing it")
    func silentRay() throws {
        let estimate = try estimate(paced(from: hour) { _ in 3 })
        #expect(estimate.hitsFloor)
        #expect(estimate.left == 0)
        // 61.8% used in three hours leaves 38.2%
        #expect(abs(estimate.time.timeIntervalSince(now) - 38.2 * 3 * hour / 61.8) < 1e-3)
        #expect(estimate.announcedRunOut == nil)
    }

    @Test("An overshoot of 5 announces, holds down to 2, and dropping below 2 requires 5 again", arguments: [
        (eased: 2.5, announced: true),
        (eased: 1.5, announced: false),
    ])
    func hysteresis(eased: Double, announced: Bool) throws {
        let estimate = try estimate(paced(from: hour) { $0 < 2.5 * hour ? 8 : eased })
        #expect(estimate.hitsFloor)
        #expect((estimate.announcedRunOut != nil) == announced)
    }

    @Test("Re-entering 2% after dropping below 2% does not re-announce until overshoot hits 5% again")
    func hysteresisRequiresFiveAfterClearing() throws {
        let samples = try paced(from: hour) { elapsed in
            if elapsed < 1.5 * hour { return 8 }
            if elapsed < 2.25 * hour { return 1.5 }
            return 2.5
        }
        let estimate = try estimate(samples)
        #expect(estimate.hitsFloor)
        #expect(estimate.announcedRunOut == nil)
    }

    @Test("Exact 5-point entry and 2-point hold thresholds survive binary floating-point cancellation")
    func exactThresholdTolerance() throws {
        // 12.6% used in 36 min of 5h is exactly 105% (overshoot 5.0), which evaluates to 104.99999999999994 in Double
        let entryReset = now.addingTimeInterval(5 * hour - 36 * 60)
        let entry = try sample(at: now, used: 12.6, resetsAt: entryReset, window: 300)
        let entryHistory = QuotaHistory(item: try item(window: 300, resetsAt: entryReset, used: 12.6), samples: [entry], now: now)
        #expect(entryHistory.estimate?.announcedRunOut != nil)

        // 12.6% at 36m triggers 5%, then 13.6% at 40m is exactly 102% (overshoot 2.0) and must hold
        let holdReset = now.addingTimeInterval(5 * hour - 40 * 60)
        let triggered = try sample(at: now.addingTimeInterval(-4 * 60), used: 12.6, resetsAt: holdReset, window: 300)
        let held = try sample(at: now, used: 13.6, resetsAt: holdReset, window: 300)
        let holdHistory = QuotaHistory(item: try item(window: 300, resetsAt: holdReset, used: 13.6), samples: [triggered, held], now: now)
        #expect(holdHistory.estimate?.announcedRunOut != nil)
    }

    @Test("A refreshed headline suppresses a cached-sample forecast until history catches up", arguments: [0.0, 40.0, 100.0])
    func headlineSuppressesStaleForecast(headlineUsed: Double) throws {
        let reset = now.addingTimeInterval(2 * hour)
        let cached = try polls(from: now.addingTimeInterval(-hour), through: now.addingTimeInterval(-300), resetsAt: reset, window: 300) { _ in 80 }
        let history = QuotaHistory(item: try item(window: 300, resetsAt: reset, used: headlineUsed, observedAt: now), samples: cached, now: now)
        #expect(history.estimate == nil)
    }

    @Test("Run-out and reset moments keep clocks past 6 days and disambiguate a DST fall-back hour across locales")
    func runOutMomentsDisambiguate() throws {
        var pacific = Calendar(identifier: .gregorian)
        pacific.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let english = Locale(identifier: "en_US_POSIX")
        let french = Locale(identifier: "fr_FR")

        // 6+ days out: both instants keep their clock instead of collapsing to the same bare date
        let dec1 = try Date("2026-12-01T20:00:00Z", strategy: .iso8601)
        let dec8RunOut = try Date("2026-12-08T19:00:00Z", strategy: .iso8601)
        let dec8Reset = try Date("2026-12-09T00:00:00Z", strategy: .iso8601)
        let distant = Format.runOutMoments(runOut: dec8RunOut, reset: dec8Reset, now: dec1, calendar: pacific, locale: english)
        #expect(distant.runOut == "Dec 8 11:00")
        #expect(distant.reset == "Dec 8 16:00")

        let distantFR = Format.runOutMoments(runOut: dec8RunOut, reset: dec8Reset, now: dec1, calendar: pacific, locale: french)
        #expect(distantFR.runOut != distantFR.reset)
        #expect(distantFR.runOut.hasSuffix(" 11:00"))
        #expect(distantFR.reset.hasSuffix(" 16:00"))

        // Nov 1 2026 DST fall-back in Los Angeles: 01:40 PDT is 20 minutes before 01:00 PST
        let fallNow = try Date("2026-11-01T08:15:00Z", strategy: .iso8601)    // 01:15 PDT
        let fallRunOut = try Date("2026-11-01T08:40:00Z", strategy: .iso8601) // 01:40 PDT
        let fallReset = try Date("2026-11-01T09:00:00Z", strategy: .iso8601)  // 01:00 PST
        let dst = Format.runOutMoments(runOut: fallRunOut, reset: fallReset, now: fallNow, calendar: pacific, locale: english)
        #expect(dst.runOut == "01:40 PDT")
        #expect(dst.reset == "01:00 PST")
        let dstFR = Format.runOutMoments(runOut: fallRunOut, reset: fallReset, now: fallNow, calendar: pacific, locale: french)
        #expect(dstFR.runOut.hasPrefix("01:40 "))
        #expect(dstFR.reset.hasPrefix("01:00 "))
        #expect(dstFR.runOut != dstFR.reset)
    }

    @Test("A fast reading from before a reset inside the domain does not hold the announcement")
    func resetClearsHysteresis() throws {
        let burst = try paced(from: hour, to: 1.5 * hour) { _ in 150 }
        let after = try paced(from: 1.5 * hour + 300) { _ in 2.5 }
        let last = try #require(after.last?.reading)
        guard case .allowance(let allowance) = last.value else { throw UsageError.invalidValue }
        let history = QuotaHistory(item: try item(window: 300, resetsAt: allowance.resetsAt, used: allowance.usedPercent, observedAt: last.observedAt), samples: burst + after, now: now)
        #expect(history.resets == [after[0].attemptedAt])
        #expect(history.estimate?.hitsFloor == true)
        #expect(history.estimate?.announcedRunOut == nil)
    }

    @Test("A reading too close to running out to announce does not hold a later announcement")
    func nearRunOutIsNoTrigger() throws {
        // 4.5 hours in, 97.2% used overshoots by 8 but leaves under 8 minutes. A point of rounding later, 96.2% overshoots
        // by 3.4 and leaves 11
        let reset = now.addingTimeInterval(0.35 * hour)
        let samples = try [(-0.15 * hour, 97.2), (0, 96.2)].map { try sample(at: now.addingTimeInterval($0), used: $1, resetsAt: reset, window: 300) }
        let history = QuotaHistory(item: try item(window: 300, resetsAt: reset, used: 96.2, observedAt: now), samples: samples, now: now)
        #expect(history.resets.isEmpty)
        #expect(history.estimate?.hitsFloor == true)
        #expect(history.estimate?.announcedRunOut == nil)
    }

    @Test("Run-out times round down, to 5 minutes for up to a day and to the local hour beyond")
    func roundsDown() throws {
        // 14:59:59 UTC is 20:29:59 in India, whose hours start at half past UTC's
        let moment = try Date("2026-10-07T14:59:59Z", strategy: .iso8601)
        var utc = Calendar(identifier: .gregorian), india = utc
        utc.timeZone = .gmt
        india.timeZone = try #require(TimeZone(identifier: "Asia/Kolkata"))
        let rounded = { (window: TimeInterval, calendar: Calendar) in
            QuotaHistory.roundedDown(moment, window: window, calendar: calendar).formatted(.iso8601)
        }
        #expect(rounded(5 * hour, utc) == "2026-10-07T14:55:00Z")
        #expect(rounded(day, india) == "2026-10-07T14:55:00Z")
        #expect(rounded(7 * day, utc) == "2026-10-07T14:00:00Z")
        #expect(rounded(7 * day, india) == "2026-10-07T14:30:00Z")
    }

    @Test("A weekly run-out is announced on the hour, never later than the ray's end")
    func weeklyRunOut() throws {
        // 90% used in five days leaves 13 h 20 m
        let estimate = try #require(try history(resetIn: 2 * day, used: 90, minutes: 10_080).estimate)
        let announced = try #require(estimate.announcedRunOut)
        #expect(Calendar.current.component(.minute, from: announced) == 0)
        #expect(announced <= estimate.time && estimate.time.timeIntervalSince(announced) < hour)
    }

    @Test("A run-out less than two steps ahead of the reading or of now is drawn, not announced")
    func leadTime() throws {
        // Three hours in: 94% used leaves 11.5 minutes, 95% leaves 9.5
        #expect(try history(resetIn: 2 * hour, used: 94).estimate?.announcedRunOut != nil)
        let near = try #require(try history(resetIn: 2 * hour, used: 95).estimate)
        #expect(near.hitsFloor)
        #expect(near.announcedRunOut == nil)
        // A week's step is an hour: 99% used in five days leaves 73 minutes
        let week = try #require(try history(resetIn: 2 * day, used: 99, minutes: 10_080).estimate)
        #expect(week.hitsFloor)
        #expect(week.announcedRunOut == nil)

        // Read 20 minutes ago with 24.5 minutes left then, so under 5 now
        let reset = now.addingTimeInterval(2 * hour - 1_200)
        let samples = try polls(from: now.addingTimeInterval(-hour), through: now.addingTimeInterval(-1_200), resetsAt: reset, window: 300) { _ in 88 }
        let aged = try #require(QuotaHistory(item: try item(window: 300, resetsAt: reset, used: 88, observedAt: now.addingTimeInterval(-1_200)), samples: samples, now: now).estimate)
        #expect(aged.hitsFloor)
        #expect(aged.announcedRunOut == nil)
    }

    @Test("Past its reset, an on-demand reading has no estimate and its readout says it reset")
    func pastReset() throws {
        let reset = now.addingTimeInterval(-60)
        var item = try item(window: 300, resetsAt: reset, used: 80)
        item.readsOnItsOwn = false
        let samples = try polls(from: now.addingTimeInterval(-hour), through: now.addingTimeInterval(-300), resetsAt: reset, window: 300) { _ in 80 }
        #expect(QuotaHistory(item: item, samples: samples, now: now).estimate == nil)
        #expect(HeadroomReadout.side(item, runOut: nil, now: now) == .init(title: "Reset", detail: "1 min ago"))
    }

    @Test("A weekly window waits a tenth of the week")
    func weeklyEarly() throws {
        #expect(try history(resetIn: 7 * day - hour, used: 1, minutes: 10_080).estimate == nil)
        #expect(try history(resetIn: 7 * day - 16 * hour, used: 5, minutes: 10_080).estimate == nil)
    }

    @Test("A weekly window two days in carries its rate to the reset")
    func weekly() throws {
        // 20% used in two days: 100 − 20 × 7 / 2
        let estimate = try #require(try history(resetIn: 5 * day, used: 20, minutes: 10_080).estimate)
        #expect(estimate.time == now.addingTimeInterval(5 * day))
        #expect(abs(estimate.left - 30) < 1e-9)
    }

    @Test("VoiceOver reads the estimate")
    func description() throws {
        #expect(try history(resetIn: 2 * hour, used: 15).estimateDescription == "About 75% left at reset at this window's rate")
        #expect(try history(resetIn: 5 * hour - 29 * 60, used: 5).estimateDescription == nil)
        // Too close to announce, then announced
        #expect(try history(resetIn: 2 * hour, used: 95).estimateDescription == "About 0% left at reset at this window's rate")
        let runOut = Format.resetMoment(now.addingTimeInterval(45 * 60 - 100), now: now)
        let reset = Format.resetMoment(now.addingTimeInterval(2 * hour), now: now)
        #expect(try history(resetIn: 2 * hour, used: 80).estimateDescription
            == "At this window's rate, runs out around \(runOut), before the \(reset) reset")
    }

    @Test("The estimate's label sits below and before its end point, and above it only where below would pass the plot's bottom")
    func labelPlacement() {
        // Paper's 370 × 150 plot, 10 pt down, with a 28 × 14 "~46%"
        let plot = CGRect(x: 0, y: 10, width: 370, height: 150)
        let size = CGSize(width: 28, height: 14)
        let start = CGPoint(x: 220, y: 20)
        func origin(_ point: CGPoint, from current: CGPoint?) -> CGPoint? {
            let ink = current.map { PlotInk(segments: [.init(from: $0, to: point, halfWidth: 0)], discs: [.init(center: $0, radius: 5)]) } ?? .empty
            return EstimateLabelPlacement.origin(size: size, point: point, ink: ink, plot: plot)
        }
        // ~46%: room below
        #expect(origin(CGPoint(x: 370, y: 91), from: start) == CGPoint(x: 334, y: 95))
        // ~90%: below, clear of the top line
        #expect(origin(CGPoint(x: 370, y: 25), from: start) == CGPoint(x: 334, y: 29))
        // Exactly fits: the bottom edge lands on the plot's bottom
        #expect(origin(CGPoint(x: 370, y: 142), from: start) == CGPoint(x: 334, y: 146))
        // No room below, so above: 4 pt over a flat dash, or over the point when the dash's start is unknown
        #expect(origin(CGPoint(x: 370, y: 160), from: CGPoint(x: 220, y: 160)) == CGPoint(x: 334, y: 142))
        #expect(origin(CGPoint(x: 370, y: 160), from: nil) == CGPoint(x: 334, y: 142))
    }

    @Test("The label stays 4 pt clear of every mark under its width, lifting over late dots and bursts and hiding only at the plot's top")
    func labelClearsInk() throws {
        let plot = CGRect(x: 0, y: 10, width: 370, height: 150)
        let size = CGSize(width: 28, height: 14)
        // Three hours into five, 46% left falling to 10% (1 pt projection dash has 0.5 pt half-width)
        let current = CGPoint(x: 222, y: 91), point = CGPoint(x: 370, y: 145)
        let rayHalf = Theme.Border.s / 2
        let rayInk = PlotInk(segments: [.init(from: current, to: point, halfWidth: rayHalf)], discs: [.init(center: current, radius: 5)])
        let origin = try #require(EstimateLabelPlacement.origin(size: size, point: point, ink: rayInk, plot: plot))
        let dashAtLeadingEdge = current.y + (point.y - current.y) * ((origin.x - rayHalf) - current.x) / (point.x - current.x)
        #expect(origin.x == 334)
        #expect(abs((dashAtLeadingEdge - rayHalf) - (origin.y + size.height) - 4) < 1e-9)
        #expect(origin.y > plot.minY)

        // Late window: current dot ring (radius 5 at y=130 -> top 125) lifts the label to 125 - 4 - 14 = 107
        let lateCurrent = CGPoint(x: 360, y: 130)
        let lateInk = PlotInk(segments: [.init(from: lateCurrent, to: point, halfWidth: rayHalf)], discs: [.init(center: lateCurrent, radius: 5)])
        #expect(EstimateLabelPlacement.origin(size: size, point: point, ink: lateInk, plot: plot) == CGPoint(x: 334, y: 107))

        // Late steep burst: recorded history line above current lifts the label 4 pt clear of its 0.75 pt half-width
        let burstStart = CGPoint(x: 320, y: 80)
        let burstInk = PlotInk(
            segments: [
                .init(from: burstStart, to: lateCurrent, halfWidth: 0.75),
                .init(from: lateCurrent, to: point, halfWidth: rayHalf),
            ],
            discs: [.init(center: lateCurrent, radius: 5)]
        )
        let burstOrigin = try #require(EstimateLabelPlacement.origin(size: size, point: point, ink: burstInk, plot: plot))
        let historyAtLeft = burstStart.y + (lateCurrent.y - burstStart.y) * ((334 - 0.75) - burstStart.x) / (lateCurrent.x - burstStart.x)
        #expect(abs((historyAtLeft - 0.75) - (burstOrigin.y + size.height) - 4) < 1e-9)

        // Below placement late in a window also clears the current ring's bottom (90 + 5 + 4 = 99)
        let flatPoint = CGPoint(x: 370, y: 92)
        let flatCurrent = CGPoint(x: 356, y: 90)
        let flatInk = PlotInk(segments: [.init(from: flatCurrent, to: flatPoint, halfWidth: 0)], discs: [.init(center: flatCurrent, radius: 5)])
        #expect(EstimateLabelPlacement.origin(size: size, point: flatPoint, ink: flatInk, plot: plot) == CGPoint(x: 334, y: 99))

        // Ink near the plot's top leaves no room to lift without overlapping, so it hides instead of clamping onto ink
        let crampedCurrent = CGPoint(x: 330, y: 10)
        let crampedInk = PlotInk(segments: [.init(from: crampedCurrent, to: point, halfWidth: 0)], discs: [.init(center: crampedCurrent, radius: 5)])
        #expect(EstimateLabelPlacement.origin(size: size, point: point, ink: crampedInk, plot: plot) == nil)
    }
}

@Suite("Headroom readout")
@MainActor
struct HeadroomReadoutTests {
    private let reset = now.addingTimeInterval(2 * hour)
    private let runOut = now.addingTimeInterval(45 * 60)

    @Test("A run-out takes the second line and moves the countdown up beside the reset")
    func announced() throws {
        let side = try #require(HeadroomReadout.side(try item(window: 300, resetsAt: reset, used: 80), runOut: runOut, now: now))
        let (resets, runsOut) = (Format.resetMoment(reset, now: now), Format.resetMoment(runOut, now: now))
        #expect(side == .init(title: "Resets \(resets)", until: "in 2h", detail: "0% around \(runsOut)"))
        #expect(side.spoken == "resets \(resets), in 2h, 0% around \(runsOut)")
    }

    @Test("Without a run-out the reset keeps its countdown below, and a used-up window ignores one")
    func quiet() throws {
        let resets = Format.resetMoment(reset, now: now)
        let side = try #require(HeadroomReadout.side(try item(window: 300, resetsAt: reset, used: 30), runOut: nil, now: now))
        #expect(side == .init(title: "Resets \(resets)", detail: "in 2h"))
        #expect(side.spoken == "resets \(resets), in 2h")
        #expect(HeadroomReadout.side(try item(window: 300, resetsAt: reset, used: 100), runOut: runOut, now: now)
            == .init(title: "Back \(resets)", detail: "in 2h"))
    }

    @Test("A window that has not started keeps its own two lines")
    func notStarted() throws {
        let side = try #require(HeadroomReadout.side(try item(window: 300, resetsAt: nil, used: 0), runOut: nil, now: now))
        #expect(side == .init(title: "Not started", detail: "Opens on first use", detailIsData: false))
        #expect(side.spoken == "not started, opens on first use")
    }

    @Test("The countdown beside the title does not change the column's height")
    func sameHeight() {
        let height = { (until: String?) in
            NSHostingView(rootView: ReadoutSide(title: "Resets Thu 19:00", until: until, detail: "0% around Thu 14:00", detailIsData: true)).fittingSize.height
        }
        #expect(height("in 4h 59m") == height(nil))
    }
}

@Suite("Quota history resets")
struct QuotaResetTests {
    @Test("A one-point rise in percent left is rounding; a larger rise is a reset")
    func rounding() throws {
        let reset = now.addingTimeInterval(3 * day)
        let samples = try [40.0, 41, 40, 41, 38].enumerated().map { index, used in
            try sample(at: now.addingTimeInterval(Double(index - 4) * 300), used: used, resetsAt: reset)
        }
        let history = QuotaHistory(item: try item(window: 10_080, resetsAt: reset), samples: samples, now: now)
        #expect(history.resets == [now])
        #expect(Set(history.points.prefix(4).map(\.segment)).count == 1)
        #expect(history.points[4].segment != history.points[3].segment)
    }

    @Test("Sub-second drift and a first reported reset instant are not resets; an instant moved by minutes is")
    func resetInstants() throws {
        let reset = now.addingTimeInterval(3 * day)
        let times = (0..<5).map { now.addingTimeInterval(Double($0 - 4) * 300) }
        let instants: [Date?] = [nil, reset, reset.addingTimeInterval(0.3), reset.addingTimeInterval(-0.2), reset.addingTimeInterval(120)]
        let samples = try zip(times, instants).map { try sample(at: $0, used: 40, resetsAt: $1) }
        let history = QuotaHistory(item: try item(window: 10_080, resetsAt: reset), samples: samples, now: now)
        #expect(history.resets == [times[4]])
    }

    @Test("What the last window left survives the chart starting at the current window")
    func lastWindow() throws {
        let reset = now.addingTimeInterval(2 * day)
        let opened = reset.addingTimeInterval(-7 * day)
        let before = try polls(from: opened.addingTimeInterval(-1_200), through: opened.addingTimeInterval(-60), resetsAt: opened) { _ in 90 }
        let after = try polls(from: opened.addingTimeInterval(240), through: now, resetsAt: reset) { 5 + $0 / day }
        let history = QuotaHistory(item: try item(window: 10_080, resetsAt: reset), samples: before + after, now: now)
        #expect(history.lastWindowLeft == 10)
        #expect(history.resets == [opened])
    }

    @Test("A reading from several windows back is not the last window")
    func olderWindow() throws {
        // Quit with 70% of a five-hour window left, then relaunched a day later
        let reset = now.addingTimeInterval(2 * hour)
        let oldReset = now.addingTimeInterval(-22 * hour)
        let old = try polls(from: oldReset.addingTimeInterval(-hour), through: oldReset.addingTimeInterval(-600), resetsAt: oldReset, window: 300) { _ in 30 }
        let recent = try polls(from: now.addingTimeInterval(-hour), through: now, resetsAt: reset, window: 300) { 10 + $0 / 600 }
        let history = QuotaHistory(item: try item(window: 300, resetsAt: reset), samples: old + recent, now: now)
        #expect(history.current != nil)
        #expect(history.lastWindowLeft == nil)
    }

    @Test("The window just before keeps its last reading across reset drift and a gap inside the current window")
    func adjacentWindow() throws {
        let reset = now.addingTimeInterval(2 * hour)
        let opened = reset.addingTimeInterval(-5 * hour)
        let before = try polls(from: opened.addingTimeInterval(-hour), through: opened.addingTimeInterval(-300),
                               resetsAt: opened.addingTimeInterval(-0.4), window: 300) { 50 + $0 / 300 }
        let morning = try polls(from: opened.addingTimeInterval(300), through: opened.addingTimeInterval(hour), resetsAt: reset.addingTimeInterval(30), window: 300) { _ in 5 }
        let evening = try polls(from: now.addingTimeInterval(-hour), through: now, resetsAt: reset, window: 300) { _ in 20 }
        let history = QuotaHistory(item: try item(window: 300, resetsAt: reset), samples: before + morning + evening, now: now)
        #expect(history.bridges.count == 1)
        #expect(history.lastWindowLeft == 39)
    }

    @Test("A reading taken after its window closed, still naming that window, does not stand in for the last window")
    func expiredReading() throws {
        let reset = now.addingTimeInterval(2 * hour)
        let opened = reset.addingTimeInterval(-5 * hour)
        let before = try polls(from: opened.addingTimeInterval(-hour), through: opened.addingTimeInterval(-300), resetsAt: opened, window: 300) { _ in 75 }
        // The provider cleared use but still reported the closed window
        let expired = try sample(at: opened.addingTimeInterval(120), used: 0, resetsAt: opened, window: 300)
        let after = try polls(from: opened.addingTimeInterval(600), through: now, resetsAt: reset, window: 300) { _ in 10 }
        let history = QuotaHistory(item: try item(window: 300, resetsAt: reset), samples: before + [expired] + after, now: now)
        #expect(history.lastWindowLeft == 25)
    }

    @Test("A window a banked reset ended early is the last window, before and after the next one starts")
    func redeemedWindow() throws {
        // Used up with three days to go, then a redeemed reset left an unused window that waits for first use
        let redeemed = now.addingTimeInterval(-20 * hour)
        let usedUp = try polls(from: redeemed.addingTimeInterval(-2 * day), through: redeemed.addingTimeInterval(-300),
                               resetsAt: redeemed.addingTimeInterval(3 * day)) { min(100, 80 + $0 / 3_600) }
        let waiting = try polls(from: redeemed.addingTimeInterval(120), through: now, resetsAt: nil) { _ in 0 }
        let unused = QuotaHistory(item: try item(window: 10_080, resetsAt: nil, used: 0), samples: usedUp + waiting, now: now)
        #expect(unused.lastWindowLeft == 0)
        #expect(unused.domain == now.addingTimeInterval(-7 * day)...now)
        #expect(unused.resets == [redeemed.addingTimeInterval(120)])

        let reset = now.addingTimeInterval(7 * day - 600)
        let started = try polls(from: now.addingTimeInterval(-300), through: now, resetsAt: reset) { _ in 2 }
        let history = QuotaHistory(item: try item(window: 10_080, resetsAt: reset, used: 2),
                                   samples: usedUp + waiting.dropLast(2) + started, now: now)
        #expect(history.lastWindowLeft == 0)
    }

    @Test("A Codex window that ended while idle is the last window once the next one waits for first use")
    func idleAfterNaturalReset() throws {
        let closed = now.addingTimeInterval(-hour)
        let before = try polls(from: closed.addingTimeInterval(-hour), through: closed.addingTimeInterval(-300), resetsAt: closed) { _ in 60 }
        let after = try polls(from: closed.addingTimeInterval(60), through: now, resetsAt: nil) { _ in 0 }
        let history = QuotaHistory(item: try item(window: 10_080, resetsAt: nil, used: 0), samples: before + after, now: now)
        #expect(history.lastWindowLeft == 40)
    }

    @Test("Without reset times that place the previous reading at the current window's opening, or a drop in use, there is no last window",
          arguments: [
            (previous: Date?.none, currentWindow: Int?.some(300)),
            (previous: Date?.some(now.addingTimeInterval(-3 * hour)), currentWindow: Int?.none),
            // Moved by two minutes inside the window, not by a window
            (previous: Date?.some(now.addingTimeInterval(2 * hour - 120)), currentWindow: Int?.some(300)),
          ])
    func uncertainWindow(previous: Date?, currentWindow: Int?) throws {
        let reset = now.addingTimeInterval(2 * hour)
        let before = try polls(from: now.addingTimeInterval(-4 * hour), through: now.addingTimeInterval(-3 * hour - 300), resetsAt: previous, window: 300) { _ in 9 }
        let after = try polls(from: now.addingTimeInterval(-3 * hour + 300), through: now, resetsAt: reset, window: currentWindow) { _ in 10 }
        let history = QuotaHistory(item: try item(window: currentWindow, resetsAt: reset), samples: before + after, now: now)
        #expect(history.current != nil)
        #expect(history.lastWindowLeft == nil)
    }
}

@Suite("Quota history marks and captions")
struct QuotaMarkTests {
    @Test("A lone sample is a point and a run is a line through recorded samples only")
    func marks() throws {
        let reset = now.addingTimeInterval(2 * day)
        let lone = try sample(at: now.addingTimeInterval(-3 * day), used: 50, resetsAt: reset)
        let short = try polls(from: now.addingTimeInterval(-2 * day), through: now.addingTimeInterval(-2 * day + 900), resetsAt: reset) { 52 + $0 / 300 }
        let long = try polls(from: now.addingTimeInterval(-6 * hour), through: now, resetsAt: reset) { 60 + $0 / 1_800 }
        let history = QuotaHistory(item: try item(window: 10_080, resetsAt: reset), samples: [lone] + short + long, now: now)

        #expect(history.isolated.map(\.time) == [lone.attemptedAt])
        #expect(!history.drawn.contains { $0.time == lone.attemptedAt })
        #expect(history.drawn.contains { $0.time == short[0].attemptedAt })
        #expect(history.drawn.contains { $0.time == long[0].attemptedAt })
        // Every drawn vertex and bridge end is a recorded sample, so nothing is smoothed or invented across a gap
        let recorded = Set(([lone] + short + long).map(\.attemptedAt))
        #expect(history.drawn.allSatisfy { recorded.contains($0.time) })
        #expect(history.bridges.allSatisfy { recorded.contains($0.from.time) && recorded.contains($0.to.time) })
        // The lone sample and the two runs share one window, so dots join all three
        #expect(history.bridges.map(\.from.time) == [lone.attemptedAt, short[3].attemptedAt])
        #expect(history.bridges.map(\.to.time) == [short[0].attemptedAt, long[0].attemptedAt])
    }

    @Test("A weekly window carries its average rate to the reset")
    func weeklyEstimate() throws {
        let reset = now.addingTimeInterval(2 * day)
        let samples = try polls(from: now.addingTimeInterval(-2 * hour), through: now, resetsAt: reset) { 60 + $0 / 1_800 }
        let history = QuotaHistory(item: try item(window: 10_080, resetsAt: reset, used: 64), samples: samples, now: now)
        // 64% used over the five days since the window opened: 100 − 64 × 7 / 5
        let estimate = try #require(history.estimate)
        #expect(abs(estimate.left - 10.4) < 1e-9)
    }
}

@Suite("Quota history bridges")
struct QuotaBridgeTests {
    /// Two runs of polls in the current weekly window with a multi-hour hole between them
    private func twoRuns(morning: Date? = now.addingTimeInterval(3 * day), evening: Date? = now.addingTimeInterval(3 * day),
                         morningWindow: Int? = 10_080, eveningUsed: Double = 32) throws -> (QuotaHistory, [QuotaSample], [QuotaSample]) {
        let first = try polls(from: now.addingTimeInterval(-10 * hour), through: now.addingTimeInterval(-8 * hour), resetsAt: morning, window: morningWindow) { _ in 30 }
        let second = try polls(from: now.addingTimeInterval(-hour), through: now, resetsAt: evening) { _ in eveningUsed }
        let history = QuotaHistory(item: try item(window: 10_080, resetsAt: now.addingTimeInterval(3 * day)), samples: first + second, now: now)
        return (history, first, second)
    }

    @Test("A long hole inside one window joins its two recorded readings, splits the runs, and drops the floor mark")
    func sameWindow() throws {
        let (history, morning, evening) = try twoRuns()
        let bridge = try #require(history.bridges.first)
        #expect(history.bridges.count == 1)
        #expect(bridge.from.time == morning.last?.attemptedAt)
        #expect(bridge.to.time == evening.first?.attemptedAt)
        #expect(bridge.from.segment != bridge.to.segment)
        #expect(!history.gaps.contains { $0.start == bridge.from.time })
        // The bridge adds no samples: selection and the count stay on recorded readings
        #expect(history.points.count == morning.count + evening.count)
        let midpoint = bridge.from.time.addingTimeInterval(bridge.to.time.timeIntervalSince(bridge.from.time) / 2)
        #expect(history.nearest(to: midpoint, within: hour) == nil)
        #expect(history.step(from: bridge.from.time, key: .rightArrow)?.time == bridge.to.time)
        #expect(history.summary.hasSuffix("Dotted connections were not sampled"))
    }

    @Test("An unchanged reading across the hole is still bridged, without a value between")
    func unchanged() throws {
        let (history, _, _) = try twoRuns(eveningUsed: 30)
        #expect(history.bridges.count == 1)
        #expect(history.points.allSatisfy { $0.left == 70 })
    }

    @Test("A missing, moved, or one-sided reset instant, or a changed duration, leaves a gap",
          arguments: [
            (morning: Date?.none, evening: Date?.some(now.addingTimeInterval(3 * day)), window: Int?.some(10_080)),
            (morning: Date?.some(now.addingTimeInterval(3 * day)), evening: Date?.none, window: Int?.some(10_080)),
            (morning: Date?.none, evening: Date?.none, window: Int?.some(10_080)),
            (morning: Date?.some(now.addingTimeInterval(3 * day - 300)), evening: Date?.some(now.addingTimeInterval(3 * day)), window: Int?.some(10_080)),
            (morning: Date?.some(now.addingTimeInterval(3 * day)), evening: Date?.some(now.addingTimeInterval(3 * day)), window: Int?.some(1_440)),
            (morning: Date?.some(now.addingTimeInterval(3 * day)), evening: Date?.some(now.addingTimeInterval(3 * day)), window: Int?.none),
          ])
    func uncertainWindow(morning: Date?, evening: Date?, window: Int?) throws {
        let (history, first, second) = try twoRuns(morning: morning, evening: evening, morningWindow: window)
        #expect(history.bridges.isEmpty)
        let hole = try #require(history.gaps.first { $0.start == first.last?.attemptedAt })
        #expect(hole.end == second.first?.attemptedAt)
    }

    @Test("Reset drift under a minute still bridges")
    func drift() throws {
        let (history, _, _) = try twoRuns(morning: now.addingTimeInterval(3 * day - 0.4), evening: now.addingTimeInterval(3 * day + 30))
        #expect(history.bridges.count == 1)
    }

    @Test("A detected reset across the hole is never bridged")
    func detectedReset() throws {
        // Percent left rises by more than one point, so the window reset during the hole
        let (history, _, second) = try twoRuns(eveningUsed: 5)
        #expect(history.bridges.isEmpty)
        #expect(history.resets == [second[0].attemptedAt])
    }

    @Test("Readings on both sides of the reported reset are not bridged, even when the metadata did not change")
    func straddlesReset() throws {
        // Both runs sit inside the chart's window, which opened three hours ago
        let reset = now.addingTimeInterval(-2 * hour)
        let before = try polls(from: now.addingTimeInterval(-2.75 * hour), through: now.addingTimeInterval(-2.5 * hour), resetsAt: reset, window: 300) { _ in 30 }
        // Stale metadata after the reset, with no drop in use
        let after = try polls(from: now.addingTimeInterval(-hour), through: now, resetsAt: reset, window: 300) { _ in 30 }
        let history = QuotaHistory(item: try item(window: 300, resetsAt: now.addingTimeInterval(2 * hour)), samples: before + after, now: now)
        #expect(history.bridges.isEmpty)
        #expect(history.gaps.contains { $0.start == before.last?.attemptedAt && $0.end == after.first?.attemptedAt })
    }

    @Test("A failed poll inside the hole adds no point and does not stop the bridge")
    func failedPoll() throws {
        let reset = now.addingTimeInterval(3 * day)
        let morning = try polls(from: now.addingTimeInterval(-10 * hour), through: now.addingTimeInterval(-8 * hour), resetsAt: reset) { _ in 30 }
        let failed = QuotaSample(attemptedAt: now.addingTimeInterval(-5 * hour), reading: nil, segment: 0)
        let evening = try polls(from: now.addingTimeInterval(-hour), through: now, resetsAt: reset) { _ in 32 }
        let history = QuotaHistory(item: try item(window: 10_080, resetsAt: reset), samples: morning + [failed] + evening, now: now)
        #expect(history.points.count == morning.count + evening.count)
        #expect(!history.points.contains { $0.time == failed.attemptedAt })
        #expect(history.bridges.map(\.from.time) == [morning.last?.attemptedAt])
    }

    @Test("The stretch before the first reading and after the last stays no data")
    func leadingAndTrailing() throws {
        let reset = now.addingTimeInterval(5 * day)
        let opened = reset.addingTimeInterval(-7 * day)
        let run = try polls(from: now.addingTimeInterval(-6 * hour), through: now.addingTimeInterval(-4 * hour), resetsAt: reset) { _ in 20 }
        let history = QuotaHistory(item: try item(window: 10_080, resetsAt: reset), samples: run, now: now)
        #expect(history.bridges.isEmpty)
        #expect(history.gaps.contains { $0.start == opened && $0.end == run.first?.attemptedAt })
        #expect(history.gaps.contains { $0.start == run.last?.attemptedAt && $0.end == now })
    }

    @Test("A stretch that begins before the chart's domain stays a gap")
    func beforeDomain() throws {
        // A two-week window charts the last week; the earlier reading is in the same window but off the chart
        let reset = now.addingTimeInterval(3 * day)
        let early = try sample(at: now.addingTimeInterval(-8 * day), used: 10, resetsAt: reset, window: 20_160)
        let late = try polls(from: now.addingTimeInterval(-hour), through: now, resetsAt: reset, window: 20_160) { _ in 12 }
        let history = QuotaHistory(item: try item(window: 20_160, resetsAt: reset), samples: [early] + late, now: now)
        #expect(history.bridges.isEmpty)
        #expect(history.gaps.contains { $0.start == history.domain.lowerBound && $0.end == late.first?.attemptedAt })
    }

    @Test("Lone readings join as dots")
    func singles() throws {
        let reset = now.addingTimeInterval(2 * day)
        let a = try sample(at: now.addingTimeInterval(-3 * day), used: 40, resetsAt: reset)
        let b = try sample(at: now.addingTimeInterval(-2 * day), used: 45, resetsAt: reset)
        let run = try polls(from: now.addingTimeInterval(-2 * hour), through: now, resetsAt: reset) { 60 + $0 / 1_800 }
        let history = QuotaHistory(item: try item(window: 10_080, resetsAt: reset), samples: [a, b] + run, now: now)
        #expect(history.isolated.map(\.time) == [a.attemptedAt, b.attemptedAt])
        #expect(history.bridges.map(\.from.time) == [a.attemptedAt, b.attemptedAt])
    }

    @Test("A five-hour window bridges a hole inside it")
    func shortWindow() throws {
        let reset = now.addingTimeInterval(2 * hour)
        let early = try polls(from: now.addingTimeInterval(-2.5 * hour), through: now.addingTimeInterval(-2 * hour), resetsAt: reset, window: 300) { _ in 20 }
        let late = try polls(from: now.addingTimeInterval(-hour), through: now, resetsAt: reset, window: 300) { _ in 25 }
        let history = QuotaHistory(item: try item(window: 300, resetsAt: reset), samples: early + late, now: now)
        #expect(history.domain.upperBound == reset)
        #expect(history.bridges.map(\.to.time) == [late.first?.attemptedAt])
    }
}

@MainActor
private final class ScriptedQuotaStore: QuotaHistoryStore {
    var nextResult: [QuotaSample]?
    func quotaHistory(_ metric: MetricState, from: Date, now: Date) async -> [QuotaSample]? { nextResult }
}

@Suite("History cache quota preservation")
struct HistoryCacheQuotaTests {
    @Test("A failed quota history read preserves cached samples while an empty read clears them")
    @MainActor
    func failedReadPreservesCache() async throws {
        let reset = now.addingTimeInterval(2 * hour)
        let target = try item(window: 300, resetsAt: reset, used: 70)
        let good = try [sample(at: now, used: 70, resetsAt: reset, window: 300)]
        let store = ScriptedQuotaStore()
        let cache = HistoryCache()

        store.nextResult = good
        #expect(await cache.loadQuota(target, store: store, now: now) == good)
        #expect(cache.quota(target.id) == good)

        // Failed database read (`nil`) keeps the last good cached samples
        store.nextResult = nil
        #expect(await cache.loadQuota(target, store: store, now: now) == good)
        #expect(cache.quota(target.id) == good)

        // Genuine empty read (`[]`) replaces the cache
        store.nextResult = []
        #expect(await cache.loadQuota(target, store: store, now: now).isEmpty)
        #expect(cache.quota(target.id) == [])
    }
}
