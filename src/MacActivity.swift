import AppKit
import Foundation
import SQLite3

// Mac Activity: a floating triage dashboard. The Python collector streams JSON samples;
// this window shows what is slowing the Mac down, in priority order, and can quit offenders.

enum Palette {
    static let background = NSColor(srgbRed: 0.075, green: 0.085, blue: 0.105, alpha: 1)
    static let card = NSColor(srgbRed: 0.105, green: 0.12, blue: 0.145, alpha: 1)
    static let text = NSColor(srgbRed: 0.90, green: 0.92, blue: 0.94, alpha: 1)
    static let secondary = NSColor(srgbRed: 0.57, green: 0.63, blue: 0.70, alpha: 1)
    static let green = NSColor(srgbRed: 0.40, green: 0.84, blue: 0.58, alpha: 1)
    static let red = NSColor(srgbRed: 1, green: 0.48, blue: 0.46, alpha: 1)
    static let cyan = NSColor(srgbRed: 0.39, green: 0.79, blue: 0.94, alpha: 1)
    static let amber = NSColor(srgbRed: 0.98, green: 0.77, blue: 0.37, alpha: 1)
    static let purple = NSColor(srgbRed: 0.76, green: 0.65, blue: 0.99, alpha: 1)
}

enum Level: String {
    case ok, warning, critical
    var color: NSColor {
        switch self {
        case .ok: return Palette.green
        case .warning: return Palette.amber
        case .critical: return Palette.red
        }
    }
    var word: String {
        switch self {
        case .ok: return "OK"
        case .warning: return "WARNING"
        case .critical: return "CRITICAL"
        }
    }
}

func label(_ text: String = "", color: NSColor = Palette.text) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.textColor = color
    field.lineBreakMode = .byTruncatingTail
    field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return field
}

func stack(_ orientation: NSUserInterfaceLayoutOrientation, spacing: CGFloat = 10) -> NSStackView {
    let view = NSStackView()
    view.orientation = orientation
    view.spacing = spacing
    view.alignment = orientation == .vertical ? .leading : .centerY
    return view
}

func fill(_ child: NSView, in parent: NSView, padding: CGFloat = 0) {
    child.translatesAutoresizingMaskIntoConstraints = false
    parent.addSubview(child)
    NSLayoutConstraint.activate([
        child.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: padding),
        child.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -padding),
        child.topAnchor.constraint(equalTo: parent.topAnchor, constant: padding),
        child.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -padding),
    ])
}

func memText(_ mib: Double) -> String {
    mib >= 1024 ? String(format: "%.1f GB", mib / 1024) : String(format: "%.0f MB", mib)
}

func num(_ value: Double?, _ digits: Int = 1) -> String {
    guard let value else { return "—" }
    return String(format: "%.\(digits)f", value)
}

func durationText(_ seconds: Double?) -> String {
    guard let seconds, seconds >= 0 else { return "—" }
    let minutes = Int(seconds / 60), hours = minutes / 60, days = hours / 24
    if days >= 1 { return "\(days) d \(hours % 24) h" }
    if hours >= 1 { return "\(hours) h \(minutes % 60) m" }
    return "\(max(1, minutes)) m"
}

// Setting a field to the value it already shows still costs a layout and a redraw, and most
// readings repeat from one sample to the next, so the dashboard only writes what changed.
extension NSTextField {
    func update(_ text: String, color: NSColor? = nil) {
        if stringValue != text { stringValue = text }
        if let color, textColor != color { textColor = color }
    }
}

extension NSButton {
    func update(title text: String, hidden: Bool) {
        if !hidden, title != text { title = text }
        if isHidden != hidden { isHidden = hidden }
    }
}

extension NSView {
    func updateLayer(background: CGColor? = nil, border: CGColor? = nil) {
        guard let layer else { return }
        if let background, layer.backgroundColor != background { layer.backgroundColor = background }
        if let border, layer.borderColor != border { layer.borderColor = border }
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

// A label that wraps onto several lines and reports the right height for its width.
final class WrapField: NSTextField {
    override func layout() {
        super.layout()
        if preferredMaxLayoutWidth != bounds.width {
            preferredMaxLayoutWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
    }
}

// A label that can paint a proportional bar behind its text (used for table rows).
final class BarField: NSTextField {
    var fraction: CGFloat = 0
    var barColor: NSColor = .clear
    override func draw(_ dirtyRect: NSRect) {
        if fraction > 0 {
            barColor.withAlphaComponent(0.26).setFill()
            let width = max(6, bounds.width * min(1, fraction))
            NSBezierPath(roundedRect: NSRect(x: 0, y: 1, width: width, height: max(0, bounds.height - 2)),
                         xRadius: 4, yRadius: 4).fill()
        }
        super.draw(dirtyRect)
    }
}

final class LevelBar: NSView {
    var fraction: CGFloat = 0 { didSet { if abs(oldValue - fraction) > 0.001 { needsDisplay = true } } }
    var color: NSColor = Palette.green { didSet { if oldValue != color { needsDisplay = true } } }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 10) }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 1, alpha: 0.09).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        let value = min(1, max(0, fraction))
        guard value > 0 else { return }
        color.setFill()
        let rect = NSRect(x: 0, y: 0, width: max(bounds.height, bounds.width * value), height: bounds.height)
        NSBezierPath(roundedRect: rect, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
    }
}

final class CoreBars: NSView {
    var values: [Double] = [] { didSet { if oldValue != values { needsDisplay = true } } }
    var barHeight: CGFloat = 28 { didSet { invalidateIntrinsicContentSize() } }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: barHeight) }
    override func draw(_ dirtyRect: NSRect) {
        guard !values.isEmpty else { return }
        let gap: CGFloat = 4
        let width = (bounds.width - gap * CGFloat(values.count - 1)) / CGFloat(values.count)
        guard width > 1 else { return }
        for (index, value) in values.enumerated() {
            let x = CGFloat(index) * (width + gap)
            NSColor(white: 1, alpha: 0.09).setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: 0, width: width, height: bounds.height),
                         xRadius: 3, yRadius: 3).fill()
            let clamped = min(100, max(0, value))
            (clamped > 85 ? Palette.red : clamped > 50 ? Palette.amber : Palette.green).setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: 0, width: width, height: max(2, bounds.height * CGFloat(clamped / 100))),
                         xRadius: 3, yRadius: 3).fill()
        }
    }
}

final class MetricHeader: NSTableHeaderCell {
    var alignRight = false
    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignRight ? .right : .left
        let text = NSAttributedString(string: stringValue, attributes: [
            .font: font ?? NSFont.systemFont(ofSize: 12),
            .foregroundColor: Palette.secondary,
            .paragraphStyle: style,
        ])
        let rect = NSRect(x: cellFrame.minX + 4,
                          y: cellFrame.midY - text.size().height / 2,
                          width: cellFrame.width - 8, height: text.size().height)
        text.draw(in: rect)
    }
}

// MARK: - Data from the collector

struct Member: Decodable {
    let pid: Int
    let name: String
    let ram: Double
    let cmprs: Double
    let cpu: Double
    let up: Double?
}
struct ProcessGroup: Decodable {
    let name: String
    let count: Int
    let pids: [Int]
    let main: Int
    let ram: Double
    let cmprs: Double
    let cpu: Double
    let read: Double
    let write: Double
    let hidden: Bool
    let total: Double
    let io: Double
    var owner: String? = nil
    var ownerPids: [Int]? = nil
    var path: String? = nil
    var up: Double? = nil
    var members: [Member]? = nil
    var reason: String? = nil
    var frees: Double? = nil
}
struct SystemInfo: Decodable {
    let memTotal: Double
    let used: Double
    let app: Double
    let wired: Double
    let compressed: Double
    let cached: Double
    let freePct: Double?
    let pressure: Int
    let swapUsed: Double
    let swapTotal: Double
    let swapRate: Double
    let load1: Double
    let load5: Double
    let load15: Double
    let cpu: Double?
    let cores: Int
    let perCore: [Double]
    let efficiencyCores: Int
}
struct Verdict: Decodable {
    let level: String
    let title: String
    let detail: String
}
struct DiskRates: Decodable {
    let read: Double
    let write: Double
}
struct PingInfo: Decodable {
    let target: String
    let ok: Bool?
    let ms: Double?
}
struct Tracked: Decodable {
    let name: String
    let total: Double
    let main: Int
    let pids: [Int]
}
struct GroupDetail: Decodable {
    let path: String?
    let members: [Member]?
}
struct Snapshot: Decodable {
    let system: SystemInfo
    let levels: [String: String]
    let verdict: Verdict
    var memTop: [ProcessGroup]
    var cpuTop: [ProcessGroup]
    var diskTop: [ProcessGroup]
    var fixes: [ProcessGroup]
    /// Path and per-process rows, sent once per group however many lists it appears in.
    let details: [String: GroupDetail]?
    let interface: String
    let down: Double?
    let up: Double?
    let disk: DiskRates?
    let topAvailable: Bool
    let pings: [PingInfo]
    let boot: Double?
    let windowServerStart: Double?
    /// Sent about once a minute, when the history database is written; nil in other samples.
    let tracked: [Tracked]?

    /// Copies each group's path and per-process rows back from `details`.
    mutating func attachDetails() {
        guard let details, !details.isEmpty else { return }
        func attach(_ groups: inout [ProcessGroup]) {
            for index in groups.indices {
                guard let detail = details[groups[index].name] else { continue }
                if groups[index].path == nil { groups[index].path = detail.path }
                if groups[index].members == nil { groups[index].members = detail.members }
            }
        }
        attach(&memTop); attach(&cpuTop); attach(&diskTop); attach(&fixes)
    }
}

// MARK: - Tables

