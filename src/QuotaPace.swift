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

    /// The weekly percentage at `t`: a rise is spread over the time between its two readings and a fall
    /// happens at its reading, as the chart draws it.
    static func percent(_ week: Week, at t: Double) -> Double {
        var before = QuotaPoint(t: week.start, percent: 0, resets: week.end)
        for point in week.points {
            if t < point.t {
                if point.percent < before.percent { return before.percent }
                let span = point.t - before.t
                return span > 0 ? before.percent + (point.percent - before.percent) * (t - before.t) / span : point.percent
            }
            before = point
        }
        return before.percent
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
        if abs(percent(rising, at: start + 2 * hour) - 4) > 0.01 { problems.append("percent halfway between 2 and 6 was \(percent(rising, at: start + 2 * hour)), want 4") }
        if abs(percent(fell, at: start + 6.5 * hour) - 12) > 0.01 { problems.append("percent just before a fall was \(percent(fell, at: start + 6.5 * hour)), want 12") }
        let idle = Week(start: start, end: end, points: [point(1, 2)], drops: [])
        if projection(idle, now: start + 30 * hour) != nil { problems.append("a flat week got a projection") }
        let readings = fixture(now: start + 2 * 86_400_000)
        if week(readings, now: start + 2 * 86_400_000) == nil { problems.append("fixture readings gave no week") }
        let many = fixture(now: start + 2 * 86_400_000, weeksBack: 3)
        if weeks(many).count != 4 { problems.append("four weeks of readings gave \(weeks(many).count) weeks") }
        if weeks(many).map({ $0.end }) != weeks(many).map({ $0.end }).sorted() { problems.append("weeks are not oldest first") }
        if week(readings, now: readings.last!.resets! + 1) != nil { problems.append("a finished week was shown") }
        return problems + modelSelfTestProblems()
    }
}

// MARK: - Split by model

/// The model families the weekly limit is spent on, as the pace chart splits them.
enum PaceModel: String, CaseIterable {
    case opus, sonnet, fable, haiku

    var title: String { rawValue.capitalized }

    var colour: NSColor {
        switch self {
        case .opus: return NSColor(srgbRed: 0.62, green: 0.55, blue: 0.95, alpha: 1)
        case .sonnet: return NSColor(srgbRed: 0.40, green: 0.78, blue: 0.72, alpha: 1)
        case .fable: return NSColor(srgbRed: 0.95, green: 0.62, blue: 0.78, alpha: 1)
        case .haiku: return NSColor(srgbRed: 0.62, green: 0.66, blue: 0.72, alpha: 1)
        }
    }

    /// "claude-opus-5-5" is Opus; an id of no family is left out.
    static func of(_ id: String) -> PaceModel? { allCases.first { id.contains($0.rawValue) } }
}

/// One hour of list-price spend per model, from pace-models.json.
struct ModelSlice {
    let t: Double
    let spend: [PaceModel: Double]
}

struct ModelSpend {
    let readAt: Double
    let slices: [ModelSlice]
}

extension QuotaPace {
    static let hourMs: Double = 3_600_000

    static func loadModelSpend(_ file: URL = cacheDir.appendingPathComponent("pace-models.json")) -> ModelSpend? {
        guard let data = try? Data(contentsOf: file),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let readAt = (object["read_at"] as? NSNumber)?.doubleValue,
            let rows = object["slices"] as? [[Any]]
        else { return nil }
        var slices: [ModelSlice] = []
        for row in rows {
            guard row.count == 2, let t = (row[0] as? NSNumber)?.doubleValue, let costs = row[1] as? [String: Any] else { continue }
            var spend: [PaceModel: Double] = [:]
            for (id, cost) in costs {
                if let model = PaceModel.of(id), let dollars = (cost as? NSNumber)?.doubleValue { spend[model, default: 0] += dollars }
            }
            slices.append(ModelSlice(t: t, spend: spend))
        }
        return ModelSpend(readAt: readAt, slices: slices)
    }

    /// What turns a model's list-price dollars into points of the weekly limit.
    struct Calibration {
        /// List-price dollars (Fable's counted at its weight) that fill the weekly limit.
        let cap: Double
        /// How many times its list price Fable counts in the limit.
        let fableWeight: Double
        /// True when the account's own Fable share fixed the weight; false when it is assumed to be 1.
        let measured: Bool
    }

