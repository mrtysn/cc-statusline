import AppKit
import Foundation

// The pace of the weekly limit: how many points an hour the 7-day percentage has been rising, drawn
// as a chart in the Usage window. The percentage comes from quota-readings.jsonl, a line each time
// the account's 7-day figure changed (see logQuotaReading in cc-statusline.js).

/// One line of quota-readings.jsonl.
struct QuotaPoint {
    let t: Double  // ms since 1970, when the change was noticed
    let percent: Double
    let resets: Double?  // ms, when that 7-day window ends
}

enum QuotaPace {
    /// A pace is the points gained over this long.
    static let windowMs: Double = 6 * 3_600_000
    static let sampleMs: Double = 30 * 60_000
    static let weekMs: Double = 7 * 86_400_000
    /// Under this a projection to 100% is not drawn: it would land weeks away.
    static let minPace: Double = 0.05

    struct Week {
        let start: Double
        let end: Double
        /// The week's readings in time order.
        let points: [QuotaPoint]
        /// When the percentage fell: a reset pressed on claude.ai.
        let drops: [Double]
    }

    struct Projection {
        /// Points an hour over the last window.
        let pace: Double
        /// When the percentage reaches 100 at that pace, or nil when that is not before the reset.
        let runOut: Double?
        /// Where the percentage stands at the reset at that pace, capped at 100.
        let atReset: Double
    }

