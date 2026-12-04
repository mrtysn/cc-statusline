import AppKit

// MARK: - Agent durations

/// One unit of work as agents-shared's record-agent-durations job wrote it to view.json: working
/// minutes forecast from its design's length, the forecast's upper bound, and the minutes worked.
struct DurationUnit: Decodable {
    let name: String
    let repo: String
    let running: Bool
    let forecast_min: Double?
    let bound_min: Double?
    let worked_min: Double
    let agents: Int
}

/// How closed units landed against their forecasts: the typical miss factor and how often the bound held.
struct DurationScore: Decodable {
    let n: Int
    let miss: Double
    let held: Double
}

struct DurationSessionCount: Decodable {
    let running: Int
    let over: Int
}

/// What is left for the open units together, as the job worked it out; no number when it had too few earlier runs.
struct DurationTotal: Decodable {
    let units: Int
    let past_bound: Int
    let runs: Int
    let low_min: Double?
    let mid_min: Double?
    let high_min: Double?
}

struct DurationView: Decodable {
    let read_at: Double
    let activations: Int
    let open: [DurationUnit]
    let closed: [DurationUnit]
    let sessions: [String: DurationSessionCount]
    let live: DurationScore?
    let replay: DurationScore?
    let total: DurationTotal?
}

/// The job's files and its script. The app computes no forecast and knows none of the adapter
/// file's rules: it reads view.json, and edits the adapter through the script's `adapter` verbs.
enum Durations {
    static let label = "local.record-agent-durations"
    /// Seconds between the job's runs, as its manifest sets them.
    static let every: Double = 600

    static var stateDir: URL {
        selfTest ? selfTestRoot.appendingPathComponent("state/agent-durations")
            : xdgDir("XDG_STATE_HOME", fallback: ".local/state").appendingPathComponent("agents-shared/agent-durations")
    }

    /// The script in the agents-shared checkout the subagent-guard hook link resolves to, or nil.
    static var script: URL? {
        let url = SpawnBudget.hookLink.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/record-agent-durations.py")
        return fm.fileExists(atPath: url.path) ? url : nil
    }

    private static var cached: (view: DurationView?, file: FileIdentity?, checked: Date)?

    /// view.json, read again only when the file changed; the file is looked at every ten seconds at most,
    /// because every session row asks.
    static func view() -> DurationView? {
        if let cached, Date().timeIntervalSince(cached.checked) < 10, !selfTest { return cached.view }
        let path = stateDir.appendingPathComponent("view.json")
        let file = fileIdentity(path.path)
        if let cached, cached.file == file, file != nil {
            self.cached = (cached.view, file, Date())
            return cached.view
        }
        let view = (try? Data(contentsOf: path)).flatMap { try? JSONDecoder().decode(DurationView.self, from: $0) }
        cached = (view, file, Date())
        return view
    }

    /// Under a live session's state: how many of its units have a sub-agent out, and how many of those
    /// have passed their forecast. Nothing once the reading is older than three runs.
    static func sessionCaption(_ id: String, now: Date = Date()) -> (text: String, over: Bool)? {
        guard let view = view(), now.timeIntervalSince1970 - view.read_at < 3 * every,
              let count = view.sessions[id], count.running > 0 else { return nil }
        let units = count.running == 1 ? "1 unit" : "\(count.running) units"
        if count.over == 0 { return ("\(units) inside forecast", false) }
        return (count.running == 1 ? "1 unit over forecast" : "\(count.over) of \(units) over forecast", true)
    }

    static func hours(_ minutes: Double) -> String { String(format: "%.1f h", minutes / 60) }

    /// Where a unit stands against its forecast, and how loud that is: 0 inside, 1 over the forecast,
    /// 2 over the upper bound.
    static func standing(_ unit: DurationUnit) -> (text: String, level: Int) {
        guard let forecast = unit.forecast_min else { return ("no forecast", 0) }
        let left = forecast - unit.worked_min
        if left >= 0 { return ("\(hours(left)) left", 0) }
        if let bound = unit.bound_min, unit.worked_min > bound { return ("\(hours(-left)) over", 2) }
        return ("\(hours(-left)) over", 1)
    }