    /// The current week gives two equations: the percentage is the other models' spend plus Fable's
    /// weighted spend over the cap, and the account says how many of those points are Fable's. With both
    /// known the cap and the weight follow; without the Fable share, Fable is taken at its list price.
    static func calibrate(_ slices: [ModelSlice], week: Week, now: Double, fableUsed: Double?) -> Calibration? {
        guard let percent = week.points.last?.percent, percent > 0 else { return nil }
        let since = week.drops.last ?? week.start
        var fable = 0.0
        var others = 0.0
        for slice in slices where slice.t >= since && slice.t < now {
            for (model, dollars) in slice.spend { if model == .fable { fable += dollars } else { others += dollars } }
        }
        if let used = fableUsed, fable > 20, others > 20, percent - used > 3 {
            let cap = 100 * others / (percent - used)
            return Calibration(cap: cap, fableWeight: used * cap / (100 * fable), measured: true)
        }
        guard others + fable > 0 else { return nil }
        return Calibration(cap: 100 * (others + fable) / percent, fableWeight: 1, measured: false)
    }

    /// One week's estimated points per selected model, hour by hour.
    struct Split {
        /// Points an hour over the trailing 6 hours, per model in the order asked.
        let pace: [(t: Double, values: [Double])]
        /// Points used since the week began, per model; a reset pressed scales them to the percentage left.
        let cumulative: [(t: Double, values: [Double])]
    }

    static func split(_ week: Week, slices: [ModelSlice], models: [PaceModel], calibration: Calibration, now: Double) -> Split {
        let end = min(now, week.end)
        let bins = max(0, Int(ceil((end - week.start) / hourMs)))
        var points = Array(repeating: Array(repeating: 0.0, count: bins), count: models.count)
        for slice in slices where slice.t >= week.start && slice.t < end {
            let bin = Int((slice.t - week.start) / hourMs)
            guard bin < bins else { continue }
            for (k, model) in models.enumerated() {
                let weight = model == .fable ? calibration.fableWeight : 1
                points[k][bin] += (slice.spend[model] ?? 0) * weight / calibration.cap * 100
            }
        }
        var factors: [Int: Double] = [:]
        var before = 0.0
        for point in week.points {
            if point.percent < before, before > 0 { factors[Int((point.t - week.start) / hourMs)] = point.percent / before }
            before = point.percent
        }
        var total = Array(repeating: 0.0, count: models.count)
        var pace: [(t: Double, values: [Double])] = []
        var cumulative: [(t: Double, values: [Double])] = []
        for bin in 0..<bins {
            if let factor = factors[bin] { total = total.map { $0 * factor } }
            for k in models.indices { total[k] += points[k][bin] }
            let span = Double(min(6, bin + 1))
            let rates = models.indices.map { k in (max(0, bin - 5)...bin).reduce(0.0) { $0 + points[k][$1] } / span }
            let t = min(week.start + Double(bin + 1) * hourMs, end)
            pace.append((t, rates))
            cumulative.append((t, total))
        }
        return Split(pace: pace, cumulative: cumulative)
    }

    /// Hourly spend for the fixture weeks: the same spend every day, so the estimate is checkable.
    static func fixtureSlices(now: Double, weeksBack: Int) -> [ModelSlice] {
        let end = now + 5 * 86_400_000
        var slices: [ModelSlice] = []
        var t = end - Double(weeksBack + 1) * weekMs
        while t < now {
            let hour = Int(t / hourMs) % 24
            if hour >= 8 && hour < 20 {
                slices.append(ModelSlice(t: t, spend: [.opus: 6, .sonnet: 4, .fable: 1.5, .haiku: 0.1]))
            }
            t += hourMs
        }
        return slices
    }