final class MetricTable: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let table = NSTableView()
    let scroll = NSScrollView()
    var rows: [[String]] = []
    var fractions: [CGFloat] = []
    var size: CGFloat = 16
    var accent: NSColor
    let rowCount: Int
    var onClick: ((Int) -> Void)?
    private let preferredWidths: [CGFloat]
    private var height: NSLayoutConstraint!

    init(columns: [(String, CGFloat)], rows: Int, accent: NSColor) {
        self.accent = accent
        rowCount = rows
        preferredWidths = columns.map { $0.1 }
        super.init()
        for (index, specification) in columns.enumerated() {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(index)))
            column.title = specification.0
            let header = MetricHeader(textCell: specification.0)
            header.alignRight = index > 0
            column.headerCell = header
            column.width = specification.1
            column.minWidth = index == 0 ? 90 : min(specification.1, 50)
            column.resizingMask = index == 0 ? .autoresizingMask : .userResizingMask
            table.addTableColumn(column)
        }
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(clicked)
        table.backgroundColor = .clear
        table.headerView = NSTableHeaderView()
        table.usesAlternatingRowBackgroundColors = false
        table.intercellSpacing = NSSize(width: 8, height: 3)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.selectionHighlightStyle = .none
        table.focusRingType = .none
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        height = scroll.heightAnchor.constraint(equalToConstant: 200)
        height.isActive = true
        resize(size)
    }

    @objc func clicked() {
        let row = table.clickedRow
        if row >= 0 && row < rows.count { onClick?(row) }
    }

    func resize(_ fontSize: CGFloat) {
        size = fontSize
        table.rowHeight = ceil(size * 1.55)
        let header = size + 12
        height.constant = (table.rowHeight + table.intercellSpacing.height) * CGFloat(rowCount) + header + 4
        table.headerView?.frame.size.height = header
        for (index, column) in table.tableColumns.enumerated() {
            column.headerCell.font = .systemFont(ofSize: max(12, size - 2), weight: .medium)
            if index > 0 { column.width = preferredWidths[index] * size / 16 }
        }
        table.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn, let index = Int(column.identifier.rawValue) else { return nil }
        let id = NSUserInterfaceItemIdentifier("cell")
        let field: BarField
        if let reused = tableView.makeView(withIdentifier: id, owner: self) as? BarField {
            field = reused
        } else {
            field = BarField(labelWithString: "")
            field.identifier = id
            field.lineBreakMode = .byTruncatingTail
        }
        field.font = .monospacedSystemFont(ofSize: size, weight: .regular)
        field.textColor = index == 0 ? Palette.text : accent
        field.alignment = index == 0 ? .left : .right
        field.barColor = accent
        field.fraction = index == 0 && row < fractions.count ? fractions[row] : 0
        field.stringValue = row < rows.count && index < rows[row].count ? rows[row][index] : ""
        field.toolTip = field.stringValue
        field.needsDisplay = true
        return field
    }

    func set(_ values: [[String]], fractions: [CGFloat]) {
        let rounded = fractions.map { ($0 * 200).rounded() / 200 }  // half-percent steps are enough for a bar
        guard values != rows || rounded != self.fractions else { return }
        let changed = IndexSet((0..<rowCount).filter { row in
            let before = row < rows.count ? rows[row] : nil, after = row < values.count ? values[row] : nil
            let oldBar = row < self.fractions.count ? self.fractions[row] : 0, newBar = row < rounded.count ? rounded[row] : 0
            return before != after || oldBar != newBar
        })
        rows = values
        self.fractions = rounded
        table.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
    }
}

// MARK: - Collector process

final class Collector {
    var process: Process?
    var input: Pipe?
    var onSample: ((Snapshot) -> Void)?
    var onError: ((String) -> Void)?
    var interval: Double = 1
    var pid: Int { Int(process?.processIdentifier ?? -1) }

    func setInterval(_ seconds: Double) {
        interval = seconds
        guard let process = process, process.isRunning, let handle = input?.fileHandleForWriting else { return }
        try? handle.write(contentsOf: Data("interval \(seconds)\n".utf8))
    }

    func start() throws {
        guard let script = Bundle.main.path(forResource: "mac-activity", ofType: "py") else {
            throw NSError(domain: "MacActivity", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The bundled collector is missing.",
            ])
        }
        // /usr/bin/python3 is only a stub until the Xcode command line tools are installed, and
        // running the stub pops up an installer, so use it only when the tools are present.
        let toolsInstalled = FileManager.default.fileExists(atPath: "/Library/Developer/CommandLineTools/usr/bin/python3")
            || FileManager.default.fileExists(atPath: "/Applications/Xcode.app/Contents/Developer/usr/bin/python3")
        var candidates = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
        if toolsInstalled { candidates.append("/usr/bin/python3") }
        guard let python = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw NSError(domain: "MacActivity", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Mac Activity needs Python 3 to collect its readings. Open Terminal, run \"xcode-select --install\", then reopen Mac Activity.",
            ])
        }
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-u", script, "--json", "--interval", String(interval)]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        process.environment = environment
        try process.run()
        self.process = process
        self.input = input
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let reader = output.fileHandleForReading
            var buffer = Data()
            buffer.reserveCapacity(64 * 1024)
            let decoder = JSONDecoder()
            let trackedMarker = Data("\"tracked\":".utf8)
            var reportedDecodeError = false
            var finished = false
            while !finished {
                // This loop never returns to the dispatch queue, so without a pool of its own
                // every autoreleased chunk from availableData would be kept forever.
                autoreleasepool {
                    let chunk = reader.availableData
                    if chunk.isEmpty { finished = true; return }
                    buffer.append(chunk)
                    guard let last = buffer.lastIndex(of: 10) else {
                        if buffer.count > 8 << 20 { buffer.removeAll(keepingCapacity: true) }
                        return
                    }
                    // When several samples arrive together only the newest is worth drawing; an
                    // older one is still decoded if it carries the once-a-minute history readings.
                    var start = buffer.startIndex
                    while start <= last, let end = buffer[start...last].firstIndex(of: 10) {
                        let line = buffer[start..<end]
                        start = end + 1
                        guard end == last || line.range(of: trackedMarker) != nil else { continue }
                        do {
                            var snapshot = try decoder.decode(Snapshot.self, from: line)
                            snapshot.attachDetails()
                            DispatchQueue.main.async { self?.onSample?(snapshot) }
                        } catch {
                            if !reportedDecodeError {
                                reportedDecodeError = true
                                let message = "Could not read a collector sample: \(error)"
                                DispatchQueue.main.async { self?.onError?(message) }
                            }
                        }
                    }
                    buffer.removeSubrange(..<(last + 1))
                }
            }
            process.waitUntilExit()
            let details = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                if process.terminationStatus != 0 {
                    self?.onError?(details.isEmpty ? "The collector stopped. Close and reopen Mac Activity." : String(details.suffix(600)))
                }
            }
        }
    }

    func stop() {
        onSample = nil
        onError = nil
        if process?.isRunning == true { process?.terminate() }
    }
}

// MARK: - Memory history (local SQLite, one row per app per minute)

enum HistoryRange: Int, CaseIterable {
    case hour, day, week, month, quarter, year
    var title: String { ["1 Hour", "24 Hours", "7 Days", "30 Days", "90 Days", "1 Year"][rawValue] }
    var seconds: TimeInterval {
        let days: [Double] = [1.0 / 24, 1, 7, 30, 90, 365]
        return days[rawValue] * 86400
    }
    /// Width of one plotted point, in seconds.
    var bucket: Int64 { [60, 600, 3600, 21600, 86400, 86400][rawValue] }
    /// Short ranges come from the per-minute table, long ones from the hourly roll-up.
    var usesRaw: Bool { self == .hour || self == .day }
}

struct HistoryPoint {
    let time: TimeInterval
    let avg: Double
    let peak: Double
}

final class MemoryHistory {
    static let systemKey = "Whole Mac"
    /// The collector sends app readings once a minute; a little slack absorbs timing jitter.
    static let sampleSeconds: TimeInterval = 50
    private var db: OpaquePointer?
    private var lastWrite: TimeInterval = 0
    private var lastPrune: TimeInterval = 0
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init() {
        var path = ProcessInfo.processInfo.environment["MA_HISTORY_DB"]
        if path == nil {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Mac Activity")
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            path = base.appendingPathComponent("history.sqlite").path
        }
        guard let path, sqlite3_open(path, &db) == SQLITE_OK else { db = nil; return }
        run("PRAGMA journal_mode=WAL")
        run("CREATE TABLE IF NOT EXISTS raw(ts INTEGER NOT NULL, app TEXT NOT NULL, mb REAL NOT NULL)")
        run("CREATE INDEX IF NOT EXISTS raw_app_ts ON raw(app, ts)")
        run("CREATE TABLE IF NOT EXISTS hourly(hour INTEGER NOT NULL, app TEXT NOT NULL, sum REAL NOT NULL, "
            + "n INTEGER NOT NULL, peak REAL NOT NULL, PRIMARY KEY(hour, app))")
    }

    deinit { sqlite3_close(db) }

    @discardableResult
    private func run(_ sql: String) -> Bool { sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK }

    /// Stores one sample per app, at most once a minute. Returns true when it wrote.
    @discardableResult
    func record(_ samples: [(name: String, mb: Double)], now: Date = Date()) -> Bool {
        let stamp = now.timeIntervalSince1970
        guard db != nil, !samples.isEmpty, stamp - lastWrite >= MemoryHistory.sampleSeconds else { return false }
        lastWrite = stamp
        let ts = Int64(stamp), hour = ts / 3600 * 3600
        var insert: OpaquePointer?, upsert: OpaquePointer?
        defer { sqlite3_finalize(insert); sqlite3_finalize(upsert) }
        guard sqlite3_prepare_v2(db, "INSERT INTO raw(ts, app, mb) VALUES(?1, ?2, ?3)", -1, &insert, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "INSERT INTO hourly(hour, app, sum, n, peak) VALUES(?1, ?2, ?3, 1, ?3) "
                + "ON CONFLICT(hour, app) DO UPDATE SET sum = sum + excluded.sum, n = n + 1, "
                + "peak = MAX(peak, excluded.peak)", -1, &upsert, nil) == SQLITE_OK else { return false }
        run("BEGIN")
        for sample in samples {
            for (statement, stampValue) in [(insert, ts), (upsert, hour)] {
                sqlite3_reset(statement)
                sqlite3_bind_int64(statement, 1, stampValue)
                sqlite3_bind_text(statement, 2, sample.name, -1, transient)
                sqlite3_bind_double(statement, 3, sample.mb)
                sqlite3_step(statement)
            }
        }
        run("COMMIT")
        if stamp - lastPrune > 3600 {
            lastPrune = stamp
            run("DELETE FROM raw WHERE ts < \(ts - 48 * 3600)")
            run("DELETE FROM hourly WHERE hour < \(ts - 400 * 86400)")
        }
        return true
    }

