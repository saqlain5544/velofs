import AppKit
import Foundation
import VeloCoreSwift

@MainActor
public final class MillerColumnsViewController: NSViewController {
    public var onSelectionChanged: (([BrowserFileItem]) -> Void)?
    public var onActivateItem: ((BrowserFileItem) -> Void)?
    public var onDirectoryChanged: ((URL) -> Void)?

    private let scrollView = NSScrollView()
    private let columnsStack = NSStackView()
    private var columns: [MillerSingleColumnView] = []
    private var rootURL: URL = FileManager.default.homeDirectoryForCurrentUser
    private var showHidden: Bool = false
    private var sortColumn: VeloSortColumn = .name
    private var sortAscending: Bool = true
    private var density: RowDensity = .default

    public init() {
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 500))
        self.view = root
        setupUI(in: root)
    }

    private func setupUI(in root: NSView) {
        columnsStack.orientation = .horizontal
        columnsStack.alignment = .top
        columnsStack.spacing = 0
        columnsStack.translatesAutoresizingMaskIntoConstraints = false

        let docView = NSView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(columnsStack)

        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = false
        scrollView.drawsBackground = false
        scrollView.documentView = docView
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scrollView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            columnsStack.topAnchor.constraint(equalTo: docView.topAnchor),
            columnsStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor),
            columnsStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor),
            columnsStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor),
            docView.heightAnchor.constraint(equalTo: scrollView.heightAnchor)
        ])
    }

    public func setRootItems(
        _ items: [BrowserFileItem],
        directory: URL,
        sortColumn: VeloSortColumn,
        sortAscending: Bool,
        showHidden: Bool,
        density: RowDensity
    ) {
        self.rootURL = directory
        self.sortColumn = sortColumn
        self.sortAscending = sortAscending
        self.showHidden = showHidden
        self.density = density

        clearColumnsFrom(index: 0)
        appendColumn(directory: directory, initialItems: items)
    }

    public func applyDensity(_ density: RowDensity) {
        self.density = density
        for col in columns {
            col.applyDensity(density)
        }
    }

    public func selectedItems() -> [BrowserFileItem] {
        for col in columns.reversed() {
            let sel = col.selectedItems()
            if !sel.isEmpty { return sel }
        }
        return []
    }

    private func clearColumnsFrom(index: Int) {
        while columns.count > index {
            let col = columns.removeLast()
            columnsStack.removeArrangedSubview(col)
            col.removeFromSuperview()
        }
    }

    private func appendColumn(directory: URL, initialItems: [BrowserFileItem]?) {
        let colIndex = columns.count
        let col = MillerSingleColumnView(
            directory: directory,
            density: density,
            sortColumn: sortColumn,
            sortAscending: sortAscending,
            showHidden: showHidden
        )
        col.onSelectItems = { [weak self] selected in
            guard let self else { return }
            self.onSelectionChanged?(selected)
            if selected.count == 1, let item = selected.first, item.isDirectory && !item.isAppBundle {
                self.clearColumnsFrom(index: colIndex + 1)
                self.appendColumn(directory: item.url, initialItems: nil)
            } else {
                self.clearColumnsFrom(index: colIndex + 1)
            }
        }
        col.onDoubleClickItem = { [weak self] item in
            self?.onActivateItem?(item)
        }

        columns.append(col)
        columnsStack.addArrangedSubview(col)
        col.heightAnchor.constraint(equalTo: columnsStack.heightAnchor).isActive = true

        if let initialItems {
            col.setItems(initialItems)
        } else {
            col.loadDirectory()
        }

        // Scroll rightmost column into view
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scrollView.documentView?.scrollToVisible(col.frame)
        }
    }
}