    static func modelSelfTestProblems() -> [String] {
        var problems: [String] = []
        let start = 1_000_000_000_000.0
        let end = start + weekMs
        // A week at a cap of $2000 where Fable counts twice: 1360 of other spend is 68 points, 270 of Fable is 27.
        var slices: [ModelSlice] = []
        for hour in 0..<100 { slices.append(ModelSlice(t: start + Double(hour) * hourMs, spend: [.opus: 13.6, .fable: 2.7])) }
        let week = Week(start: start, end: end, points: [QuotaPoint(t: start + 100 * hourMs, percent: 95, resets: end)], drops: [])
        guard let calibration = calibrate(slices, week: week, now: start + 100 * hourMs, fableUsed: 27) else { return ["no calibration"] }
        if abs(calibration.cap - 2000) > 1 { problems.append("cap was \(calibration.cap), want 2000") }
        if abs(calibration.fableWeight - 2) > 0.01 { problems.append("Fable weight was \(calibration.fableWeight), want 2") }
        let stacked = split(week, slices: slices, models: [.opus, .fable], calibration: calibration, now: start + 100 * hourMs)
        if let last = stacked.cumulative.last, abs(last.values.reduce(0, +) - 95) > 0.5 {
            problems.append("the models' points add to \(last.values.reduce(0, +)), want 95")
        }
        if let last = stacked.cumulative.last, abs(last.values[1] - 27) > 0.5 { problems.append("Fable's points were \(last.values[1]), want 27") }
        let unmeasured = calibrate(slices, week: week, now: start + 100 * hourMs, fableUsed: nil)
        if unmeasured?.measured != false || unmeasured?.fableWeight != 1 { problems.append("no Fable share must leave the weight at 1") }
        let fell = Week(start: start, end: end, points: [QuotaPoint(t: start + 50 * hourMs, percent: 40, resets: end),
                                                         QuotaPoint(t: start + 60 * hourMs, percent: 10, resets: end)], drops: [start + 60 * hourMs])
        let afterReset = split(fell, slices: slices, models: [.opus], calibration: calibration, now: start + 61 * hourMs)
        if let value = afterReset.cumulative.last?.values[0], value > 40 { problems.append("a reset left \(value) points of Opus, want less than 40") }
        let chartNow = start + 2 * 86_400_000
        let chartWeeks = weeks(fixture(now: chartNow, weeksBack: 1))
        let chartSplits = chartWeeks.map { split($0, slices: fixtureSlices(now: chartNow, weeksBack: 1), models: PaceModel.allCases, calibration: calibration, now: chartNow) }
        let chart = PaceChartView(weeks: chartWeeks, now: chartNow, allWeeks: true, splits: chartSplits, models: [.opus, .fable])
        let lines = chart.tooltipLines(at: chartNow - 3 * 86_400_000)
        if lines.count < 4 { problems.append("the hover readout had \(lines.count) lines, want 4 or more") }
        if !lines.contains(where: { $0.text.contains("%") }) { problems.append("the hover readout names no percentage") }
        if !chart.tooltipLines(at: chartNow + 86_400_000).contains(where: { $0.text.contains("no reading") }) {
            problems.append("a time after now was not marked as having no reading")
        }
        if PaceModel.of("claude-opus-5-5") != .opus || PaceModel.of("claude-haiku-5-5") != .haiku || PaceModel.of("gpt-4") != nil {
            problems.append("model families are not matched")
        }
        return problems
    }
}

/// The chart: points an hour above, the weekly percentage below, over the 7 days of the window or over every
/// week the readings cover. Hovering reads off the numbers at that moment; clicking a week in the all-weeks
/// view asks to focus on it.
final class PaceChartView: NSView {
    private let weeks: [QuotaPace.Week]
    private let now: Double
    /// One run of samples per week, so the line breaks where a week ends.
    private let runs: [[(t: Double, pace: Double)]]
    /// Only a window that has not ended projects.
    private let projection: QuotaPace.Projection?
    private let allWeeks: Bool
    /// The estimated points of every model in `PaceModel.allCases` order, one per week; empty with no spend data.
    private let splits: [QuotaPace.Split]
    /// The models drawn as stacks.
    private let models: [PaceModel]
    private let t0: Double
    private let t1: Double
    /// Called with a week's end when it is clicked in the all-weeks view.
    var onPickWeek: ((Double) -> Void)?
    /// The moment under the cursor; the self-test sets it through CC_SESSIONS_PACE_HOVER.
    private var hover: Double?