    /// The line to read first: the open unit furthest past its forecast, or that none is; `level` is the
    /// worst unit's standing. `left` is what remains for the units inside their bound, together.
    static func headline(_ view: DurationView?) -> (text: String, left: String, level: Int) {
        guard let view else { return ("No reading yet.", "", 0) }
        if view.open.isEmpty { return ("No unit is open.", "", 0) }
        let over = view.open.filter { standing($0).level > 0 }
        var text = "Nothing needs a look."
        var level = 0
        if let worst = over.max(by: { $0.worked_min - ($0.forecast_min ?? 0) < $1.worked_min - ($1.forecast_min ?? 0) }) {
            level = over.map { standing($0).level }.max() ?? 1
            text = "Look at \(worst.name): \(standing(worst).text)."
            if over.count > 1 { text += " \(over.count) of \(view.open.count) open units are over." }
        }
        var left = ""
        if let total = view.total, let low = total.low_min, let mid = total.mid_min, let high = total.high_min {
            let units = total.units == 1 ? "unit" : "\(total.units) units"
            let which = total.past_bound > 0 ? "the other \(units)" : total.units == 1 ? "the 1 unit" : "all \(units)"
            left = "About \(hours(mid)) left for \(which), between \(String(format: "%.1f", low / 60)) and \(hours(high))."
        }
        return (text, left, level)
    }