    static func load(_ file: URL = cacheDir.appendingPathComponent("quota-readings.jsonl")) -> [QuotaPoint] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                let t = (object["t"] as? NSNumber)?.doubleValue,
                let percent = (object["seven"] as? NSNumber)?.doubleValue
            else { return nil }
            return QuotaPoint(t: t, percent: percent, resets: (object["seven_resets"] as? NSNumber)?.doubleValue)
        }
    }

    /// Every 7-day window the readings cover, oldest first.
    static func weeks(_ readings: [QuotaPoint]) -> [Week] {
        var byEnd: [Double: [QuotaPoint]] = [:]
        for reading in readings {
            if let end = reading.resets { byEnd[end, default: []].append(reading) }
        }
        return byEnd.keys.sorted().map { end in
            let points = byEnd[end]!.sorted { $0.t < $1.t }
            var drops: [Double] = []
            for i in points.indices.dropFirst() where points[i].percent < points[i - 1].percent {
                drops.append(points[i].t)
            }
            return Week(start: end - weekMs, end: end, points: points, drops: drops)
        }
    }

    /// The window the newest reading belongs to, nil when there is none or it is over.
    static func week(_ readings: [QuotaPoint], now: Double) -> Week? {
        guard let end = readings.last?.resets, end > now else { return nil }
        return weeks(readings).first { $0.end == end }
    }

    /// Points an hour over the `windowMs` before `t` (the whole span so far early in the week). A
    /// reading says the percentage changed since the one before, not when, so each rise is spread over
    /// the time between the two; a fall adds nothing.
    static func pace(_ week: Week, at t: Double) -> Double {
        let low = max(week.start, t - windowMs)
        guard t > low else { return 0 }
        var gained = 0.0
        var before = QuotaPoint(t: week.start, percent: 0, resets: week.end)
        for point in week.points {
            let rise = point.percent - before.percent
            if rise > 0, point.t > before.t {
                let overlap = max(0, min(point.t, t) - max(before.t, low))
                gained += rise * overlap / (point.t - before.t)
            }
            before = point
        }
        return gained / ((t - low) / 3_600_000)
    }

    /// The pace every half hour from the week's first hour to now.
    static func series(_ week: Week, now: Double) -> [(t: Double, pace: Double)] {
        var out: [(t: Double, pace: Double)] = []
        var t = week.start + 3_600_000
        while t < now {
            out.append((t, pace(week, at: t)))
            t += sampleMs
        }
        out.append((now, pace(week, at: now)))
        return out
    }

    static func projection(_ week: Week, now: Double) -> Projection? {
        guard let last = week.points.last else { return nil }
        let rate = pace(week, at: now)
        guard rate >= minPace else { return nil }
        let hoursLeft = week.end > now ? (week.end - now) / 3_600_000 : 0
        let atReset = min(100, last.percent + rate * hoursLeft)
        let hoursToFull = (100 - last.percent) / rate
        let runOut = now + hoursToFull * 3_600_000
        return Projection(pace: rate, runOut: runOut < week.end ? runOut : nil, atReset: atReset)
    }

    /// Made-up readings for the self-test: the week ending `daysLeft` days from `now`, with a reset
    /// pressed part-way, and `weeksBack` complete weeks before it.
    static func fixture(now: Double, daysLeft: Double = 5, weeksBack: Int = 0) -> [QuotaPoint] {
        let steps = [2.0, 3, 1, 0, 4, 3, 2, 0]
        var points: [QuotaPoint] = []
        for back in stride(from: weeksBack, through: 0, by: -1) {
            let end = now + daysLeft * 86_400_000 - Double(back) * weekMs
            let limit = back == 0 ? now : end
            var percent = 0.0
            var t = end - weekMs + 3 * 3_600_000
            var k = back
            while t < limit {
                if k == 9 { percent = (percent * 0.2).rounded() } else { percent = min(100, percent + steps[k % steps.count]) }
                points.append(QuotaPoint(t: t, percent: percent, resets: end))
                t += 3 * 3_600_000
                k += 1
            }
        }
        return points
    }

    static func selfTestProblems() -> [String] {
        var problems: [String] = []
        let start = 1_000_000_000_000.0
        let hour = 3_600_000.0
        let end = start + weekMs
        func point(_ hours: Double, _ percent: Double) -> QuotaPoint {
            QuotaPoint(t: start + hours * hour, percent: percent, resets: end)
        }
        let rising = Week(start: start, end: end, points: [point(1, 2), point(3, 6), point(6, 12)], drops: [])
        let steady = pace(rising, at: start + 6 * hour)
        if abs(steady - 2.0) > 0.01 { problems.append("pace over six rising hours was \(steady), want 2.0") }
        let fell = Week(start: start, end: end, points: rising.points + [point(7, 5)], drops: [start + 7 * hour])
        let afterFall = pace(fell, at: start + 7 * hour)
        if abs(afterFall - 10.0 / 6.0) > 0.01 { problems.append("pace across a reset was \(afterFall), want 1.667") }
        guard let run = projection(fell, now: start + 7 * hour) else { return problems + ["no projection at 1.67 points an hour"] }
        if let runOut = run.runOut, abs((runOut - (start + 7 * hour)) / hour - 57) > 0.5 {
            problems.append("run-out was \((runOut - start) / hour) hours in, want about 64")
        } else if run.runOut == nil {
            problems.append("a run-out 57 hours away is before the reset but was not reported")
        }
        let idle = Week(start: start, end: end, points: [point(1, 2)], drops: [])
        if projection(idle, now: start + 30 * hour) != nil { problems.append("a flat week got a projection") }
        let readings = fixture(now: start + 2 * 86_400_000)
        if week(readings, now: start + 2 * 86_400_000) == nil { problems.append("fixture readings gave no week") }
        let many = fixture(now: start + 2 * 86_400_000, weeksBack: 3)
        if weeks(many).count != 4 { problems.append("four weeks of readings gave \(weeks(many).count) weeks") }
        if weeks(many).map({ $0.end }) != weeks(many).map({ $0.end }).sorted() { problems.append("weeks are not oldest first") }
        if week(readings, now: readings.last!.resets! + 1) != nil { problems.append("a finished week was shown") }
        return problems
    }
}