@MainActor
private final class MillerSingleColumnView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    var onSelectItems: (([BrowserFileItem]) -> Void)?
    var onDoubleClickItem: ((BrowserFileItem) -> Void)?

    private let directory: URL
    private var density: RowDensity
    private let sortColumn: VeloSortColumn
    private let sortAscending: Bool
    private let showHidden: Bool

    private var allItems: [BrowserFileItem] = []
    private var filteredItems: [BrowserFileItem] = []

    private let titleLabel = NSTextField(labelWithString: "")
    private let rollupLabel = NSTextField(labelWithString: "")
    private let filterField = NSSearchField()
    private let tableView = NSTableView()
    private let rightBorder = NSBox()

    init(directory: URL, density: RowDensity, sortColumn: VeloSortColumn, sortAscending: Bool, showHidden: Bool) {
        self.directory = directory
        self.density = density
        self.sortColumn = sortColumn
        self.sortAscending = sortAscending
        self.showHidden = showHidden
        super.init(frame: .zero)
        setupUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        wantsLayer = true
        widthAnchor.constraint(equalToConstant: 245).isActive = true

        titleLabel.stringValue = directory.lastPathComponent.isEmpty ? directory.path : directory.lastPathComponent
        titleLabel.font = VeloThemePalette.uiSmallBold
        titleLabel.lineBreakMode = .byTruncatingMiddle

        rollupLabel.stringValue = "Calculating..."
        rollupLabel.font = VeloThemePalette.monoDigitSmall
        rollupLabel.textColor = .secondaryLabelColor
        rollupLabel.alignment = .right
        rollupLabel.setContentHuggingPriority(.required, for: .horizontal)

        let headerRow = NSStackView(views: [titleLabel, NSView(), rollupLabel])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 4

        filterField.placeholderString = "Filter column..."
        filterField.font = VeloThemePalette.uiSmall
        filterField.controlSize = .small
        filterField.delegate = self

        let headerBox = NSStackView(views: [headerRow, filterField])
        headerBox.orientation = .vertical
        headerBox.alignment = .leading
        headerBox.spacing = 4
        headerBox.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        headerBox.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("millerItem"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.allowsMultipleSelection = true
        tableView.rowHeight = density.rowHeight
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(doubleClicked)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.documentView = tableView
        scroll.translatesAutoresizingMaskIntoConstraints = false

        rightBorder.boxType = .separator
        rightBorder.translatesAutoresizingMaskIntoConstraints = false

        addSubview(headerBox)
        addSubview(scroll)
        addSubview(rightBorder)

        NSLayoutConstraint.activate([
            headerBox.topAnchor.constraint(equalTo: topAnchor),
            headerBox.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerBox.trailingAnchor.constraint(equalTo: rightBorder.leadingAnchor),
            headerRow.widthAnchor.constraint(equalTo: headerBox.widthAnchor, constant: -16),
            filterField.widthAnchor.constraint(equalTo: headerBox.widthAnchor, constant: -16),

            scroll.topAnchor.constraint(equalTo: headerBox.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: rightBorder.leadingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),

            rightBorder.topAnchor.constraint(equalTo: topAnchor),
            rightBorder.trailingAnchor.constraint(equalTo: trailingAnchor),
            rightBorder.bottomAnchor.constraint(equalTo: bottomAnchor),
            rightBorder.widthAnchor.constraint(equalToConstant: 1)
        ])
    }

    func applyDensity(_ density: RowDensity) {
        self.density = density
        tableView.rowHeight = density.rowHeight
        tableView.reloadData()
    }

    func setItems(_ items: [BrowserFileItem]) {
        self.allItems = BrowserFormatting.sort(items, by: sortColumn, ascending: sortAscending)
        let totalPhysical = allItems.reduce(UInt64(0)) { $0 &+ $1.physicalBytes }
        rollupLabel.stringValue = "\(allItems.count) · \(BrowserFormatting.formatBytes(totalPhysical))"
        applyFilter()
    }

    func loadDirectory() {
        let dirURL = directory
        let hidden = showHidden
        Task.detached(priority: .userInitiated) { [weak self] in
            let listing = try? VeloVFS.listDirBulk(path: dirURL.path, includeHidden: hidden)
            let items = (listing?.entries ?? []).map { BrowserFileItem(dirEntry: $0, parentURL: dirURL) }
            await MainActor.run { [weak self] in
                self?.setItems(items)
            }
        }
    }

    func selectedItems() -> [BrowserFileItem] {
        tableView.selectedRowIndexes.compactMap { row in
            row < filteredItems.count ? filteredItems[row] : nil
        }
    }

    private func applyFilter() {
        let q = filterField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            filteredItems = allItems
        } else {
            var ranked: [(BrowserFileItem, Int32)] = []
            for item in allItems {
                let (score, pos) = VeloVFS.fuzzyScore(candidate: item.name, pattern: q, caseSensitive: false, isBasename: true)
                if score > 0 {
                    let highlighted = BrowserFileItem(
                        url: item.url,
                        name: item.name,
                        nodeID: item.nodeID,
                        isDirectory: item.isDirectory,
                        isSymlink: item.isSymlink,
                        isHidden: item.isHidden,
                        isDataless: item.isDataless,
                        isAppBundle: item.isAppBundle,
                        isExecutable: item.isExecutable,
                        isClone: item.isClone,
                        logicalBytes: item.logicalBytes,
                        physicalBytes: item.physicalBytes,
                        mtimeSec: item.mtimeSec,
                        birthtimeSec: item.birthtimeSec,
                        lastUsedSec: item.lastUsedSec,
                        mode: item.mode,
                        uid: item.uid,
                        gid: item.gid,
                        gitStatus: item.gitStatus,
                        finderTags: item.finderTags,
                        kindDescription: item.kindDescription,
                        ext: item.ext,
                        matchPositions: pos
                    )
                    ranked.append((highlighted, score))
                }
            }
            ranked.sort { $0.1 > $1.1 }
            filteredItems = ranked.map(\.0)
        }
        tableView.reloadData()
    }

    func controlTextDidChange(_ obj: Notification) {
        applyFilter()
    }

    @objc private func doubleClicked() {
        let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
        guard row >= 0 && row < filteredItems.count else { return }
        onDoubleClickItem?(filteredItems[row])
    }

    // MARK: - NSTableView

    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredItems.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < filteredItems.count else { return nil }
        let item = filteredItems[row]
        let palette = VeloThemeManager.shared.palette

        let icon = NSImageView()
        icon.image = NSWorkspace.shared.icon(forFile: item.url.path)
        icon.imageScaling = .scaleProportionallyDown
        icon.widthAnchor.constraint(equalToConstant: 15).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 15).isActive = true

        let nameLbl = NSTextField(labelWithString: "")
        nameLbl.lineBreakMode = .byTruncatingMiddle
        nameLbl.attributedStringValue = BrowserFormatting.highlightedName(
            item.name,
            matchPositions: item.matchPositions,
            baseColor: item.isHidden ? palette.secondaryForeground : palette.foreground,
            accentColor: palette.accent,
            font: item.isDirectory ? VeloThemePalette.uiSemibold : VeloThemePalette.uiFont
        )

        let trailing = NSTextField(labelWithString: item.isDirectory && !item.isAppBundle ? "›" : BrowserFormatting.formatBytes(item.logicalBytes))
        trailing.font = VeloThemePalette.monoDigitSmall
        trailing.textColor = palette.secondaryForeground
        trailing.alignment = .right
        trailing.setContentHuggingPriority(.required, for: .horizontal)

        let rowStack = NSStackView(views: [icon, nameLbl, NSView(), trailing])
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = 5
        rowStack.edgeInsets = NSEdgeInsets(top: 1, left: 6, bottom: 1, right: 6)
        return rowStack
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        onSelectItems?(selectedItems())
    }
}