    func hasData(app: String) -> Bool {
        guard let db else { return false }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM hourly WHERE app = ?1 LIMIT 1", -1, &statement, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(statement, 1, app, -1, transient)
        return sqlite3_step(statement) == SQLITE_ROW
    }

    func series(app: String, range: HistoryRange, now: Date = Date()) -> [HistoryPoint] {
        query(app: app, raw: range.usesRaw, bucket: range.bucket, seconds: range.seconds, now: now)
    }

    private func query(app: String, raw: Bool, bucket: Int64, seconds: TimeInterval, now: Date) -> [HistoryPoint] {
        guard let db else { return [] }
        let sql = raw
            ? "SELECT (ts / ?1) * ?1, AVG(mb), MAX(mb) FROM raw WHERE app = ?2 AND ts >= ?3 GROUP BY 1 ORDER BY 1"
            : "SELECT (hour / ?1) * ?1, SUM(sum) / SUM(n), MAX(peak) FROM hourly WHERE app = ?2 AND hour >= ?3 GROUP BY 1 ORDER BY 1"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_int64(statement, 1, bucket)
        sqlite3_bind_text(statement, 2, app, -1, transient)
        sqlite3_bind_int64(statement, 3, Int64(now.timeIntervalSince1970 - seconds))
        var points: [HistoryPoint] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            points.append(HistoryPoint(time: TimeInterval(sqlite3_column_int64(statement, 0)),
                                       avg: sqlite3_column_double(statement, 1),
                                       peak: sqlite3_column_double(statement, 2)))
        }
        return points
    }

    /// How fast an app's memory has been climbing over the last day, ignoring anything before its
    /// most recent restart (a sharp drop). Needs at least six hours of readings.
    func growth(app: String, now: Date = Date()) -> (perHour: Double, rise: Double, start: Double, hours: Double)? {
        var points = query(app: app, raw: false, bucket: 3600, seconds: 86400, now: now)
        if points.count > 1,
           let cut = (1..<points.count).last(where: { points[$0].avg < points[$0 - 1].avg * 0.6 }) {
            points = Array(points[cut...])
        }
        guard points.count >= 6 else { return nil }
        let xs = points.map { ($0.time - points[0].time) / 3600 }
        let ys = points.map { $0.avg }
        let meanX = xs.reduce(0, +) / Double(xs.count), meanY = ys.reduce(0, +) / Double(ys.count)
        let spread = xs.reduce(0) { $0 + ($1 - meanX) * ($1 - meanX) }
        guard spread > 0 else { return nil }
        let slope = zip(xs, ys).reduce(0) { $0 + ($1.0 - meanX) * ($1.1 - meanY) } / spread
        let span = xs[xs.count - 1]
        return (slope, slope * span, ys[0], span)
    }
}

final class HistoryChart: NSView {
    var points: [HistoryPoint] = [] { didSet { hoverIndex = nil; needsDisplay = true } }
    var range: HistoryRange = .day
    var windowEnd = Date().timeIntervalSince1970
    private var hoverIndex: Int?
    private let margin = NSEdgeInsets(top: 14, left: 78, bottom: 32, right: 18)
    override var isFlipped: Bool { true }

    private static var formatters: [String: DateFormatter] = [:]
    /// Date formatters are costly to create, so each format is made once.
    static func formatter(_ format: String) -> DateFormatter {
        if let made = formatters[format] { return made }
        let made = DateFormatter()
        made.dateFormat = format
        formatters[format] = made
        return made
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    required init?(coder: NSCoder) { fatalError() }

    private var plot: NSRect {
        NSRect(x: margin.left, y: margin.top,
               width: max(10, bounds.width - margin.left - margin.right),
               height: max(10, bounds.height - margin.top - margin.bottom))
    }
    private var top: Double {
        let peak = max(points.map { $0.peak }.max() ?? 1, 1)
        let magnitude = pow(10, floor(log10(peak)))
        return [1.0, 2, 2.5, 5, 10].map { $0 * magnitude }.first { $0 >= peak * 1.05 } ?? peak
    }
    private func xPosition(_ time: TimeInterval) -> CGFloat {
        let frame = plot
        return frame.minX + CGFloat((time - (windowEnd - range.seconds)) / range.seconds) * frame.width
    }
    private func yPosition(_ value: Double) -> CGFloat { plot.maxY - CGFloat(value / top) * plot.height }

    private func timeFormat() -> String {
        switch range {
        case .hour: return "h:mm a"
        case .day: return "h a"
        case .week: return "EEE d"
        case .month, .quarter: return "MMM d"
        case .year: return "MMM yyyy"
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        Palette.card.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
        let frame = plot
        let small: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular),
                                                    .foregroundColor: Palette.secondary]
        for step in 0...4 {
            let value = top * Double(step) / 4
            let y = yPosition(value)
            NSColor.white.withAlphaComponent(step == 0 ? 0.25 : 0.08).setStroke()
            let line = NSBezierPath()
            line.move(to: NSPoint(x: frame.minX, y: y))
            line.line(to: NSPoint(x: frame.maxX, y: y))
            line.lineWidth = 1
            line.stroke()
            let text = memText(value) as NSString
            let size = text.size(withAttributes: small)
            text.draw(at: NSPoint(x: frame.minX - size.width - 8, y: y - size.height / 2), withAttributes: small)
        }
        let formatter = HistoryChart.formatter(timeFormat())
        for step in 0...4 {
            let time = windowEnd - range.seconds * Double(4 - step) / 4
            let text = formatter.string(from: Date(timeIntervalSince1970: time)) as NSString
            let size = text.size(withAttributes: small)
            let x = min(max(xPosition(time) - size.width / 2, frame.minX - 10), bounds.width - size.width - 4)
            text.draw(at: NSPoint(x: x, y: frame.maxY + 8), withAttributes: small)
        }
        guard !points.isEmpty else {
            let message = "No history yet. Mac Activity records memory every minute while it is open." as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: Palette.secondary]
            let size = message.size(withAttributes: attributes)
            message.draw(at: NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2), withAttributes: attributes)
            return
        }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: frame.insetBy(dx: -1, dy: -2)).addClip()
        let gap = Double(range.bucket) * 3
        var segments: [[HistoryPoint]] = []
        for point in points {
            if let last = segments.last?.last, point.time - last.time <= gap { segments[segments.count - 1].append(point) }
            else { segments.append([point]) }
        }
        for segment in segments {
            if segment.count == 1 {
                Palette.cyan.setFill()
                NSBezierPath(ovalIn: NSRect(x: xPosition(segment[0].time) - 3, y: yPosition(segment[0].avg) - 3, width: 6, height: 6)).fill()
                continue
            }
            let area = NSBezierPath()
            area.move(to: NSPoint(x: xPosition(segment[0].time), y: frame.maxY))
            for point in segment { area.line(to: NSPoint(x: xPosition(point.time), y: yPosition(point.avg))) }
            area.line(to: NSPoint(x: xPosition(segment[segment.count - 1].time), y: frame.maxY))
            area.close()
            Palette.cyan.withAlphaComponent(0.16).setFill()
            area.fill()
            if range.bucket > 60 {
                let peak = NSBezierPath()
                for (index, point) in segment.enumerated() {
                    let spot = NSPoint(x: xPosition(point.time), y: yPosition(point.peak))
                    if index == 0 { peak.move(to: spot) } else { peak.line(to: spot) }
                }
                Palette.amber.withAlphaComponent(0.55).setStroke()
                peak.lineWidth = 1
                peak.stroke()
            }
            let line = NSBezierPath()
            for (index, point) in segment.enumerated() {
                let spot = NSPoint(x: xPosition(point.time), y: yPosition(point.avg))
                if index == 0 { line.move(to: spot) } else { line.line(to: spot) }
            }
            Palette.cyan.setStroke()
            line.lineWidth = 2
            line.lineJoinStyle = .round
            line.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()

        if let index = hoverIndex, index < points.count {
            let point = points[index]
            let x = xPosition(point.time)
            NSColor.white.withAlphaComponent(0.35).setStroke()
            let cross = NSBezierPath()
            cross.move(to: NSPoint(x: x, y: frame.minY))
            cross.line(to: NSPoint(x: x, y: frame.maxY))
            cross.lineWidth = 1
            cross.stroke()
            Palette.cyan.setFill()
            NSBezierPath(ovalIn: NSRect(x: x - 4, y: yPosition(point.avg) - 4, width: 8, height: 8)).fill()
            let stamp: DateFormatter
            switch range {
            case .hour, .day: stamp = HistoryChart.formatter("EEE MMM d, h:mm a")
            case .week, .month: stamp = HistoryChart.formatter("EEE MMM d, h a")
            case .quarter, .year: stamp = HistoryChart.formatter("EEE MMM d, yyyy")
            }
            var text = "\(stamp.string(from: Date(timeIntervalSince1970: point.time)))\naverage \(memText(point.avg))"
            if range.bucket > 60 { text += "\npeak \(memText(point.peak))" }
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                                                             .foregroundColor: Palette.text]
            let size = (text as NSString).boundingRect(with: NSSize(width: 400, height: 200), options: .usesLineFragmentOrigin,
                                                       attributes: attributes).size
            var box = NSRect(x: x + 12, y: frame.minY + 6, width: size.width + 16, height: size.height + 12)
            if box.maxX > bounds.maxX - 4 { box.origin.x = x - 12 - box.width }
            NSColor(srgbRed: 0.04, green: 0.05, blue: 0.07, alpha: 0.95).setFill()
            NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
            (text as NSString).draw(in: box.insetBy(dx: 8, dy: 6), withAttributes: attributes)
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        hoverIndex = points.indices.min { abs(xPosition(points[$0].time) - x) < abs(xPosition(points[$1].time) - x) }
        needsDisplay = true
    }
    override func mouseExited(with event: NSEvent) { hoverIndex = nil; needsDisplay = true }
}