    /// The exit status launchd holds for the job's last run; nil when the job is not loaded.
    static func lastExit() -> Int? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = ["list", label]
        let out = Pipe()
        task.standardOutput = out
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        let data = (try? out.fileHandleForReading.readToEnd()) ?? Data()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return nil }
        let text = String(data: data ?? Data(), encoding: .utf8) ?? ""
        guard let range = text.range(of: #""LastExitStatus" = (\d+);"#, options: .regularExpression) else { return 0 }
        return Int(text[range].filter(\.isNumber)) ?? 0
    }

    /// Whether the job is keeping the reading fresh, in one line. `exit` is `lastExit()`'s answer.
    static func health(_ view: DurationView?, exit: Int?, now: Date = Date()) -> (text: String, bad: Bool) {
        guard let exit else {
            return ("The job is not installed: nothing refreshes these numbers. Install it from agents-shared's jobs/record-agent-durations with project-lifecycle install.", true)
        }
        guard let view else { return ("No reading yet. Refresh Now makes the first one.", true) }
        let age = now.timeIntervalSince1970 - view.read_at
        let read = "Read \(ago(view.read_at * 1000)) ago."
        if exit != 0 { return ("\(read) The job's last run failed.", true) }
        if age > 3 * every { return ("\(read) Late: the job should read every 10 minutes.", true) }
        return (read, false)
    }

    /// Runs the script with these arguments; the self-test points it at its own config folder.
    static func run(_ args: [String], input: Data? = nil) -> (ok: Bool, out: String, err: String) {
        guard let script else {
            return (false, "", "agents-shared's record-agent-durations.py is not found through \(SpawnBudget.hookLink.path)")
        }
        let process = scriptProcess(URL(fileURLWithPath: "/usr/bin/env"), ["python3", script.path] + args)
        if selfTest { process.environment?["XDG_CONFIG_HOME"] = selfTestRoot.appendingPathComponent("xdg").path }
        let stdin = Pipe(), out = Pipe(), err = Pipe()
        process.standardInput = stdin
        process.standardOutput = out
        process.standardError = err
        do { try process.run() } catch { return (false, "", "could not run \(script.path): \(error.localizedDescription)") }
        if let input { stdin.fileHandleForWriting.write(input) }
        stdin.fileHandleForWriting.closeFile()
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let message = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "record-agent-durations: ", with: "")
            .replacingOccurrences(of: home.path, with: "~")
        return (process.terminationStatus == 0, String(decoding: stdout, as: UTF8.self), message)
    }

    /// The form's fields, in order: the adapter file's key, the label, and an example.
    static let fields: [(key: String, label: String, example: String)] = [
        ("unit_pattern", "Unit pattern", #"units? (\d+)   a regex over a sub-agent's label; ( ) holds the unit number"#),
        ("design_glob", "Design files", "docs/design/{unit:02d}-*.md   under the repo; sizes the forecast"),
        ("gate_records", "Gate records", ".git/gate   a folder of gate record .json files"),
        ("done_file", "Done file", "docs/PROGRESS.md   the repo's list of finished units"),
        ("done_pattern", "Done pattern", #"^\| *(\d+) .*\| Verified \|$   a regex per line of the done file"#),
        ("regimes", "Regimes", "features=1-33,47; review=34-44   units worked the same way"),
    ]

    /// The adapter file's repos as the form shows them: each key's value as text.
    static func adapter() -> (repos: [String: [String: String]], error: String?) {
        let result = run(["adapter", "show"])
        guard result.ok, let object = try? JSONSerialization.jsonObject(with: Data(result.out.utf8)) as? [String: Any] else {
            return ([:], result.err.isEmpty ? "the adapter file could not be read" : result.err)
        }
        var repos: [String: [String: String]] = [:]
        for (repo, value) in object["repos"] as? [String: Any] ?? [:] {
            var entry: [String: String] = [:]
            for (key, field) in value as? [String: Any] ?? [:] {
                if let regimes = field as? [String: Any] {
                    entry[key] = regimes.keys.sorted().map { "\($0)=\(regimes[$0] ?? "")" }.joined(separator: "; ")
                } else {
                    entry[key] = "\(field)"
                }
            }
            repos[repo] = entry
        }
        return (repos, nil)
    }
}

/// Session ▸ Agent Durations…: the units agents are working on against their forecasts, whether the
/// job that reads them is running, and a form over the file that says which repos have units.
final class DurationsWindow: NSWindowController {
    private let headline = NSTextField(wrappingLabelWithString: "")
    private let leftLabel = NSTextField(wrappingLabelWithString: "")
    private let healthLabel = NSTextField(wrappingLabelWithString: "")
    private let refreshButton = NSButton(title: "Refresh Now", target: nil, action: nil)
    fileprivate let report = NSTextView()
    fileprivate let repoPopup = NSPopUpButton()
    fileprivate let repoField = NSTextField()
    fileprivate var inputs: [String: NSTextField] = [:]
    private let saveButton = NSButton(title: "Save", target: nil, action: nil)
    private let formButton = NSButton(title: "", target: nil, action: nil)
    /// The repo settings: hidden until asked for, since the numbers are what the window is opened for.
    private var formViews: [NSView] = []
    fileprivate var formShown: Bool { !(formViews.first?.isHidden ?? true) }
    fileprivate let removeButton = NSButton(title: "Remove…", target: nil, action: nil)
    fileprivate let message = NSTextField(wrappingLabelWithString: "")
    private var repos: [String: [String: String]] = [:]
    private var shown: FileIdentity?
    /// Runs the tracker once; the self-test puts its own in.
    var runTracker: () -> (ok: Bool, err: String) = {
        let result = Durations.run(["run"])
        return (result.ok, result.err)
    }
    /// The job's last exit status; the self-test puts its own in.
    var jobExit: () -> Int? = Durations.lastExit

    private static let addTitle = "Add a repo…"
    /// Closed units listed; the tracker's page has them all.
    private static let closedShown = 5

    init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 470),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Agent Durations"
        window.appearance = NSAppearance(named: .darkAqua)
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 620, height: 360)
        super.init(window: window)
        guard let content = window.contentView else { return }
        content.wantsLayer = true
        content.layer?.backgroundColor = Palette.background.cgColor

        headline.font = NSFont.systemFont(ofSize: 14, weight: .semibold)
        headline.textColor = Palette.text
        headline.setContentHuggingPriority(.defaultLow, for: .horizontal)
        healthLabel.font = NSFont.systemFont(ofSize: 11)
        leftLabel.font = NSFont.systemFont(ofSize: 12)
        leftLabel.textColor = Palette.text
        refreshButton.target = self
        refreshButton.action = #selector(refreshNow)
        refreshButton.bezelStyle = .rounded
        refreshButton.toolTip = "Reads the transcripts that changed and rebuilds the forecasts now, instead of at the job's next run"
        refreshButton.setContentHuggingPriority(.required, for: .horizontal)
        refreshButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        let top = NSStackView(views: [headline, refreshButton])
        top.orientation = .horizontal
        top.alignment = .top
        top.spacing = 12

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        report.isEditable = false
        report.isSelectable = true
        report.backgroundColor = Palette.panel
        report.textContainerInset = NSSize(width: 12, height: 10)
        report.isVerticallyResizable = true
        report.isHorizontallyResizable = false
        report.textContainer?.widthTracksTextView = true
        report.autoresizingMask = [.width]
        report.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = report
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 200).isActive = true

        let formTitle = caption("Repos with units", Palette.text, size: 12, weight: .semibold)
        repoPopup.target = self
        repoPopup.action = #selector(pickRepo)
        repoPopup.toolTip = "The repos whose sub-agents are grouped into units and forecast"
        repoPopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        repoPopup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        (repoPopup.cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingMiddle
        formTitle.setContentHuggingPriority(.required, for: .horizontal)
        formTitle.setContentCompressionResistancePriority(.required, for: .horizontal)
        let titleRow = NSStackView(views: [formTitle, repoPopup])
        titleRow.orientation = .horizontal
        titleRow.spacing = 10

        var rows: [[NSView]] = [[caption("Repo folder"), repoField]]
        repoField.placeholderString = "/full/path/to/the/repo"
        for field in Durations.fields {
            let input = NSTextField()
            input.placeholderString = field.example
            inputs[field.key] = input
            rows.append([caption(field.label), input])
        }
        for input in [repoField] + Durations.fields.compactMap({ inputs[$0.key] }) {
            input.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            input.lineBreakMode = .byTruncatingMiddle
            input.cell?.usesSingleLineMode = true
            input.setContentHuggingPriority(.defaultLow, for: .horizontal)
            input.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            input.widthAnchor.constraint(greaterThanOrEqualToConstant: 420).isActive = true
        }
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 6
        grid.columnSpacing = 10
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline

        saveButton.target = self
        saveButton.action = #selector(saveEntry)
        saveButton.bezelStyle = .rounded
        saveButton.keyEquivalent = "\r"
        removeButton.target = self
        removeButton.action = #selector(askRemove)
        removeButton.bezelStyle = .rounded
        message.font = NSFont.systemFont(ofSize: 11)
        message.textColor = Palette.dim
        message.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [saveButton, removeButton])
        buttons.orientation = .horizontal
        buttons.alignment = .firstBaseline
        buttons.spacing = 10
        formButton.target = self
        formButton.action = #selector(toggleForm)
        formButton.bezelStyle = .rounded
        formButton.toolTip = "Which repos have units, and how a unit, its design file and its finish are found"
        formButton.setContentHuggingPriority(.required, for: .horizontal)
        let bottom = NSStackView(views: [formButton, message])
        bottom.orientation = .horizontal
        bottom.alignment = .firstBaseline
        bottom.spacing = 10
        formViews = [titleRow, grid, buttons]
        showForm(false)

        let stack = NSStackView(views: [top, leftLabel, healthLabel, scroll, bottom, titleRow, grid, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.setCustomSpacing(4, after: top)
        stack.setCustomSpacing(4, after: leftLabel)
        stack.setCustomSpacing(12, after: scroll)
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        var constraints = [
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ]
        for view in [top, leftLabel, healthLabel, scroll, bottom, titleRow, grid, buttons] as [NSView] {
            constraints.append(view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32))
        }
        NSLayoutConstraint.activate(constraints)
        reload(force: true)
        loadRepos(select: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private func caption(_ text: String, _ colour: NSColor = Palette.dim, size: CGFloat = 11, weight: NSFont.Weight = .regular) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = NSFont.systemFont(ofSize: size, weight: weight)
        field.textColor = colour
        return field
    }

    @objc fileprivate func toggleForm() { showForm(!formShown) }

    private func showForm(_ shown: Bool) {
        for view in formViews { view.isHidden = !shown }
        formButton.title = shown ? "Hide Repo Settings" : "Repo Settings…"
    }

    func show() {
        reload(force: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Called on every refresh of the session list: redraws only when the job wrote a new reading.
    func reloadIfVisible() {
        if window?.isVisible == true { reload(force: false) }
    }

    private func reload(force: Bool) {
        let file = fileIdentity(Durations.stateDir.appendingPathComponent("view.json").path)
        if !force, file == shown { return }
        shown = file
        draw(Durations.view())
    }

    fileprivate func draw(_ view: DurationView?) {
        let health = Durations.health(view, exit: jobExit())
        healthLabel.stringValue = health.text
        healthLabel.textColor = health.bad ? Palette.yellow : Palette.dim

        let lead = Durations.headline(view)
        headline.stringValue = lead.text
        leftLabel.stringValue = lead.left
        leftLabel.isHidden = lead.left.isEmpty
        headline.textColor = [Palette.text, Palette.yellow, Palette.red][lead.level]

        let body = NSFont.systemFont(ofSize: 12)
        let bold = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let digits = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let columns = NSMutableParagraphStyle()
        columns.tabStops = [250, 330, 410].map { NSTextTab(textAlignment: .left, location: $0) }
        columns.lineSpacing = 3
        columns.headIndent = 410
        let prose = NSMutableParagraphStyle()
        prose.lineSpacing = 3
        let out = NSMutableAttributedString()
        func add(_ string: String, _ font: NSFont, _ colour: NSColor, _ style: NSParagraphStyle? = nil) {
            out.append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: colour, .paragraphStyle: style ?? columns]))
        }
        func heading(_ title: String, _ third: String, _ fourth: String) {
            add("\(title)\n", bold, Palette.text)
            add("Unit\tForecast\t\(third)\t\(fourth)\n", NSFont.systemFont(ofSize: 11), Palette.dim)
        }
        // The unit that needs a look comes first: furthest past its forecast, then the running ones.
        let open = (view?.open ?? []).enumerated().sorted { a, b in
            let (x, y) = (Durations.standing(a.element).level, Durations.standing(b.element).level)
            if x != y { return x > y }
            if a.element.running != b.element.running { return a.element.running }
            return a.offset < b.offset
        }.map(\.element)
        heading("In progress", "So far", "Left")
        for unit in open {
            let standing = Durations.standing(unit)
            add(unit.name, body, Palette.text)
            add(unit.running ? " · running" : " · waiting", body, unit.running ? Palette.orange : Palette.dim)
            add("\t\(unit.forecast_min.map(Durations.hours) ?? "—")\t\(Durations.hours(unit.worked_min))\t", digits, Palette.text)
            add("\(standing.text)\n", digits, [Palette.dim, Palette.yellow, Palette.red][standing.level])
        }
        if open.isEmpty { add("none\n", body, Palette.dim) }
        add("\n", body, Palette.dim)
        heading("Last closed", "Actual", "Result")
        for unit in (view?.closed ?? []).prefix(Self.closedShown) {
            add("\(unit.name)\t\(unit.forecast_min.map(Durations.hours) ?? "—")\t\(Durations.hours(unit.worked_min))\t", digits, Palette.text)
            if let forecast = unit.forecast_min, forecast > 0 {
                let diff = unit.worked_min - forecast
                let past = unit.bound_min.map { unit.worked_min > $0 } ?? false
                add("\(Durations.hours(abs(diff))) \(diff > 0 ? "over" : "under")\n", digits, past ? Palette.yellow : diff > 0 ? Palette.text : Palette.dim)
            } else {
                add("no forecast\n", body, Palette.dim)
            }
        }
        if view?.closed.isEmpty ?? true { add("none\n", body, Palette.dim) }
        let miss = view?.live.map { " Forecasts made before the work miss by ×\($0.miss), typically." } ?? ""
        add("\nWorking hours, not clock hours.\(miss)\n", body, Palette.dim, prose)
        report.textStorage?.setAttributedString(out)
    }

    @objc func refreshNow() {
        refreshButton.isEnabled = false
        say("Reading the transcripts that changed…")
        let run = runTracker
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let result = run()
            DispatchQueue.main.async { self?.finishRefresh(result) }
        }
    }

    fileprivate func finishRefresh(_ result: (ok: Bool, err: String)) {
        refreshButton.isEnabled = true
        reload(force: true)
        if result.ok { say("Refreshed.") } else { say(result.err.isEmpty ? "The run failed." : result.err, bad: true) }
    }

    private func say(_ text: String, bad: Bool = false) {
        message.stringValue = text
        message.textColor = bad ? Palette.red : Palette.dim
    }

    /// Fills the popup from the adapter file and shows `select`, else the first repo, else the empty form.
    fileprivate func loadRepos(select: String?) {
        let read = Durations.adapter()
        repos = read.repos
        repoPopup.removeAllItems()
        for repo in repos.keys.sorted() {
            repoPopup.addItem(withTitle: repo.replacingOccurrences(of: home.path, with: "~"))
            repoPopup.lastItem?.representedObject = repo
        }
        repoPopup.menu?.addItem(.separator())
        repoPopup.addItem(withTitle: Self.addTitle)
        if let pick = select ?? repos.keys.sorted().first, let index = repoPopup.itemArray.firstIndex(where: { $0.representedObject as? String == pick }) {
            repoPopup.selectItem(at: index)
        } else {
            repoPopup.selectItem(withTitle: Self.addTitle)
        }
        pickRepo()
        if let error = read.error { say(error, bad: true) }
    }

    /// The popup's choice into the fields: a tracked repo's entry, or the empty form for a new one.
    @objc fileprivate func pickRepo() {
        let repo = repoPopup.selectedItem?.representedObject as? String
        repoField.stringValue = repo ?? ""
        repoField.isEditable = repo == nil
        repoField.textColor = repo == nil ? Palette.text : Palette.dim
        for field in Durations.fields { inputs[field.key]?.stringValue = repo.flatMap { repos[$0]?[field.key] } ?? "" }
        removeButton.isEnabled = repo != nil
        say(repo == nil ? "Fill in the folder and at least the unit pattern, then Save." : "")
    }

    /// Hands the fields to the script, which checks them and writes the file; its refusal is shown as is.
    @objc fileprivate func saveEntry() {
        let repo = (repoField.stringValue.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
        guard !repo.isEmpty else { return say("Repo folder is empty.", bad: true) }
        var entry: [String: String] = [:]
        for field in Durations.fields { entry[field.key] = inputs[field.key]?.stringValue ?? "" }
        guard let data = try? JSONSerialization.data(withJSONObject: entry) else { return }
        let result = Durations.run(["adapter", "set", repo], input: data)
        guard result.ok else { return say(result.err.isEmpty ? "The entry was not saved." : result.err, bad: true) }
        loadRepos(select: repo.hasSuffix("/") && repo.count > 1 ? String(repo.dropLast()) : repo)
        say("Saved. The job's next run uses it; Refresh Now runs it at once.")
    }

    @objc private func askRemove() {
        guard let repo = repoPopup.selectedItem?.representedObject as? String, let window else { return }
        let alert = NSAlert()
        alert.messageText = "Stop grouping \((repo as NSString).lastPathComponent) into units?"
        alert.informativeText = "Its entry leaves the adapter file. Its sub-agents are still recorded; they are no longer grouped into units or forecast. What is already in the ledger stays."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] answer in
            if answer == .alertFirstButtonReturn { self?.removeEntry(repo) }
        }
    }

    fileprivate func removeEntry(_ repo: String) {
        let result = Durations.run(["adapter", "remove", repo])
        guard result.ok else { return say(result.err.isEmpty ? "The entry was not removed." : result.err, bad: true) }
        loadRepos(select: nil)
        say("Removed.")
    }

    /// The window over a made-up reading and a made-up adapter file, for the self-test: it must decode and
    /// draw the reading, say when the job is late, and save, refuse and remove an entry through the script.
    /// `CC_SESSIONS_DURATIONS_PNG=<path>` saves the picture so the layout can be read, `CC_SESSIONS_DURATIONS_WIDTH=<points>` at that width,
    /// `CC_SESSIONS_DURATIONS_FORM=1` with the repo settings open.
    static func selfTestProblems() -> [String] {
        guard Durations.script != nil else {
            return ["durations: agents-shared's record-agent-durations.py is not found through \(SpawnBudget.hookLink.path)"]
        }
        var problems: [String] = []
        let now = Date().timeIntervalSince1970
        func reading(at time: Double, over: Bool) -> String {
            """
            {"read_at": \(time), "activations": 1446,
             "open": [{"name": "40 login flow", "repo": "made-up-repo", "running": true, "forecast_min": 186, "bound_min": 217,
                       "worked_min": \(over ? 777 : 100), "agents": 13},
                      {"name": "43 save sync", "repo": "made-up-repo", "running": false, "forecast_min": 139, "bound_min": 234,
                       "worked_min": 53, "agents": 2},
                      {"name": "45 unsized", "repo": "made-up-repo", "running": false, "forecast_min": null, "bound_min": null,
                       "worked_min": 20, "agents": 2}],
             "closed": [{"name": "44 shop page", "repo": "made-up-repo", "running": false, "forecast_min": 120, "bound_min": 150,
                         "worked_min": 240, "agents": 9},
                        {"name": "39 mail box", "repo": "made-up-repo", "running": false, "forecast_min": 200, "bound_min": 260,
                         "worked_min": 180, "agents": 7}],
             "sessions": {"s-one": {"running": 2, "over": \(over ? 1 : 0)}},
             "live": {"n": 7, "miss": 1.89, "held": 86}, "replay": {"n": 25, "miss": 1.49, "held": 56},
             "total": {"units": 1, "past_bound": 1, "runs": 12, "low_min": 30, "mid_min": 84, "high_min": 240}}
            """
        }
        let file = Durations.stateDir.appendingPathComponent("view.json")
        try? fm.createDirectory(at: Durations.stateDir, withIntermediateDirectories: true)
        let xdg = selfTestRoot.appendingPathComponent("xdg/agents-shared")
        try? fm.createDirectory(at: xdg, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: file)
            try? fm.removeItem(at: xdg.appendingPathComponent("agent-durations.json"))
        }
        try? reading(at: now - 120, over: true).write(to: file, atomically: true, encoding: .utf8)

        let window = DurationsWindow()
        window.jobExit = { 0 }
        window.draw(Durations.view())
        let text = window.report.string
        if window.headline.stringValue != "Look at 40 login flow: 9.8 h over." || window.leftLabel.stringValue != "About 1.4 h left for the other unit, between 0.5 and 4.0 h." { problems.append("durations headline reads \(window.headline.stringValue)") }
        for want in ["9.8 h over", "1.4 h left", "no forecast", "2.0 h over", "0.3 h under", "miss by ×1.89"] where !text.contains(want) {
            problems.append("durations report lacks \"\(want)\"")
        }
        if window.healthLabel.textColor != Palette.dim { problems.append("durations: a two-minute-old reading is called late") }
        if window.headline.textColor != Palette.red { problems.append("durations: a unit past its bound does not turn the headline red") }
        if !text.contains("40 login flow · running\t3.1 h") || text.range(of: "40 login flow")!.lowerBound > text.range(of: "43 save sync")!.lowerBound {
            problems.append("durations: the unit past its bound is not listed first")
        }
        if Durations.sessionCaption("s-one")?.text != "1 of 2 units over forecast" || Durations.sessionCaption("s-two") != nil {
            problems.append("durations session caption reads \(Durations.sessionCaption("s-one")?.text ?? "nothing")")
        }
        if Durations.health(Durations.view(), exit: 256).bad == false { problems.append("durations: a failed run is not said") }
        if Durations.health(Durations.view(), exit: nil).bad == false { problems.append("durations: a job that is not loaded is not said") }

        // Refresh Now: the button runs the tracker and the window shows what it wrote.
        if window.refreshButton.action != #selector(refreshNow) { problems.append("durations: Refresh Now has no action") }
        window.runTracker = {
            try? reading(at: now, over: false).write(to: file, atomically: true, encoding: .utf8)
            return (true, "")
        }
        window.finishRefresh(window.runTracker())
        if !window.headline.stringValue.hasPrefix("Nothing needs a look.") { problems.append("durations after a refresh reads \(window.headline.stringValue)") }
        if Durations.sessionCaption("s-one")?.text != "2 units inside forecast" { problems.append("durations session caption after a refresh is wrong") }
        window.finishRefresh((false, "the run broke"))
        if window.message.stringValue != "the run broke" || !window.refreshButton.isEnabled { problems.append("durations: a failed refresh is not said") }

        // A late reading is said, and gives the session rows no caption.
        try? reading(at: now - 3600, over: true).write(to: file, atomically: true, encoding: .utf8)
        window.draw(Durations.view())
        if window.healthLabel.textColor != Palette.yellow { problems.append("durations: an hour-old reading is not called late") }
        if Durations.sessionCaption("s-one") != nil { problems.append("durations: an hour-old reading still captions a session") }
        try? reading(at: now - 120, over: true).write(to: file, atomically: true, encoding: .utf8)
        window.draw(Durations.view())

        // The form: an empty file offers only Add; a save lands through the script; a bad pattern is refused; Remove drops it.
        if window.formShown { problems.append("durations: the repo settings are open before they are asked for") }
        window.toggleForm()
        if !window.formShown { problems.append("durations: Repo Settings does not open the form") }
        window.loadRepos(select: nil)
        if window.repoPopup.titleOfSelectedItem != addTitle || window.removeButton.isEnabled || !window.repoField.isEditable {
            problems.append("durations form over no adapter file does not start on Add a repo")
        }
        let repo = selfTestRoot.appendingPathComponent("made-up-repo")
        try? fm.createDirectory(at: repo, withIntermediateDirectories: true)
        window.repoField.stringValue = repo.path + "/"
        window.inputs["unit_pattern"]?.stringValue = #"units? (\d+)"#
        window.inputs["design_glob"]?.stringValue = "docs/{unit:02d}-*.md"
        window.inputs["regimes"]?.stringValue = "features=1-33,47; review=34-44"
        window.saveEntry()
        let saved = Durations.adapter().repos[repo.path]
        if saved?["unit_pattern"] != #"units? (\d+)"# || saved?["regimes"] != "features=1-33,47; review=34-44" {
            problems.append("durations form saved \(saved ?? [:]) (\(window.message.stringValue))")
        }
        if window.repoPopup.selectedItem?.representedObject as? String != repo.path || window.repoField.isEditable || !window.removeButton.isEnabled {
            problems.append("durations form does not show the repo it saved")
        }
        window.inputs["unit_pattern"]?.stringValue = "units? [0-9]+"
        window.saveEntry()
        if !window.message.stringValue.contains("no group") || Durations.adapter().repos[repo.path]?["unit_pattern"] != #"units? (\d+)"# {
            problems.append("durations form took a pattern with no group (\(window.message.stringValue))")
        }
        window.pickRepo()
        if window.inputs["design_glob"]?.stringValue != "docs/{unit:02d}-*.md" { problems.append("durations form does not refill a picked repo") }

        if let content = window.window?.contentView {
            content.layoutSubtreeIfNeeded()
            for view in [window.report.enclosingScrollView, window.saveButton, window.message, window.repoPopup, window.formButton] as [NSView?] {
                guard let view else { continue }
                let frame = view.convert(view.bounds, to: content)
                if frame.minX < 0 || frame.maxX > content.bounds.maxX || frame.minY < 0 || frame.maxY > content.bounds.maxY {
                    problems.append("durations window: a control lies outside it at \(frame)")
                }
            }
            if ProcessInfo.processInfo.environment["CC_SESSIONS_DURATIONS_FORM"] == nil {
                window.toggleForm()
                window.window?.setContentSize(NSSize(width: content.bounds.width, height: 470))
                content.layoutSubtreeIfNeeded()
            }
            if let width = ProcessInfo.processInfo.environment["CC_SESSIONS_DURATIONS_WIDTH"].flatMap(Double.init) {
                window.window?.setContentSize(NSSize(width: width, height: content.bounds.height))
                content.layoutSubtreeIfNeeded()
            }
            if let path = ProcessInfo.processInfo.environment["CC_SESSIONS_DURATIONS_PNG"],
                let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds)
            {
                content.cacheDisplay(in: content.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
        window.removeEntry(repo.path)
        if Durations.adapter().repos[repo.path] != nil || window.repoPopup.titleOfSelectedItem != addTitle {
            problems.append("durations form did not remove the repo")
        }
        return problems
    }
}
