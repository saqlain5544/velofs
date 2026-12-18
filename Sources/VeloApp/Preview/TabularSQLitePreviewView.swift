import AppKit
import CVeloCore

@MainActor
final class TabularSQLitePreviewView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let summaryLabel = NSTextField(labelWithString: "")
    private let immutableBadge = NSTextField(labelWithString: " IMMUTABLE RO ")
    private let microStatsLabel = NSTextField(labelWithString: "")
    private let pillsScroll = NSScrollView()
    private let pillsStack = NSStackView()
    private let ddlTextView = NSTextView()
    private let ddlScroll = NSScrollView()

    private let prevPageBtn = NSButton(title: "◀ Prev", target: nil, action: nil)
    private let nextPageBtn = NSButton(title: "Next ▶", target: nil, action: nil)
    private let pageLabel = NSTextField(labelWithString: "")
    private let paginationBar = NSStackView()

    private let tableScroll = NSScrollView()
    private let tableView = NSTableView()

    private var columns: [String] = []
    private var colTypes: [String] = []
    private var rows: [[String]] = []

    private var currentSQLiteURL: URL?
    private var currentSQLiteTable: String?
    private var sqliteTables: [(name: String, type: String, ddl: String, rowCount: Int64)] = []
    private var pageOffset: Int = 0
    private let pageSize: Int = 500
    private var loadGeneration: UInt64 = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        summaryLabel.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
        summaryLabel.textColor = .labelColor

        immutableBadge.font = .systemFont(ofSize: 10, weight: .bold)
        immutableBadge.textColor = .systemOrange
        immutableBadge.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.16)
        immutableBadge.drawsBackground = true
        immutableBadge.isHidden = true

        microStatsLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        microStatsLabel.textColor = .secondaryLabelColor
        microStatsLabel.lineBreakMode = .byTruncatingTail

        let topBar = NSStackView(views: [summaryLabel, immutableBadge, NSView()])
        topBar.orientation = .horizontal
        topBar.spacing = 8
        topBar.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 4, right: 10)
        topBar.veloAllowSplitResize()

        pillsStack.orientation = .horizontal
        pillsStack.spacing = 6
        pillsStack.edgeInsets = NSEdgeInsets(top: 2, left: 10, bottom: 4, right: 10)
        pillsScroll.documentView = pillsStack
        pillsScroll.hasHorizontalScroller = true
        pillsScroll.drawsBackground = false
        pillsScroll.isHidden = true

        ddlTextView.isEditable = false
        ddlTextView.isVerticallyResizable = true
        ddlTextView.isHorizontallyResizable = false
        ddlTextView.autoresizingMask = [.width]
        ddlTextView.textContainer?.widthTracksTextView = true
        ddlTextView.textContainerInset = NSSize(width: 8, height: 4)
        ddlTextView.font = .monospacedSystemFont(ofSize: 10.5, weight: .regular)
        ddlTextView.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 1.0)
        ddlTextView.textColor = NSColor(calibratedRed: 0.65, green: 0.85, blue: 0.98, alpha: 1.0)
        ddlScroll.documentView = ddlTextView
        ddlScroll.hasVerticalScroller = true
        ddlScroll.isHidden = true

        prevPageBtn.bezelStyle = .rounded
        prevPageBtn.controlSize = .small
        prevPageBtn.target = self
        prevPageBtn.action = #selector(prevPagePressed)
        nextPageBtn.bezelStyle = .rounded
        nextPageBtn.controlSize = .small
        nextPageBtn.target = self
        nextPageBtn.action = #selector(nextPagePressed)
        pageLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        pageLabel.textColor = .secondaryLabelColor
        microStatsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        paginationBar.setViews([prevPageBtn, pageLabel, nextPageBtn, NSView(), microStatsLabel], in: .leading)
        paginationBar.orientation = .horizontal
        paginationBar.alignment = .centerY
        paginationBar.spacing = 6
        paginationBar.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        paginationBar.veloAllowSplitResize()

        tableView.dataSource = self
        tableView.delegate = self
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.gridStyleMask = [.solidHorizontalGridLineMask, .solidVerticalGridLineMask]
        tableView.rowHeight = 20
        tableView.columnAutoresizingStyle = .noColumnAutoresizing

        tableScroll.documentView = tableView
        tableScroll.hasVerticalScroller = true
        tableScroll.hasHorizontalScroller = true

        let root = NSStackView(views: [topBar, pillsScroll, ddlScroll, paginationBar, tableScroll])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 0
        root.translatesAutoresizingMaskIntoConstraints = false
        root.veloAllowSplitResize()
        addSubview(root)

        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: topAnchor),
            root.leadingAnchor.constraint(equalTo: leadingAnchor),
            root.trailingAnchor.constraint(equalTo: trailingAnchor),
            root.bottomAnchor.constraint(equalTo: bottomAnchor),
            topBar.widthAnchor.constraint(equalTo: root.widthAnchor),
            pillsScroll.widthAnchor.constraint(equalTo: root.widthAnchor),
            ddlScroll.widthAnchor.constraint(equalTo: root.widthAnchor),
            paginationBar.widthAnchor.constraint(equalTo: root.widthAnchor),
            tableScroll.widthAnchor.constraint(equalTo: root.widthAnchor),
            pillsScroll.heightAnchor.constraint(equalToConstant: 28),
            ddlScroll.heightAnchor.constraint(equalToConstant: 44)
        ])
    }

    func clear() {
        loadGeneration &+= 1
        currentSQLiteURL = nil
        currentSQLiteTable = nil
        sqliteTables.removeAll()
        columns.removeAll()
        colTypes.removeAll()
        rows.removeAll()
        rebuildTableColumns()
        tableView.reloadData()
        summaryLabel.stringValue = ""
        microStatsLabel.stringValue = ""
        immutableBadge.isHidden = true
        pillsScroll.isHidden = true
        ddlScroll.isHidden = true
    }

    func loadCSV(url: URL, isJSONL: Bool) {
        loadGeneration &+= 1
        let gen = loadGeneration
        resetChromeForFlatTable()
        let path = url.path

        Task.detached(priority: .userInitiated) {
            var win = VeloTextWindow()
            let rc = path.withCString { velo_text_open_window($0, 0, 4 * 1024 * 1024, 10000, &win) }
            defer { velo_text_window_free(&win) }

            var parsed = VeloCsvTable()
            if rc == 0, let ptr = win.data, win.window_len > 0 {
                _ = velo_csv_parse_window(ptr, win.window_len, 2000, isJSONL, &parsed)
            }
            let result = Self.extractCSVTable(&parsed)
            let totalSize = win.file_size
            velo_csv_free(&parsed)

            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.columns = result.columns
                self.colTypes = result.types
                self.rows = result.rows
                self.rebuildTableColumns()
                self.tableView.reloadData()

                let delimDesc = isJSONL ? "JSONL" : (result.delimiter == "\t" ? "TSV" : "CSV ('\(result.delimiter)')")
                let sz = ByteCountFormatter.string(fromByteCount: Int64(totalSize), countStyle: .file)
                self.summaryLabel.stringValue = "\(delimDesc)  •  \(result.rows.count) rows (window)  •  \(result.columns.count) cols  •  \(sz)"
                self.prevPageBtn.isHidden = true
                self.nextPageBtn.isHidden = true
                self.pageLabel.stringValue = ""
                self.updateMicroStats(selectedCol: 0)
            }
        }
    }

    func loadCSV(data: Data, isJSONL: Bool) {
        loadGeneration &+= 1
        resetChromeForFlatTable()
        let slice = data.prefix(4 * 1024 * 1024)
        var parsed = VeloCsvTable()
        slice.withUnsafeBytes { raw in
            if let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) {
                _ = velo_csv_parse_window(base, slice.count, 2000, isJSONL, &parsed)
            }
        }
        let result = Self.extractCSVTable(&parsed)
        velo_csv_free(&parsed)

        self.columns = result.columns
        self.colTypes = result.types
        self.rows = result.rows
        self.rebuildTableColumns()
        self.tableView.reloadData()
        self.summaryLabel.stringValue = "\(isJSONL ? "JSONL" : "CSV")  •  \(result.rows.count) rows  •  \(result.columns.count) cols"
        self.prevPageBtn.isHidden = true
        self.nextPageBtn.isHidden = true
        self.pageLabel.stringValue = ""
        self.updateMicroStats(selectedCol: 0)
    }

    func loadParquet(url: URL) {
        loadGeneration &+= 1
        let gen = loadGeneration
        resetChromeForFlatTable()
        let path = url.path

        Task.detached(priority: .userInitiated) {
            var info = VeloParquetInfo()
            let rc = path.withCString { velo_parquet_inspect($0, &info) }
            defer { velo_parquet_free(&info) }

            let valid = (rc == 0 && info.valid)
            let numRows = info.num_rows
            let numGroups = info.num_row_groups
            let createdBy = withUnsafeBytes(of: info.created_by) { raw -> String in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
            var parsedRows: [[String]] = []
            if valid, let cols = info.columns {
                for i in 0..<info.column_count {
                    let c = cols[i]
                    let n = c.name.map { String(cString: $0) } ?? ""
                    let p = c.physical_type.map { String(cString: $0) } ?? ""
                    let l = c.logical_type.map { String(cString: $0) } ?? ""
                    let cd = c.codec.map { String(cString: $0) } ?? ""
                    parsedRows.append([n, p, l, cd])
                }
            }

            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.columns = ["Column Name", "Physical Type", "Logical Type", "Codec"]
                self.colTypes = ["string", "string", "string", "string"]
                self.rows = parsedRows
                self.rebuildTableColumns()
                self.tableView.reloadData()
                self.prevPageBtn.isHidden = true
                self.nextPageBtn.isHidden = true
                self.pageLabel.stringValue = ""
                if valid {
                    self.summaryLabel.stringValue = "Apache Parquet  •  \(numRows) rows  •  \(numGroups) row groups  •  \(parsedRows.count) cols"
                    self.microStatsLabel.stringValue = createdBy.isEmpty ? "" : "Created by: \(createdBy)"
                } else {
                    self.summaryLabel.stringValue = "Invalid or unreadable Parquet footer"
                }
            }
        }
    }

    func loadSQLite(url: URL) {
        loadGeneration &+= 1
        let gen = loadGeneration
        currentSQLiteURL = url
        currentSQLiteTable = nil
        pageOffset = 0
        sqliteTables.removeAll()

        let path = url.path
        Task.detached(priority: .userInitiated) {
            var info = VeloSqliteInfo()
            let rc = path.withCString { velo_sqlite_inspect($0, &info) }
            defer { velo_sqlite_info_free(&info) }

            let valid = (rc == 0 && info.valid)
            let immutable = info.busy_fallback_immutable
            var tables: [(name: String, type: String, ddl: String, rowCount: Int64)] = []
            if valid, let ptr = info.tables {
                for i in 0..<info.table_count {
                    let t = ptr[i]
                    let n = t.name.map { String(cString: $0) } ?? ""
                    let ty = t.type.map { String(cString: $0) } ?? "table"
                    let ddl = t.ddl.map { String(cString: $0) } ?? ""
                    tables.append((n, ty, ddl, t.row_count))
                }
            }

            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.immutableBadge.isHidden = !immutable
                self.sqliteTables = tables
                self.rebuildTablePills()
                self.prevPageBtn.isHidden = false
                self.nextPageBtn.isHidden = false
                if let first = tables.first {
                    self.selectSQLiteTable(name: first.name)
                } else {
                    self.summaryLabel.stringValue = valid ? "SQLite 3 (No user tables)" : "Unable to inspect SQLite database"
                    self.columns = []
                    self.rows = []
                    self.rebuildTableColumns()
                    self.tableView.reloadData()
                }
            }
        }
    }

    private func resetChromeForFlatTable() {
        currentSQLiteURL = nil
        currentSQLiteTable = nil
        immutableBadge.isHidden = true
        pillsScroll.isHidden = true
        ddlScroll.isHidden = true
    }

    private func rebuildTablePills() {
        for v in pillsStack.arrangedSubviews {
            pillsStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        pillsScroll.isHidden = sqliteTables.isEmpty
        for (idx, t) in sqliteTables.enumerated() {
            let countStr = t.rowCount >= 0 ? " (\(t.rowCount))" : ""
            let btn = NSButton(title: "\(t.name)\(countStr)", target: self, action: #selector(tablePillClicked(_:)))
            btn.bezelStyle = .recessed
            btn.tag = idx
            pillsStack.addArrangedSubview(btn)
        }
    }

    @objc private func tablePillClicked(_ sender: NSButton) {
        let idx = sender.tag
        guard idx >= 0, idx < sqliteTables.count else { return }
        pageOffset = 0
        selectSQLiteTable(name: sqliteTables[idx].name)
    }

    private func selectSQLiteTable(name: String) {
        guard let url = currentSQLiteURL else { return }
        currentSQLiteTable = name
        let meta = sqliteTables.first(where: { $0.name == name })
        ddlScroll.isHidden = (meta?.ddl.isEmpty ?? true)
        ddlTextView.string = meta?.ddl ?? ""

        let gen = loadGeneration
        let path = url.path
        let offset = pageOffset
        let limit = pageSize

        Task.detached(priority: .userInitiated) {
            var data = VeloSqliteTableData()
            let rc = path.withCString { cPath in
                name.withCString { cTable in
                    velo_sqlite_read_table(cPath, cTable, limit, offset, &data)
                }
            }
            defer { velo_sqlite_table_data_free(&data) }

            var cols: [String] = []
            var parsedRows: [[String]] = []
            if rc == 0 {
                if let cptr = data.col_names {
                    for c in 0..<data.col_count {
                        cols.append(cptr[c].map { String(cString: $0) } ?? "")
                    }
                }
                if let cells = data.cells, data.col_count > 0 {
                    for r in 0..<data.row_count {
                        var row: [String] = []
                        row.reserveCapacity(data.col_count)
                        for c in 0..<data.col_count {
                            row.append(cells[r * data.col_count + c].map { String(cString: $0) } ?? "")
                        }
                        parsedRows.append(row)
                    }
                }
            }

            await MainActor.run { [weak self] in
                guard let self, self.loadGeneration == gen else { return }
                self.columns = cols
                self.colTypes = Array(repeating: "sqlite", count: cols.count)
                self.rows = parsedRows
                self.rebuildTableColumns()
                self.tableView.reloadData()

                let totalStr = (meta?.rowCount ?? -1) >= 0 ? "\(meta!.rowCount)" : "?"
                self.summaryLabel.stringValue = "SQLite  •  \(name)  •  \(totalStr) total rows  •  \(cols.count) cols"
                self.pageLabel.stringValue = "Rows \(offset + 1)–\(offset + parsedRows.count)"
                self.prevPageBtn.isEnabled = offset > 0
                self.nextPageBtn.isEnabled = parsedRows.count == limit
                self.updateMicroStats(selectedCol: 0)
            }
        }
    }

    @objc private func prevPagePressed() {
        guard let t = currentSQLiteTable, pageOffset > 0 else { return }
        pageOffset = max(0, pageOffset - pageSize)
        selectSQLiteTable(name: t)
    }

    @objc private func nextPagePressed() {
        guard let t = currentSQLiteTable, rows.count == pageSize else { return }
        pageOffset += pageSize
        selectSQLiteTable(name: t)
    }

    private nonisolated static func extractCSVTable(_ table: inout VeloCsvTable) -> (columns: [String], types: [String], rows: [[String]], delimiter: Character) {
        var cols: [String] = []
        var types: [String] = []
        var outRows: [[String]] = []

        if let cptr = table.columns {
            for c in 0..<table.col_count {
                cols.append(cptr[c].map { String(cString: $0) } ?? "col_\(c)")
            }
        }
        if let tptr = table.col_types {
            for c in 0..<table.col_count {
                types.append(tptr[c].map { String(cString: $0) } ?? "string")
            }
        }
        if let cells = table.cells, table.col_count > 0 {
            outRows.reserveCapacity(table.row_count)
            for r in 0..<table.row_count {
                var row: [String] = []
                row.reserveCapacity(table.col_count)
                for c in 0..<table.col_count {
                    row.append(cells[r * table.col_count + c].map { String(cString: $0) } ?? "")
                }
                outRows.append(row)
            }
        }
        let delim = table.delimiter > 0 ? Character(UnicodeScalar(UInt8(bitPattern: table.delimiter))) : ","
        return (cols, types, outRows, delim)
    }

    private func rebuildTableColumns() {
        for col in tableView.tableColumns.reversed() {
            tableView.removeTableColumn(col)
        }
        for (idx, title) in columns.enumerated() {
            let tc = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("\(idx)"))
            let typeTag = idx < colTypes.count ? " [\(colTypes[idx])]" : ""
            tc.title = title + typeTag
            tc.width = 140
            tc.minWidth = 60
            tableView.addTableColumn(tc)
        }
    }

    private func updateMicroStats(selectedCol: Int) {
        guard selectedCol >= 0, selectedCol < columns.count, !rows.isEmpty else {
            microStatsLabel.stringValue = ""
            return
        }
        var nonEmpty = 0
        var distinct = Set<String>()
        var numMin: Double?
        var numMax: Double?

        for r in rows where selectedCol < r.count {
            let v = r[selectedCol]
            if !v.isEmpty && v != "NULL" && v != "null" {
                nonEmpty += 1
                if distinct.count < 1000 { distinct.insert(v) }
                if let d = Double(v) {
                    numMin = numMin.map { min($0, d) } ?? d
                    numMax = numMax.map { max($0, d) } ?? d
                }
            }
        }
        var stats = "Col '\(columns[selectedCol])': \(nonEmpty)/\(rows.count) non-null • \(distinct.count)\(distinct.count == 1000 ? "+" : "") unique"
        if let lo = numMin, let hi = numMax {
            stats += String(format: " • range [%.4g .. %.4g]", lo, hi)
        }
        microStatsLabel.stringValue = stats
    }

    // MARK: - NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let idStr = tableColumn?.identifier.rawValue,
              let colIdx = Int(idStr),
              row < rows.count, colIdx < rows[row].count else {
            return nil
        }
        let tf = NSTextField(labelWithString: rows[row][colIdx])
        tf.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        tf.lineBreakMode = .byTruncatingTail
        return tf
    }

    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        if let idx = Int(tableColumn.identifier.rawValue) {
            updateMicroStats(selectedCol: idx)
        }
    }
}