// MARK: - Dashboard

final class Dashboard: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 1180, height: 900),
        styleMask: [.titled, .closable, .miniaturizable, .resizable],
        backing: .buffered, defer: false
    )
    let collector = Collector()
    let preferences = UserDefaults.standard
    let fontSlider = NSSlider(value: 16, minValue: 12, maxValue: 28, target: nil, action: nil)
    let sizeLabel = label("16 pt", color: Palette.secondary)
    let topToggle = NSButton(checkboxWithTitle: "Always on top", target: nil, action: nil)
    let refreshChoices: [Double] = [0.5, 1, 2, 5, 10]
    let refreshPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let opacitySlider = NSSlider(value: 1, minValue: 0.3, maxValue: 1, target: nil, action: nil)
    let connection = label("Starting collector…", color: Palette.secondary)

    let verdictTitle = label("Checking your Mac…")
    let verdictDetail = WrapField(wrappingLabelWithString: "")
    var verdictBox = NSView()

    let memBig = label("—")
    let memBar = LevelBar()
    let swapBar = LevelBar()
    let memLine1 = label("", color: Palette.secondary)
    let memLine2 = label("", color: Palette.secondary)
    let memLine3 = label("", color: Palette.secondary)
    let cpuBig = label("—")
    let cpuLine = label("", color: Palette.secondary)
    let coreBars = CoreBars()
    let coreCaption = label("", color: Palette.secondary)
    let diskBig = label("—")
    let diskLine1 = label("", color: Palette.secondary)
    let diskLine2 = label("", color: Palette.secondary)
    let netBig = label("—")
    let netLine = label("", color: Palette.secondary)
    let pingLine = label("", color: Palette.secondary)
    var tileStatus: [String: NSTextField] = [:]
    var tileBox: [String: NSView] = [:]

    let memTable = MetricTable(
        columns: [("App", 220), ("Procs", 56), ("In RAM", 88), ("Compressed", 112), ("Total", 88)],
        rows: 8, accent: Palette.cyan)
    let cpuTable = MetricTable(
        columns: [("App", 220), ("Procs", 56), ("CPU", 80)], rows: 8, accent: Palette.purple)
    let diskTable = MetricTable(
        columns: [("App", 220), ("Procs", 56), ("Read MB/s", 110), ("Write MB/s", 110)],
        rows: 6, accent: Palette.amber)
    var memGroups: [ProcessGroup] = []
    var cpuGroups: [ProcessGroup] = []
    var diskGroups: [ProcessGroup] = []
    var fixes: [ProcessGroup] = []
    var windowServerGroup: ProcessGroup?
    var fixButtons: [NSButton] = []
    let fixRow = stack(.horizontal, spacing: 10)
    let memberTable = MetricTable(
        columns: [("Process", 250), ("PID", 80), ("In RAM", 100), ("Compressed", 130), ("CPU", 80), ("Running", 120)],
        rows: 8, accent: Palette.cyan)
    var memberPanel: NSPanel?
    var memberGroup: ProcessGroup?

    let history = MemoryHistory()
    var latestTracked: [Tracked] = []
    let bootLine = label("Last full restart: …", color: Palette.text)
    let screenLine = label("Screen session (WindowServer) started: …", color: Palette.text)
    let historyButton = NSButton(title: "Memory History…", target: nil, action: nil)
    let leakyButton = NSButton(title: "Restart Memory-Hungry Apps…", target: nil, action: nil)
    var historyPanel: NSPanel?
    let historyChart = HistoryChart()
    let historyRangeControl = NSSegmentedControl(labels: HistoryRange.allCases.map { $0.title },
                                                 trackingMode: .selectOne, target: nil, action: nil)
    let historySummary = label("", color: Palette.secondary)
    var historyApp = MemoryHistory.systemKey
    var historyReloaded: Date = .distantPast

    var captionFields: [NSTextField] = []
    var bodyFields: [NSTextField] = []
    var valueFields: [NSTextField] = []
    var controlFields: [NSTextField] = []
    var fontSize: CGFloat = 16
    var refreshInterval: Double = 1
    var received = false
    var pendingSnapshot: Snapshot?
    var wasOnScreen = true
    static let hiddenInterval: Double = 10
    var lastUptimeUpdate: Date = .distantPast
    var watchdog: Timer?
    var sizeLabelWidth: NSLayoutConstraint!

    var tables: [MetricTable] { [memTable, cpuTable, diskTable, memberTable] }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.applicationIconImage = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: "Mac Activity")
        fontSize = CGFloat(preferences.double(forKey: "fontSize"))
        if !(12...28).contains(fontSize) { fontSize = 16 }
        let savedInterval = preferences.double(forKey: "refreshInterval")
        refreshInterval = refreshChoices.contains(savedInterval) ? savedInterval : 1
        collector.interval = refreshInterval
        buildWindow()
        collector.onSample = { [weak self] sample in self?.show(sample) }
        NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged(_:)),
                                               name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        collector.onError = { [weak self] error in
            self?.connection.stringValue = error
            self?.connection.textColor = Palette.red
        }
        do { try collector.start() }
        catch {
            connection.stringValue = error.localizedDescription
            connection.textColor = Palette.red
        }
        watchdog = Timer.scheduledTimer(withTimeInterval: max(10, refreshInterval * 2 + 6), repeats: false) { [weak self] _ in
            guard let self, !self.received else { return }
            self.connection.stringValue = "Waiting for the collector…"
            self.connection.textColor = Palette.amber
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        saveSnapshotIfRequested()
    }

    // Developer aid: MA_SNAPSHOT=/path.png renders the window to a file after a few seconds.
    func saveSnapshotIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["MA_SNAPSHOT"] else { return }
        let delay = Double(ProcessInfo.processInfo.environment["MA_SNAPSHOT_DELAY"] ?? "") ?? 9
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, let view = self.window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            if let data = rep.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: path))
            }
            if ProcessInfo.processInfo.environment["MA_SNAPSHOT_QUIT"] != nil { NSApp.terminate(nil) }
        }
    }

    // MARK: Layout helpers

    func caption(_ text: String) -> NSTextField {
        let field = label(text, color: Palette.secondary)
        captionFields.append(field)
        return field
    }

    func body(_ field: NSTextField) -> NSTextField {
        bodyFields.append(field)
        return field
    }

    func value(_ field: NSTextField) -> NSTextField {
        valueFields.append(field)
        return field
    }

    func card(_ content: NSView, tile: Bool = false) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.backgroundColor = Palette.card.cgColor
        box.layer?.cornerRadius = 12
        box.layer?.borderWidth = 1.5
        box.layer?.borderColor = NSColor.clear.cgColor
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 16),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -16),
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: 14),
            content.bottomAnchor.constraint(lessThanOrEqualTo: box.bottomAnchor, constant: -14),
        ])
        let natural = box.heightAnchor.constraint(equalToConstant: 0)
        natural.priority = .defaultLow
        natural.isActive = true
        return box
    }

    func section(_ title: String, hint: String, child: NSView) -> NSView {
        let heading = caption(hint.isEmpty ? title : "\(title)   ·   \(hint)")
        let content = stack(.vertical, spacing: 8)
        content.addArrangedSubview(heading)
        content.addArrangedSubview(child)
        child.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        return content
    }

    func pair(_ views: [NSView], spacing: CGFloat = 14) -> NSStackView {
        let row = stack(.horizontal, spacing: spacing)
        row.distribution = .fillEqually
        views.forEach { row.addArrangedSubview($0) }
        return row
    }

    func tile(_ name: String, big: NSTextField, rows: [NSView]) -> NSView {
        let heading = caption(name)
        let status = label("", color: Palette.green)
        captionFields.append(status)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = stack(.horizontal, spacing: 8)
        for view in [heading, spacer, status] { header.addArrangedSubview(view) }
        let content = stack(.vertical, spacing: 7)
        content.addArrangedSubview(header)
        content.addArrangedSubview(value(big))
        for row in rows {
            content.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        header.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        let box = card(content, tile: true)
        tileStatus[name] = status
        tileBox[name] = box
        return box
    }

    func apply(_ level: Level, tile name: String) {
        tileStatus[name]?.update("● \(level.word)", color: level.color)
        tileBox[name]?.updateLayer(border: level == .ok ? NSColor.clear.cgColor : level.color.withAlphaComponent(0.85).cgColor)
    }

    // MARK: Window

    func buildWindow() {
        window.title = "Mac Activity"
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = Palette.background
        window.minSize = NSSize(width: 820, height: 560)
        window.setFrameAutosaveName("MacActivityDashboard")
        let root = NSView()
        root.wantsLayer = true
        root.layer?.backgroundColor = Palette.background.cgColor
        window.contentView = root

        // Controls bar
        fontSlider.doubleValue = Double(fontSize)
        fontSlider.target = self
        fontSlider.action = #selector(changeFont)
        fontSlider.isContinuous = true
        fontSlider.toolTip = "Adjust dashboard text from 12 to 28 points"
        fontSlider.setAccessibilityLabel("Font size")
        fontSlider.widthAnchor.constraint(equalToConstant: 130).isActive = true
        topToggle.target = self
        topToggle.action = #selector(changeTop)
        topToggle.state = preferences.object(forKey: "alwaysOnTop") == nil || preferences.bool(forKey: "alwaysOnTop") ? .on : .off
        setWindowLevel()
        let textCaption = label("Text size")
        let refreshCaption = label("Refresh")
        let opacityCaption = label("Opacity")
        controlFields += [textCaption, sizeLabel, refreshCaption, opacityCaption, connection]
        refreshPopup.addItems(withTitles: refreshChoices.map { intervalTitle($0) })
        refreshPopup.selectItem(at: refreshChoices.firstIndex(of: refreshInterval) ?? 1)
        refreshPopup.target = self
        refreshPopup.action = #selector(changeRefresh)
        refreshPopup.toolTip = "How often the readings update. Slower refresh uses less CPU."
        refreshPopup.setAccessibilityLabel("Refresh interval")
        let savedOpacity = preferences.double(forKey: "opacity")
        opacitySlider.doubleValue = (0.3...1).contains(savedOpacity) ? savedOpacity : 1
        opacitySlider.target = self
        opacitySlider.action = #selector(changeOpacity)
        opacitySlider.isContinuous = true
        opacitySlider.toolTip = "Window opacity from 30% to 100%"
        opacitySlider.setAccessibilityLabel("Window opacity")
        opacitySlider.widthAnchor.constraint(equalToConstant: 80).isActive = true
        window.alphaValue = CGFloat(opacitySlider.doubleValue)
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let controls = stack(.horizontal, spacing: 10)
        let controlViews: [NSView] = [textCaption, fontSlider, sizeLabel, refreshCaption, refreshPopup,
                                      opacityCaption, opacitySlider, topToggle, spacer, connection]
        for view in controlViews { controls.addArrangedSubview(view) }
        sizeLabelWidth = sizeLabel.widthAnchor.constraint(equalToConstant: 56)
        sizeLabelWidth.isActive = true
        connection.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // Scrolling body
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let document = FlippedView()
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        let bodyStack = stack(.vertical, spacing: 14)
        fill(bodyStack, in: document, padding: 16)
        document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true

        // 1. Verdict
        let verdictContent = stack(.vertical, spacing: 6)
        verdictContent.addArrangedSubview(verdictTitle)
        verdictDetail.isEditable = false
        verdictDetail.isSelectable = true
        verdictDetail.isBordered = false
        verdictDetail.drawsBackground = false
        verdictDetail.textColor = Palette.text
        verdictDetail.lineBreakMode = .byWordWrapping
        verdictDetail.maximumNumberOfLines = 5
        verdictContent.addArrangedSubview(verdictDetail)
        verdictDetail.widthAnchor.constraint(equalTo: verdictContent.widthAnchor).isActive = true
        for index in 0..<4 {
            let button = NSButton(title: "", target: self, action: #selector(fixClicked(_:)))
            button.bezelStyle = .rounded
            button.controlSize = .large
            button.tag = index
            button.isHidden = true
            fixButtons.append(button)
            fixRow.addArrangedSubview(button)
        }
        fixRow.isHidden = true
        verdictContent.setCustomSpacing(14, after: verdictDetail)
        verdictContent.addArrangedSubview(fixRow)
        verdictBox = card(verdictContent)
        bodyStack.addArrangedSubview(verdictBox)
        verdictBox.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true

        // 1b. When the Mac and its screen session last started, plus the tools for long uptimes
        historyButton.target = self
        historyButton.action = #selector(historyClicked)
        historyButton.bezelStyle = .rounded
        historyButton.toolTip = "Memory use over time for the whole Mac"
        leakyButton.target = self
        leakyButton.action = #selector(leakyClicked)
        leakyButton.bezelStyle = .rounded
        leakyButton.toolTip = "Finds apps whose memory keeps growing and restarts them gracefully, all at once"
        controlFields += [bootLine, screenLine]
        let uptimeText = stack(.vertical, spacing: 4)
        uptimeText.addArrangedSubview(bootLine)
        uptimeText.addArrangedSubview(screenLine)
        let uptimeSpacer = NSView()
        uptimeSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let uptimeRow = stack(.horizontal, spacing: 12)
        for view in [uptimeText, uptimeSpacer, historyButton, leakyButton] { uptimeRow.addArrangedSubview(view) }
        let uptimeBox = card(uptimeRow)
        bodyStack.addArrangedSubview(uptimeBox)
        uptimeBox.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true
        uptimeRow.widthAnchor.constraint(equalTo: uptimeBox.widthAnchor, constant: -32).isActive = true

        // 2. Health tiles, in priority order
        memBar.heightAnchor.constraint(equalToConstant: 10).isActive = true
        swapBar.heightAnchor.constraint(equalToConstant: 10).isActive = true
        let memoryTile = tile("MEMORY", big: memBig, rows: [
            memBar, body(memLine1), swapBar, body(memLine2), body(memLine3),
        ])
        let cpuTile = tile("CPU", big: cpuBig, rows: [body(cpuLine), coreBars, coreCaptionRow()])
        let diskTile = tile("DISK", big: diskBig, rows: [body(diskLine1), body(diskLine2)])
        let netTile = tile("NETWORK", big: netBig, rows: [body(netLine), body(pingLine)])
        let tiles = pair([memoryTile, cpuTile, diskTile, netTile])
        tiles.alignment = .top
        for box in [cpuTile, diskTile, netTile] {
            box.heightAnchor.constraint(equalTo: memoryTile.heightAnchor).isActive = true
        }
        bodyStack.addArrangedSubview(tiles)
        tiles.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true

        // 3. Biggest offenders
        memTable.onClick = { [weak self] row in
            guard let self, row < self.memGroups.count else { return }
            self.promptAction(for: self.memGroups[row])
        }
        cpuTable.onClick = { [weak self] row in
            guard let self, row < self.cpuGroups.count else { return }
            self.promptAction(for: self.cpuGroups[row])
        }
        diskTable.onClick = { [weak self] row in
            guard let self, row < self.diskGroups.count else { return }
            self.promptAction(for: self.diskGroups[row])
        }
        let memorySection = section("MEMORY · BIGGEST APPS", hint: "click a row to quit it", child: memTable.scroll)
        let cpuSection = section("CPU · BUSIEST APPS", hint: "100% = one core", child: cpuTable.scroll)
        let offenders = pair([memorySection, cpuSection])
        offenders.distribution = .fill
        memorySection.widthAnchor.constraint(equalTo: cpuSection.widthAnchor, multiplier: 1.5).isActive = true
        offenders.alignment = .top
        bodyStack.addArrangedSubview(offenders)
        offenders.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true

        // 4. Disk and a short legend
        let legend = WrapField(wrappingLabelWithString:
            "In RAM: memory the app holds right now.\n"
            + "Compressed: memory macOS squeezed or swapped out because RAM ran short. A large number here, "
            + "plus swap in use, is what makes everything stall.\n"
            + "(sys): owned by macOS. Clicking it explains the fix, and offers a password protected force quit where that is safe.")
        legend.isEditable = false
        legend.isBordered = false
        legend.drawsBackground = false
        legend.textColor = Palette.secondary
        legend.lineBreakMode = .byWordWrapping
        legend.maximumNumberOfLines = 0
        captionFields.append(legend)
        let legendCard = card(legend)
        legend.widthAnchor.constraint(equalTo: legendCard.widthAnchor, constant: -32).isActive = true
        let lower = pair([
            section("DISK · MOST ACTIVE", hint: "click a row to quit it", child: diskTable.scroll),
            section("HOW TO READ THIS", hint: "", child: legendCard),
        ])
        lower.alignment = .top
        bodyStack.addArrangedSubview(lower)
        lower.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true

        for view in [controls, scroll] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            controls.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            controls.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            controls.topAnchor.constraint(equalTo: root.topAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 8),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        applyFonts()
        if !window.setFrameUsingName("MacActivityDashboard"), let area = NSScreen.main?.visibleFrame {
            let width = min(1240, area.width - 40)
            let height = min(940, area.height - 40)
            window.setFrame(NSRect(x: area.midX - width / 2, y: area.midY - height / 2,
                                   width: width, height: height), display: false)
        }
        buildMenu()
    }

    func coreCaptionRow() -> NSView {
        captionFields.append(coreCaption)
        return coreCaption
    }

    func buildMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Quit Mac Activity", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let windowItem = NSMenuItem()
        windowItem.title = "Window"
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)
        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }

    func applyFonts() {
        let small = max(12, fontSize - 2)
        captionFields.forEach { $0.font = .systemFont(ofSize: small, weight: .semibold) }
        bodyFields.forEach { $0.font = .monospacedSystemFont(ofSize: max(12, fontSize - 1), weight: .regular) }
        valueFields.forEach { $0.font = .monospacedDigitSystemFont(ofSize: fontSize + 6, weight: .semibold) }
        controlFields.forEach { $0.font = .systemFont(ofSize: small) }
        verdictTitle.font = .systemFont(ofSize: fontSize + 6, weight: .bold)
        verdictDetail.font = .systemFont(ofSize: fontSize, weight: .regular)
        tables.forEach { $0.resize(fontSize) }
        topToggle.font = .systemFont(ofSize: small)
        refreshPopup.font = .systemFont(ofSize: small)
        fixButtons.forEach { $0.font = .systemFont(ofSize: small, weight: .semibold) }
        historyButton.font = .systemFont(ofSize: small)
        leakyButton.font = .systemFont(ofSize: small)
        coreBars.barHeight = max(26, fontSize * 1.5)
        sizeLabel.stringValue = "\(Int(fontSize)) pt"
        sizeLabelWidth?.constant = fontSize * 3.4
        window.minSize = NSSize(width: 820, height: 560)
    }

    // MARK: Controls

    func intervalTitle(_ seconds: Double) -> String {
        seconds < 1 ? "\(seconds) s" : "\(Int(seconds)) s"
    }

    @objc func changeFont() {
        fontSize = CGFloat(fontSlider.doubleValue.rounded())
        preferences.set(Double(fontSize), forKey: "fontSize")
        applyFonts()
    }

    @objc func changeRefresh() {
        let index = min(max(0, refreshPopup.indexOfSelectedItem), refreshChoices.count - 1)
        refreshInterval = refreshChoices[index]
        preferences.set(refreshInterval, forKey: "refreshInterval")
        collector.setInterval(onScreen ? refreshInterval : max(refreshInterval, Dashboard.hiddenInterval))
    }

    @objc func changeOpacity() {
        preferences.set(opacitySlider.doubleValue, forKey: "opacity")
        window.alphaValue = CGFloat(opacitySlider.doubleValue)
    }

    @objc func changeTop() {
        preferences.set(topToggle.state == .on, forKey: "alwaysOnTop")
        setWindowLevel()
    }

    func setWindowLevel() {
        window.level = topToggle.state == .on ? .floating : .normal
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    // MARK: Live data

    func levelFor(_ snapshot: Snapshot, _ key: String) -> Level {
        Level(rawValue: snapshot.levels[key] ?? "ok") ?? .ok
    }

    func show(_ snapshot: Snapshot) {
        received = true
        // History is kept whether or not anyone is looking.
        showUptimeIfNeeded(snapshot)
        if let tracked = snapshot.tracked, !tracked.isEmpty {
            latestTracked = tracked
            var samples = tracked.map { (name: $0.name, mb: $0.total) }
            samples.append((name: MemoryHistory.systemKey, mb: snapshot.system.used))
            if history.record(samples) { reloadHistory() }
        }
        // Hidden, minimized or on another Space: keep the newest sample and draw it on return.
        guard onScreen else {
            pendingSnapshot = snapshot
            return
        }
        pendingSnapshot = nil
        draw(snapshot)
    }

    func draw(_ snapshot: Snapshot) {
        connection.update("Live · \(intervalTitle(refreshInterval))" + (snapshot.topAvailable ? "" : " · system apps loading"),
                          color: Palette.green)

        let verdict = Level(rawValue: snapshot.verdict.level) ?? .ok
        verdictTitle.update(snapshot.verdict.title, color: verdict.color)
        let detailWidth = max(200, verdictBox.bounds.width - 32)
        if verdictDetail.stringValue != snapshot.verdict.detail || verdictDetail.preferredMaxLayoutWidth != detailWidth {
            verdictDetail.stringValue = snapshot.verdict.detail
            verdictDetail.preferredMaxLayoutWidth = detailWidth
            verdictDetail.invalidateIntrinsicContentSize()
        }
        verdictBox.updateLayer(
            background: verdict == .ok ? Palette.card.cgColor : verdict.color.withAlphaComponent(0.13).cgColor,
            border: verdict == .ok ? NSColor.clear.cgColor : verdict.color.withAlphaComponent(0.85).cgColor)

        fixes = Array(snapshot.fixes.prefix(3))
        windowServerGroup = (snapshot.memTop + snapshot.cpuTop).first { $0.name == "WindowServer" }
        for (index, button) in fixButtons.enumerated() {
            if index < fixes.count {
                button.update(title: "Quit \(fixes[index].name)  ·  frees \(memText(fixes[index].frees ?? fixes[index].total))", hidden: false)
            } else if index == 3, let server = windowServerGroup, server.total >= 3000 || server.cpu >= 60 {
                button.update(title: "Reset screen drawing  ·  WindowServer \(memText(server.total))", hidden: false)
            } else {
                button.update(title: "", hidden: true)
            }
        }
        let noFixes = fixButtons.allSatisfy { $0.isHidden }
        if fixRow.isHidden != noFixes { fixRow.isHidden = noFixes }

        let system = snapshot.system
        let memoryLevel = levelFor(snapshot, "memory")
        memBig.update("\(memText(system.used)) / \(memText(system.memTotal))")
        memBar.fraction = system.memTotal > 0 ? CGFloat(system.used / system.memTotal) : 0
        memBar.color = memoryLevel.color
        let swapRatio = system.memTotal > 0 ? system.swapUsed / system.memTotal : 0
        swapBar.fraction = CGFloat(min(1, swapRatio))
        swapBar.color = swapRatio >= 0.5 ? Palette.red : swapRatio >= 0.15 ? Palette.amber : Palette.green
        memLine1.update("Swap \(memText(system.swapUsed)) · \(num(system.swapRate, 0)) MB/s")
        memLine2.update("App \(memText(system.app)) · Wired \(memText(system.wired))")
        memLine3.update("Compressed \(memText(system.compressed))")
        apply(memoryLevel, tile: "MEMORY")

        cpuBig.update("\(num(system.cpu, 0))% busy")
        cpuLine.update("Load \(num(system.load1, 0)) · \(system.cores) cores")
        coreBars.values = system.perCore
        let performance = max(0, system.cores - system.efficiencyCores)
        coreCaption.update(system.efficiencyCores > 0
            ? "\(system.efficiencyCores) efficiency + \(performance) performance cores"
            : "\(system.cores) cores")
        apply(levelFor(snapshot, "cpu"), tile: "CPU")

        diskBig.update("Read \(num(snapshot.disk?.read, 1))")
        diskLine1.update("Write \(num(snapshot.disk?.write, 1)) MB/s")
        diskLine2.update(snapshot.diskTop.first.map { "Busiest: \($0.name)" } ?? "Nothing busy")
        apply(levelFor(snapshot, "disk"), tile: "DISK")

        netBig.update("↓\(num(snapshot.down, 1)) ↑\(num(snapshot.up, 1))")
        netLine.update("Mbps · \(snapshot.interface)")
        let pings = snapshot.pings.map { ping -> String in
            if let ms = ping.ms { return "\(Int(ms)) ms" }
            return ping.ok == false ? "lost" : "…"
        }
        pingLine.update("Ping " + pings.joined(separator: " · "),
                        color: snapshot.pings.contains { $0.ok == false } ? Palette.red : Palette.secondary)
        apply(levelFor(snapshot, "network"), tile: "NETWORK")

        memGroups = Array(snapshot.memTop.prefix(8))
        cpuGroups = Array(snapshot.cpuTop.prefix(8))
        diskGroups = Array(snapshot.diskTop.prefix(6))
        let topMemory = max(1, memGroups.map { $0.total }.max() ?? 1)
        memTable.set(memGroups.map {
            [displayName($0), procs($0), memText($0.ram), memText($0.cmprs), memText($0.total)]
        }, fractions: memGroups.map { CGFloat($0.total / topMemory) })
        let topCPU = max(100, cpuGroups.map { $0.cpu }.max() ?? 100)
        cpuTable.set(cpuGroups.map { [displayName($0), procs($0), "\(num($0.cpu, 0))%"] },
                     fractions: cpuGroups.map { CGFloat($0.cpu / topCPU) })
        let topDisk = max(1, diskGroups.map { $0.io }.max() ?? 1)
        diskTable.set(diskGroups.map { [displayName($0), procs($0), num($0.read, 2), num($0.write, 2)] },
                      fractions: diskGroups.map { CGFloat($0.io / topDisk) })
        if memberPanel?.isVisible == true, let name = memberGroup?.name,
           let fresh = (snapshot.memTop + snapshot.cpuTop + snapshot.diskTop + snapshot.fixes)
               .first(where: { $0.name == name && $0.members != nil }) {
            memberGroup = fresh
            refreshMembers()
        }
    }

    // MARK: Visibility

    /// True while the dashboard or its process list can actually be seen.
    var onScreen: Bool {
        [window, memberPanel].contains { candidate in
            guard let candidate else { return false }
            return candidate.isVisible && candidate.occlusionState.contains(.visible)
        }
    }

    @objc func occlusionChanged(_ notification: Notification) {
        let visible = onScreen
        guard visible != wasOnScreen else { return }
        wasOnScreen = visible
        // While nobody can see it, sample every 10 s: enough for history, far less work.
        collector.setInterval(visible ? refreshInterval : max(refreshInterval, Dashboard.hiddenInterval))
        if visible, let snapshot = pendingSnapshot {
            pendingSnapshot = nil
            draw(snapshot)
        }
    }

    @objc func fixClicked(_ sender: NSButton) {
        if sender.tag == 3 {
            if let server = windowServerGroup { promptAction(for: server) }
        } else if sender.tag < fixes.count {
            promptAction(for: fixes[sender.tag])
        }
    }

    func displayName(_ group: ProcessGroup) -> String {
        if group.name == "Virtual Machine host", let owner = group.owner { return "\(owner)'s VM" }
        return group.hidden ? "\(group.name) (sys)" : group.name
    }

    func procs(_ group: ProcessGroup) -> String {
        group.count > 1 ? "×\(group.count)" : ""
    }

    // MARK: Quit and force quit

    func isProtected(_ name: String) -> Bool {
        ["kernel_task", "launchd", "WindowServer", "loginwindow"].contains(name)
    }

    // Plain language: what this is and exactly what to do about it.
    func knowledge(for group: ProcessGroup) -> String? {
        let name = group.name
        let owner = group.owner
        switch name {
        case "Virtual Machine host":
            guard let owner else {
                return "A virtual machine started through Apple's Virtualization framework by an app such as Docker or UTM. Quit the app that owns it to release the memory."
            }
            if owner == "Claude" {
                return "This is the Linux virtual machine the Claude desktop app runs for Cowork. It is stored in Claude's Application Support folder as claudevm. It keeps running, and keeps its memory, for as long as the Claude app is open, even when you are not using Cowork. Quitting Claude releases all of it and ends any Cowork session."
            }
            return "A virtual machine that \(owner) started. Quitting \(owner) releases it."
        case "WindowServer":
            return "WindowServer draws everything on your screen. When it grows this large and busy, clicks pause and the spinning wheel appears. macOS does not allow it to be force quit. Logging out and back in resets it completely, and closing windows and apps that draw a lot (Word, Excel, browsers, video calls) lowers its load."
        case "ChatGPT":
            return "The ChatGPT desktop app. Its Codex features run as many separate helper processes, which is why there are so many. If you are not using it right now, quit it to free this memory. Reopening is quick."
        case "claude":
            var text = "Claude Code terminal sessions, one process per open session. Idle sessions keep their memory for as long as they stay open. Use Show Each Process to pick by age and quit the old ones. This includes any session you are using right now."
            if let owner { text += " They run inside \(owner), so quitting \(owner) ends all of them." }
            return text
        case "Claude":
            return "The Claude desktop app and its helper processes. Quitting it also stops its virtual machine."
        case "Microsoft Word", "Microsoft Excel", "Microsoft PowerPoint", "Microsoft Outlook":
            return "Office apps keep large caches in memory. Save your documents first, then quit it and reopen it when needed."
        case "Slack":
            return "Slack runs a helper process for each window and workspace. Quitting and reopening it usually gives back a good part of this memory."
        case "OneDrive":
            return "The OneDrive sync client. Quitting pauses syncing until you open it again."
        case "Microsoft Defender":
            return "Security software, likely managed by your company. Quitting it may be blocked or reported to IT. Leave it alone unless IT says otherwise."
        case "epsext":
            return "Looks like an endpoint security extension, usually managed by IT. Leave it alone unless IT says otherwise."
        case "searchpartyuseragent":
            return "Part of Find My's network of nearby devices. It sometimes spins at a full CPU core for hours. Force quitting it is safe, and macOS starts it again only when needed."
        case "syspolicyd":
            return "macOS security checks (Gatekeeper and notarization). High CPU usually follows many apps launching or a scan. It restarts itself."
        case "PeerPaymentMessagesExtension":
            return "The Apple Pay in Messages extension. It only runs on demand, so force quitting it is safe."
        default:
            break
        }
        if name.hasPrefix("mdworker") || name == "mds" || name == "mds_stores" {
            return "Spotlight indexing. It is safe to stop, and macOS restarts it later."
        }
        if name == "Finder" || name == "Dock" {
            return "macOS restarts this automatically within a second or two."
        }
        if name.hasSuffix("(Renderer)"), let owner {
            return "One window or page of \(owner) being drawn. Force quitting just this one usually leaves the rest of \(owner) running and shows a reload message."
        }
        return nil
    }

    func describe(_ group: ProcessGroup) -> String {
        var parts: [String] = []
        if let text = knowledge(for: group) {
            parts.append(text)
        } else if let owner = group.owner {
            parts.append("Part of \(owner), the app that started it.")
        }
        if let reason = group.reason { parts.append(reason) }
        var usage = "Using \(memText(group.total)): \(memText(group.ram)) in memory plus \(memText(group.cmprs)) compressed or swapped out. CPU \(num(group.cpu, 0))%."
        if let up = group.up { usage += " Running for \(durationText(up))." }
        parts.append(usage)
        if group.count > 1, let members = group.members, !members.isEmpty {
            let biggest = members.prefix(3).map { "\($0.name) \(memText($0.ram + $0.cmprs))" }.joined(separator: ", ")
            parts.append("\(group.count) processes. Biggest: \(biggest).")
        }
        parts.append(group.hidden
            ? "macOS owns this process, so it cannot be quit without your password. Most system processes restart on their own."
            : "Quit Gracefully asks it to close, like Command Q, so it can save first. Quit and Restart does that, then opens it again fresh, which clears memory it has built up. Force Quit ends it immediately and unsaved work is lost.")
        if let path = group.path { parts.append(path) }
        return parts.joined(separator: "\n\n")
    }

    func info(_ title: String, _ text: String, on host: NSWindow? = nil) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        alert.beginSheetModal(for: host ?? window)
    }

    func promptAction(for group: ProcessGroup, on hostWindow: NSWindow? = nil) {
        let host = hostWindow ?? window
        let ownPIDs: Set<Int> = [Int(ProcessInfo.processInfo.processIdentifier), collector.pid]
        let candidates = group.pids.filter { !ownPIDs.contains($0) }
        if candidates.isEmpty {
            info("That is this dashboard", "Mac Activity cannot quit itself from here. Use Command Q.", on: host)
            return
        }
        let targets = candidates.filter { $0 > 1 }
        if targets.isEmpty || ["kernel_task", "launchd"].contains(group.name) {
            info("\(group.name) is macOS itself",
                 "It cannot be quit. High kernel_task use usually points to heat or memory pressure, so freeing memory is the cure.",
                 on: host)
            return
        }
        let ownerTargets = (group.ownerPids ?? []).filter { !ownPIDs.contains($0) && $0 > 1 }
        var actions: [(title: String, destructive: Bool, run: () -> Void)] = []
        if group.hidden {
            if !isProtected(group.name) {
                actions.append(("Force Quit (asks for your password)…", true, { [weak self] in
                    self?.adminKill(targets, name: group.name, on: host)
                }))
            }
            if group.name == "WindowServer" {
                actions.append(("Log Out to Reset It…", false, { [weak self] in self?.logOut(on: host) }))
            }
        } else {
            actions.append(("Quit \(group.name) Gracefully", false, { [weak self] in
                self?.terminate(targets, force: false, name: group.name, on: host)
            }))
            if let app = restartableApp(pids: group.pids, name: group.name) {
                actions.append(("Quit and Restart \(group.name)", false, { [weak self] in
                    self?.restartApps([app], on: host)
                }))
            }
            actions.append(("Force Quit \(group.name)", true, { [weak self] in
                self?.terminate(targets, force: true, name: group.name, on: host)
            }))
            if let owner = group.owner, !ownerTargets.isEmpty {
                actions.append(("Quit \(owner) Instead", false, { [weak self] in
                    self?.terminate(ownerTargets, force: false, name: owner, on: host)
                }))
                if restartableApp(pids: group.pids, name: group.name) == nil,
                   let app = restartableApp(pids: ownerTargets, name: owner) {
                    actions.append(("Quit and Restart \(owner)", false, { [weak self] in
                        self?.restartApps([app], on: host)
                    }))
                }
                actions.append(("Force Quit \(owner)", true, { [weak self] in
                    self?.terminate(ownerTargets, force: true, name: owner, on: host)
                }))
            }
        }
        if history.hasData(app: group.name) {
            actions.append(("Memory History…", false, { [weak self] in self?.showHistory(for: group.name) }))
        }
        if group.count > 1, group.members?.isEmpty == false {
            actions.append(("Show Each Process…", false, { [weak self] in self?.showMembers(group) }))
        }
        actions.append(("Cancel", false, {}))

        let alert = NSAlert()
        alert.alertStyle = group.hidden ? .informational : .warning
        alert.messageText = group.hidden ? "\(group.name) belongs to macOS" : "Quit \(group.name)?"
        alert.informativeText = describe(group)
        for action in actions {
            alert.addButton(withTitle: action.title).hasDestructiveAction = action.destructive
        }
        alert.beginSheetModal(for: host) { response in
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            if index >= 0 && index < actions.count { actions[index].run() }
        }
    }

    func terminate(_ pids: [Int], force: Bool, name: String, on host: NSWindow?) {
        var denied = 0
        for pid in pids {
            if !force, let app = NSRunningApplication(processIdentifier: pid_t(pid)) {
                app.terminate()
                continue
            }
            if kill(pid_t(pid), force ? SIGKILL : SIGTERM) != 0 && errno != ESRCH { denied += 1 }
        }
        if denied > 0 {
            info("Could not quit everything",
                 "\(denied) of \(pids.count) processes in \(name) belong to another user or to macOS, so they were left running.",
                 on: host)
        }
    }

    func adminKill(_ pids: [Int], name: String, on host: NSWindow?) {
        let list = pids.map(String.init).joined(separator: " ")
        var error: NSDictionary?
        NSAppleScript(source: "do shell script \"/bin/kill -9 \(list)\" with administrator privileges")?
            .executeAndReturnError(&error)
        if let error, (error[NSAppleScript.errorNumber] as? Int) != -128 {
            info("Could not quit \(name)",
                 "macOS refused: \(error[NSAppleScript.errorMessage] ?? "unknown error"). Some security software is protected and cannot be ended this way.",
                 on: host)
        }
    }

    func logOut(on host: NSWindow?) {
        var error: NSDictionary?
        NSAppleScript(source: "tell application \"System Events\" to log out")?.executeAndReturnError(&error)
        if let error {
            info("Could not start the log out",
                 "macOS did not allow it (\(error[NSAppleScript.errorMessage] ?? "unknown error")). Use the Apple menu, then Log Out.",
                 on: host)
        }
    }

    // MARK: Restart, history and uptime

    static let neverBulkRestart: Set<String> = [
        "com.apple.finder", "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable", "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92",
    ]

    /// The regular, relaunchable app behind these processes, if there is one.
    func restartableApp(pids: [Int], name: String) -> NSRunningApplication? {
        let own = Bundle.main.bundleIdentifier
        func usable(_ app: NSRunningApplication) -> Bool {
            app.activationPolicy == .regular && app.bundleURL != nil && !app.isTerminated
                && app.bundleIdentifier != own && app.bundleIdentifier != "com.apple.finder"
        }
        for pid in pids {
            if let app = NSRunningApplication(processIdentifier: pid_t(pid)), usable(app) { return app }
        }
        return NSWorkspace.shared.runningApplications.first { usable($0) && $0.localizedName == name }
    }

    /// Asks each app to quit the normal way, waits for it to finish, then opens it again.
    /// An app that is waiting on a "Save changes?" sheet is left alone and not relaunched.
    func restartApps(_ apps: [NSRunningApplication], on host: NSWindow?) {
        struct Item { let name: String; let url: URL; let app: NSRunningApplication }
        var pending = apps.compactMap { app -> Item? in
            guard let url = app.bundleURL else { return nil }
            return Item(name: app.localizedName ?? url.deletingPathExtension().lastPathComponent, url: url, app: app)
        }
        guard !pending.isEmpty else { return }
        pending.forEach { $0.app.terminate() }
        let deadline = Date().addingTimeInterval(60)
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            for item in pending where item.app.isTerminated {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    let configuration = NSWorkspace.OpenConfiguration()
                    configuration.activates = false
                    NSWorkspace.shared.openApplication(at: item.url, configuration: configuration) { _, error in
                        guard let error else { return }
                        DispatchQueue.main.async {
                            self?.info("Could not reopen \(item.name)", error.localizedDescription, on: host)
                        }
                    }
                }
            }
            pending.removeAll { $0.app.isTerminated }
            if pending.isEmpty { timer.invalidate(); return }
            if Date() > deadline {
                timer.invalidate()
                let names = pending.map { $0.name }.joined(separator: ", ")
                self?.info("Still open: \(names)",
                           "\(pending.count == 1 ? "It" : "They") did not quit within a minute, usually because of a Save prompt. "
                           + "Finish that, quit it yourself, and reopen it. Nothing was force quit.", on: host)
            }
        }
    }

    struct RestartCandidate {
        let name: String
        let app: NSRunningApplication
        let mb: Double
        let reason: String
        let score: Double
    }

    /// Apps whose memory has climbed over the last day, or that have run for days and grown large.
    func restartCandidates() -> [RestartCandidate] {
        let now = Date()
        var seen = Set<pid_t>()
        var found: [RestartCandidate] = []
        for item in latestTracked where item.total >= 400 {
            guard let app = restartableApp(pids: item.pids, name: item.name),
                  !Dashboard.neverBulkRestart.contains(app.bundleIdentifier ?? ""), seen.insert(app.processIdentifier).inserted else { continue }
            let age = app.launchDate.map { now.timeIntervalSince($0) }
            if let growth = history.growth(app: item.name, now: now),
               growth.perHour >= 10, growth.rise >= 200, growth.rise >= growth.start * 0.2 {
                found.append(RestartCandidate(name: item.name, app: app, mb: item.total,
                    reason: "grew \(memText(growth.rise)) in the last \(durationText(growth.hours * 3600))",
                    score: growth.rise + 1000))
            } else if let age, age >= 3 * 86400, item.total >= 1500 {
                found.append(RestartCandidate(name: item.name, app: app, mb: item.total,
                    reason: "open \(durationText(age)) and now large", score: item.total))
            }
        }
        return found.sorted { $0.score > $1.score }
    }

    @objc func leakyClicked() {
        let found = restartCandidates()
        if found.isEmpty {
            info("No apps need a restart right now",
                 "Nothing has grown steadily over the last day, and no large app has been open for days. "
                 + "History needs a few hours of readings before growth can be spotted.")
            return
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Restart \(found.count) memory-hungry app\(found.count == 1 ? "" : "s")?"
        alert.informativeText = "Each one is asked to quit the normal way, like Command Q, then opened again. "
            + "Apps with unsaved work will ask you to save first and are left running if you do not. "
            + "Uncheck anything you want to keep open."
        let list = stack(.vertical, spacing: 8)
        var boxes: [NSButton] = []
        for candidate in found {
            let box = NSButton(checkboxWithTitle: "\(candidate.name)  ·  \(memText(candidate.mb))  ·  \(candidate.reason)",
                               target: nil, action: nil)
            box.state = .on
            boxes.append(box)
            list.addArrangedSubview(box)
        }
        list.setFrameSize(list.fittingSize)
        alert.accessoryView = list
        alert.addButton(withTitle: "Restart Selected")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            let chosen = zip(found, boxes).filter { $0.1.state == .on }.map { $0.0.app }
            self?.restartApps(chosen, on: self?.window)
        }
    }

    /// The uptime lines count minutes, so redrawing them every few seconds is enough.
    func showUptimeIfNeeded(_ snapshot: Snapshot) {
        guard onScreen, Date().timeIntervalSince(lastUptimeUpdate) >= 5 else { return }
        lastUptimeUpdate = Date()
        showUptime(snapshot)
    }

    func showUptime(_ snapshot: Snapshot) {
        let formatter = HistoryChart.formatter("EEE MMM d, h:mm a")
        func line(_ title: String, _ epoch: Double?) -> String {
            guard let epoch else { return "\(title): unknown" }
            let ago = max(0, Date().timeIntervalSince1970 - epoch)
            return "\(title): \(formatter.string(from: Date(timeIntervalSince1970: epoch)))  ·  \(durationText(ago)) ago"
        }
        let stale = snapshot.boot.map { Date().timeIntervalSince1970 - $0 > 30 * 86400 } ?? false
        bootLine.update(line("Last full restart", snapshot.boot), color: stale ? Palette.amber : Palette.text)
        screenLine.update(line("Screen session (WindowServer) started", snapshot.windowServerStart))
    }

    // MARK: Memory history window

    @objc func historyClicked() { showHistory(for: MemoryHistory.systemKey) }

    @objc func historyRangeChanged() {
        preferences.set(historyRangeControl.selectedSegment, forKey: "historyRange")
        reloadHistory(force: true)
    }

    func showHistory(for name: String) {
        historyApp = name
        if historyPanel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 900, height: 520),
                                styleMask: [.titled, .closable, .resizable, .utilityWindow],
                                backing: .buffered, defer: false)
            panel.appearance = NSAppearance(named: .darkAqua)
            panel.backgroundColor = Palette.background
            panel.isReleasedWhenClosed = false
            panel.level = .floating
            panel.minSize = NSSize(width: 640, height: 380)
            let saved = preferences.object(forKey: "historyRange") as? Int ?? HistoryRange.day.rawValue
            historyRangeControl.selectedSegment = HistoryRange.allCases.indices.contains(saved) ? saved : HistoryRange.day.rawValue
            historyRangeControl.target = self
            historyRangeControl.action = #selector(historyRangeChanged)
            historySummary.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
            let note = label("Recorded every minute while Mac Activity is open. Hover the chart for exact values. "
                             + "Amber line: the highest reading in each period.", color: Palette.secondary)
            note.font = .systemFont(ofSize: 12)
            let column = stack(.vertical, spacing: 12)
            for view in [historyRangeControl, historySummary, historyChart, note] { column.addArrangedSubview(view) }
            historyChart.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
            historyChart.heightAnchor.constraint(greaterThanOrEqualToConstant: 260).isActive = true
            let content = NSView()
            fill(column, in: content, padding: 16)
            panel.contentView = content
            historyPanel = panel
        }
        historyPanel?.title = name == MemoryHistory.systemKey ? "Whole Mac: memory in use" : "\(name): memory history"
        reloadHistory(force: true)
        historyPanel?.center()
        historyPanel?.makeKeyAndOrderFront(nil)
    }

    func reloadHistory(force: Bool = false) {
        guard historyPanel?.isVisible == true else { return }
        guard let range = HistoryRange(rawValue: max(0, historyRangeControl.selectedSegment)) else { return }
        let now = Date()
        historyChart.range = range
        historyChart.windowEnd = now.timeIntervalSince1970
        let points = history.series(app: historyApp, range: range, now: now)
        historyChart.points = points
        if let first = points.first, let last = points.last {
            let change = last.avg - first.avg
            let average = points.reduce(0) { $0 + $1.avg } / Double(points.count)
            historySummary.stringValue = "Now \(memText(last.avg))   ·   Average \(memText(average))   ·   "
                + "Peak \(memText(points.map { $0.peak }.max() ?? 0))   ·   "
                + "Change \(change >= 0 ? "+" : "−")\(memText(abs(change)))"
        } else {
            historySummary.stringValue = "No readings in this range yet."
        }
    }

    // MARK: Each process in an app

    func singleProcess(_ member: Member, of group: ProcessGroup) -> ProcessGroup {
        ProcessGroup(name: member.name, count: 1, pids: [member.pid], main: member.pid,
                     ram: member.ram, cmprs: member.cmprs, cpu: member.cpu, read: 0, write: 0,
                     hidden: group.hidden, total: member.ram + member.cmprs, io: 0,
                     owner: group.name, ownerPids: group.pids, path: nil, up: member.up)
    }

    func refreshMembers() {
        guard let group = memberGroup, let members = group.members else { return }
        let biggest = max(1, members.map { $0.ram + $0.cmprs }.max() ?? 1)
        memberTable.set(members.map {
            [$0.name, String($0.pid), memText($0.ram), memText($0.cmprs), "\(num($0.cpu, 0))%", durationText($0.up)]
        }, fractions: members.map { CGFloat(($0.ram + $0.cmprs) / biggest) })
    }

    func showMembers(_ group: ProcessGroup) {
        memberGroup = group
        if memberPanel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 940, height: 420),
                                styleMask: [.titled, .closable, .resizable, .utilityWindow],
                                backing: .buffered, defer: false)
            panel.appearance = NSAppearance(named: .darkAqua)
            panel.backgroundColor = Palette.background
            panel.isReleasedWhenClosed = false
            panel.level = .floating
            let content = NSView()
            content.wantsLayer = true
            content.layer?.backgroundColor = Palette.background.cgColor
            let hint = caption("Click a process to quit just that one. Oldest and biggest are the best candidates.")
            let column = stack(.vertical, spacing: 10)
            column.addArrangedSubview(hint)
            column.addArrangedSubview(memberTable.scroll)
            memberTable.scroll.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
            fill(column, in: content, padding: 16)
            panel.contentView = content
            memberTable.onClick = { [weak self] row in
                guard let self, let group = self.memberGroup, let members = group.members, row < members.count else { return }
                self.promptAction(for: self.singleProcess(members[row], of: group), on: self.memberPanel)
            }
            memberPanel = panel
            applyFonts()
        }
        refreshMembers()
        memberPanel?.title = "\(group.name): each process"
        let rowHeight = ceil(fontSize * 1.55) + 3
        memberPanel?.setContentSize(NSSize(width: max(900, fontSize * 48),
                                           height: rowHeight * 8 + fontSize + 16 + 60))
        memberPanel?.center()
        memberPanel?.makeKeyAndOrderFront(nil)
    }

    // MARK: App lifecycle

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) {
        watchdog?.invalidate()
        collector.stop()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        window.makeKeyAndOrderFront(nil)
        return true
    }
}

signal(SIGPIPE, SIG_IGN)
let application = NSApplication.shared
let dashboard = Dashboard()
application.delegate = dashboard
application.run()