/// The chart: points an hour above, the weekly percentage below, over the 7 days of the window.
final class PaceChartView: NSView {
    private let weeks: [QuotaPace.Week]
    private let now: Double
    /// One run of samples per week, so the line breaks where a week ends.
    private let runs: [[(t: Double, pace: Double)]]
    /// Only the single-week view projects.
    private let projection: QuotaPace.Projection?
    private let allWeeks: Bool
    private let t0: Double
    private let t1: Double

    static func size(allWeeks: Bool) -> NSSize { NSSize(width: allWeeks ? 560 : 420, height: 176) }
    private let left: CGFloat = 36
    private let right: CGFloat = 8
    private let paceTop: CGFloat = 6
    private let paceHeight: CGFloat = 58
    private let percentTop: CGFloat = 76
    private let percentHeight: CGFloat = 76

    /// `weeks` is the current week alone, or every week the readings cover (`allWeeks`).
    init(weeks: [QuotaPace.Week], now: Double, allWeeks: Bool) {
        self.weeks = weeks
        self.now = now
        self.allWeeks = allWeeks
        runs = weeks.map { QuotaPace.series($0, now: min(now, $0.end)) }
        projection = allWeeks ? nil : weeks.last.flatMap { QuotaPace.projection($0, now: now) }
        t0 = weeks.first?.start ?? 0
        t1 = weeks.last?.end ?? 1
        let size = Self.size(allWeeks: allWeeks)
        super.init(frame: NSRect(origin: .zero, size: size))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: size.width).isActive = true
        heightAnchor.constraint(equalToConstant: size.height).isActive = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    private func x(_ t: Double) -> CGFloat {
        left + CGFloat((t - t0) / (t1 - t0)) * (bounds.width - left - right)
    }