    static let size = NSSize(width: 900, height: 300)
    private let left: CGFloat = 40
    private let right: CGFloat = 8
    private let paceTop: CGFloat = 6
    private let paceHeight: CGFloat = 100
    private let percentTop: CGFloat = 120
    private let percentHeight: CGFloat = 150
    private let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)

    init(weeks: [QuotaPace.Week], now: Double, allWeeks: Bool, splits: [QuotaPace.Split] = [], models: [PaceModel] = []) {
        self.weeks = weeks
        self.now = now
        self.allWeeks = allWeeks
        self.splits = splits
        self.models = models
        runs = weeks.map { QuotaPace.series($0, now: min(now, $0.end)) }
        projection = weeks.last.flatMap { $0.end > now ? QuotaPace.projection($0, now: now) : nil }
        t0 = weeks.first?.start ?? 0
        t1 = weeks.last?.end ?? 1
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: Self.size.width).isActive = true
        heightAnchor.constraint(equalToConstant: Self.size.height).isActive = true
        if let fraction = ProcessInfo.processInfo.environment["CC_SESSIONS_PACE_HOVER"].flatMap(Double.init) {
            hover = t0 + (t1 - t0) * fraction
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    private var plotRight: CGFloat { bounds.width - right }

    private func x(_ t: Double) -> CGFloat {
        left + CGFloat((t - t0) / (t1 - t0)) * (plotRight - left)
    }

    private func time(atX x: CGFloat) -> Double? {
        guard x >= left, x <= plotRight else { return nil }
        return t0 + Double((x - left) / (plotRight - left)) * (t1 - t0)
    }

    private func week(at t: Double) -> (index: Int, week: QuotaPace.Week)? {
        weeks.enumerated().first { t >= $0.element.start && t < $0.element.end }.map { ($0.offset, $0.element) }
    }

    /// Indexes into a split's values for the models drawn.
    private var drawn: [Int] { models.compactMap { PaceModel.allCases.firstIndex(of: $0) } }

    private func text(_ string: String, at point: NSPoint, alignRight: Bool = false, centred: Bool = false, colour: NSColor = Palette.dim) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: colour]
        let size = (string as NSString).size(withAttributes: attributes)
        let origin = NSPoint(x: alignRight ? point.x - size.width : (centred ? point.x - size.width / 2 : point.x), y: point.y)
        (string as NSString).draw(at: origin, withAttributes: attributes)
    }

    // MARK: Hover

    /// What the hover box says at `t`: the moment, the real percentage and pace, then each drawn model's
    /// estimated points and its share of all the models' points at that moment.
    func tooltipLines(at t: Double) -> [(text: String, colour: NSColor)] {
        guard let found = week(at: t) else { return [] }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "EEE MMM d, HH:mm"
        var lines: [(text: String, colour: NSColor)] = [(format.string(from: Date(timeIntervalSince1970: t / 1000)), Palette.text)]
        guard t <= now else { return lines + [("no reading yet", Palette.dim)] }
        lines.append((String(format: "weekly limit %.0f%% · %.1f points an hour", QuotaPace.percent(found.week, at: t), QuotaPace.pace(found.week, at: t)), Palette.text))
        if found.index < splits.count, !splits[found.index].cumulative.isEmpty {
            let cumulative = splits[found.index].cumulative
            let bin = min(max(Int((t - found.week.start) / QuotaPace.hourMs), 0), cumulative.count - 1)
            let values = cumulative[bin].values
            let total = values.reduce(0, +)
            for index in drawn {
                let share = total > 0 ? values[index] / total * 100 : 0
                lines.append((String(format: "%@ %.1f points · %.0f%%", PaceModel.allCases[index].title, values[index], share), PaceModel.allCases[index].colour))
            }
        }
        if allWeeks { lines.append(("click to focus this week", Palette.dim)) }
        return lines
    }

    private func drawHover() {
        guard let t = hover, week(at: t) != nil else { return }
        let lines = tooltipLines(at: t)
        let hx = x(t)
        let guide = NSBezierPath()
        guide.move(to: NSPoint(x: hx, y: paceTop))
        guide.line(to: NSPoint(x: hx, y: percentTop + percentHeight))
        Palette.text.withAlphaComponent(0.7).setStroke()
        guide.lineWidth = 0.75
        guide.stroke()
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let width = (lines.map { ($0.text as NSString).size(withAttributes: attributes).width }.max() ?? 0) + 14
        let lineHeight: CGFloat = 14
        let box = NSRect(x: hx + 10 + width > bounds.width ? hx - 10 - width : hx + 10, y: paceTop + 4,
                         width: width, height: CGFloat(lines.count) * lineHeight + 8)
        Palette.panel.setFill()
        let path = NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4)
        path.fill()
        Palette.frame.setStroke()
        path.lineWidth = 0.75
        path.stroke()
        for (i, line) in lines.enumerated() {
            text(line.text, at: NSPoint(x: box.minX + 7, y: box.minY + 5 + CGFloat(i) * lineHeight), colour: line.colour)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        hover = time(atX: convert(event.locationInWindow, from: nil).x)
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        hover = nil
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard allWeeks, let t = time(atX: convert(event.locationInWindow, from: nil).x), let found = week(at: t) else { return }
        onPickWeek?(found.week.end)
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        let stackedPace = splits.flatMap { split in split.pace.map { row in drawn.reduce(0.0) { $0 + row.values[$1] } } }
        let maxPace = max(2, ceil(max(runs.flatMap { $0.map { $0.pace } }.max() ?? 0, stackedPace.max() ?? 0)))
        func paceY(_ v: Double) -> CGFloat { paceTop + paceHeight * (1 - CGFloat(v / maxPace)) }
        func percentY(_ v: Double) -> CGFloat { percentTop + percentHeight * (1 - CGFloat(min(100, max(0, v)) / 100)) }

        // Ticks: a day each in the week view, from the reset's hour of day; a week each in the all-weeks
        // view, labelled with the date it began.
        let tickFormat = DateFormatter()
        tickFormat.locale = Locale(identifier: "en_US_POSIX")
        tickFormat.dateFormat = allWeeks ? "MMM d" : "EEE"
        let step = allWeeks ? QuotaPace.weekMs : 86_400_000
        let ticks = max(1, Int(((t1 - t0) / step).rounded()))
        // Labels closer than 44 points would overlap: show every nth.
        let every = max(1, Int(ceil(44 / ((plotRight - left) / CGFloat(ticks)))))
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
            text(label, at: NSPoint(x: x(t + step / 2), y: percentTop + percentHeight + 6), centred: true)
        }

        // Frames and scale labels.
        for (top, height) in [(paceTop, paceHeight), (percentTop, percentHeight)] {
            Palette.frame.setStroke()
            let box = NSBezierPath(rect: NSRect(x: left, y: top, width: plotRight - left, height: height))
            box.lineWidth = 0.5
            box.stroke()
        }
        text(String(format: "%.0f/h", maxPace), at: NSPoint(x: left - 4, y: paceTop - 1), alignRight: true)
        text("0", at: NSPoint(x: left - 4, y: paceTop + paceHeight - 10), alignRight: true)
        text("100%", at: NSPoint(x: left - 4, y: percentTop - 1), alignRight: true)
        text("0", at: NSPoint(x: left - 4, y: percentTop + percentHeight - 10), alignRight: true)

        // The drawn models, stacked: points an hour above, points used so far below.
        func stack(_ rows: [(t: Double, values: [Double])], y: (Double) -> CGFloat) {
            guard rows.count > 1 else { return }
            for (k, index) in drawn.enumerated() {
                let area = NSBezierPath()
                let lower = rows.map { row in drawn[..<k].reduce(0.0) { $0 + row.values[$1] } }
                area.move(to: NSPoint(x: x(rows[0].t), y: y(lower[0])))
                for (i, row) in rows.enumerated() { area.line(to: NSPoint(x: x(row.t), y: y(lower[i] + row.values[index]))) }
                for i in rows.indices.reversed() { area.line(to: NSPoint(x: x(rows[i].t), y: y(lower[i]))) }
                area.close()
                PaceModel.allCases[index].colour.withAlphaComponent(0.6).setFill()
                area.fill()
            }
        }
        for split in splits {
            stack(split.pace, y: paceY)
            stack(split.cumulative, y: percentY)
        }
        let readingsOnly = drawn.isEmpty || splits.isEmpty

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
            if readingsOnly {
                Palette.blue.withAlphaComponent(0.18).setFill()
                area.fill()
            }
            (readingsOnly ? Palette.blue : Palette.text.withAlphaComponent(0.85)).setStroke()
            line.lineWidth = allWeeks || !readingsOnly ? 1 : 1.5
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
        if now < t1 {
            let marker = NSBezierPath()
            marker.move(to: NSPoint(x: nowX, y: paceTop))
            marker.line(to: NSPoint(x: nowX, y: percentTop + percentHeight))
            Palette.dim.setStroke()
            marker.lineWidth = 0.75
            marker.stroke()
        }
        drawHover()
    }
}