    private func text(_ string: String, at point: NSPoint, alignRight: Bool = false, centred: Bool = false) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .regular), .foregroundColor: Palette.dim,
        ]
        let size = (string as NSString).size(withAttributes: attributes)
        let origin = NSPoint(x: alignRight ? point.x - size.width : (centred ? point.x - size.width / 2 : point.x), y: point.y)
        (string as NSString).draw(at: origin, withAttributes: attributes)
    }

    override func draw(_ dirtyRect: NSRect) {
        let maxPace = max(2, ceil(runs.flatMap { $0.map { $0.pace } }.max() ?? 0))
        func paceY(_ v: Double) -> CGFloat { paceTop + paceHeight * (1 - CGFloat(v / maxPace)) }
        func percentY(_ v: Double) -> CGFloat { percentTop + percentHeight * (1 - CGFloat(min(100, max(0, v)) / 100)) }
        let plotRight = bounds.width - right

        // Ticks: a day each in the week view, from the reset's hour of day; a week each in the all-weeks
        // view, labelled with the date it began.
        let tickFormat = DateFormatter()
        tickFormat.locale = Locale(identifier: "en_US_POSIX")
        tickFormat.dateFormat = allWeeks ? "MMM d" : "EEE"
        let step = allWeeks ? QuotaPace.weekMs : 86_400_000
        let ticks = max(1, Int(((t1 - t0) / step).rounded()))
        // Labels closer than 40 points would overlap: show every nth.
        let every = max(1, Int(ceil(40 / ((bounds.width - left - right) / CGFloat(ticks)))))
        Palette.frame.withAlphaComponent(0.5).setStroke()
        for index in 0..<ticks {
            let t = t0 + Double(index) * step
            let line = NSBezierPath()
            line.move(to: NSPoint(x: x(t), y: paceTop))
            line.line(to: NSPoint(x: x(t), y: percentTop + percentHeight))
            line.lineWidth = 0.5
            line.stroke()
            guard index % every == 0 else { continue }
            let label = tickFormat.string(from: Date(timeIntervalSince1970: t / 1000 + (allWeeks ? 0 : 12 * 3600)))
            text(label, at: NSPoint(x: x(t + step / 2), y: percentTop + percentHeight + 5), centred: true)
        }

        // Frames and scale labels.
        for (top, height) in [(paceTop, paceHeight), (percentTop, percentHeight)] {
            Palette.frame.setStroke()
            let box = NSBezierPath(rect: NSRect(x: left, y: top, width: plotRight - left, height: height))
            box.lineWidth = 0.5
            box.stroke()
        }
        text(String(format: "%.0f/h", maxPace), at: NSPoint(x: left - 4, y: paceTop - 1), alignRight: true)
        text("0", at: NSPoint(x: left - 4, y: paceTop + paceHeight - 9), alignRight: true)
        text("100%", at: NSPoint(x: left - 4, y: percentTop - 1), alignRight: true)
        text("0", at: NSPoint(x: left - 4, y: percentTop + percentHeight - 9), alignRight: true)

        // Pace line, one run per week.
        for samples in runs where samples.count > 1 {
            let area = NSBezierPath()
            let line = NSBezierPath()
            area.move(to: NSPoint(x: x(samples[0].t), y: paceY(0)))
            for (i, s) in samples.enumerated() {
                let p = NSPoint(x: x(s.t), y: paceY(s.pace))
                area.line(to: p)
                i == 0 ? line.move(to: p) : line.line(to: p)
            }
            area.line(to: NSPoint(x: x(samples.last!.t), y: paceY(0)))
            area.close()
            Palette.blue.withAlphaComponent(0.18).setFill()
            area.fill()
            Palette.blue.setStroke()
            line.lineWidth = allWeeks ? 1 : 1.5
            line.lineJoinStyle = .round
            line.stroke()
        }

        // Percentage line: a rise is drawn between its two readings, a fall straight down at the reading.
        let nowX = x(min(now, t1))
        var lastPercent = 0.0
        for week in weeks {
            let percent = NSBezierPath()
            percent.move(to: NSPoint(x: x(week.start), y: percentY(0)))
            var before = QuotaPoint(t: week.start, percent: 0, resets: week.end)
            for point in week.points {
                if point.percent < before.percent { percent.line(to: NSPoint(x: x(point.t), y: percentY(before.percent))) }
                percent.line(to: NSPoint(x: x(point.t), y: percentY(point.percent)))
                before = point
            }
            percent.line(to: NSPoint(x: x(min(now, week.end)), y: percentY(before.percent)))
            Palette.threshold(before.percent).setStroke()
            percent.lineWidth = allWeeks ? 1 : 1.5
            percent.lineJoinStyle = .round
            percent.stroke()
            lastPercent = before.percent
        }

        // The projection at the current pace, to 100% or to the reset.
        if let run = projection {
            let tip: (t: Double, v: Double) = run.runOut.map { ($0, 100.0) } ?? (t1, run.atReset)
            let dashed = NSBezierPath()
            dashed.move(to: NSPoint(x: nowX, y: percentY(lastPercent)))
            dashed.line(to: NSPoint(x: x(tip.t), y: percentY(tip.v)))
            (run.runOut != nil ? Palette.red : Palette.yellow).setStroke()
            dashed.lineWidth = 1
            dashed.setLineDash([3, 3], count: 2, phase: 0)
            dashed.stroke()
        }

        // Resets pressed, and now.
        for t in weeks.flatMap({ $0.drops }) {
            let line = NSBezierPath()
            line.move(to: NSPoint(x: x(t), y: paceTop))
            line.line(to: NSPoint(x: x(t), y: percentTop + percentHeight))
            Palette.orange.setStroke()
            line.lineWidth = 1
            line.setLineDash([2, 2], count: 2, phase: 0)
            line.stroke()
        }
        let marker = NSBezierPath()
        marker.move(to: NSPoint(x: nowX, y: paceTop))
        marker.line(to: NSPoint(x: nowX, y: percentTop + percentHeight))
        Palette.dim.setStroke()
        marker.lineWidth = 0.75
        marker.stroke()
    }
}
