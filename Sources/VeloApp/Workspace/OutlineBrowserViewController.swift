import AppKit
import CVeloCore
import Foundation
import VeloCoreSwift

@MainActor
public final class OutlineBrowserViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate {

    @MainActor
    private final class TreeNode: NSObject {
        var item: BrowserFileItem
        var children: [TreeNode]?
        var isLoading: Bool = false

        init(item: BrowserFileItem, children: [TreeNode]? = nil) {
            self.item = item
            self.children = children
        }
    }

    public var onSelectionChanged: (([BrowserFileItem]) -> Void)?
    public var onActivateItem: ((BrowserFileItem) -> Void)?
    public var onSortChanged: ((VeloSortColumn, Bool) -> Void)?
    public var onVisibleColumnsChanged: (([VeloSortColumn]) -> Void)?
    public var onRequestRename: ((URL, String) -> Void)?
    public var onRequestAction: ((String, [BrowserFileItem]) -> Void)?
    public var onRequestClearSearch: (() -> Void)?

    private let outlineView = NSOutlineView()
    private let scrollView = NSScrollView()
    private let searchOverlayView = NSView()
    private let overlaySpinner = NSProgressIndicator()
    private let overlayIcon = NSImageView()
    private let overlayTitle = NSTextField(labelWithString: "")
    private let overlayDetail = NSTextField(wrappingLabelWithString: "")
    private let overlayClearButton = NSButton(title: "Clear Search", target: nil, action: nil)
    private var overlaySearchActive: Bool = false
    private var overlayIsSearching: Bool = false
    private var overlayQuery: String = ""
    private var overlayRootName: String = ""
    private var rootNodes: [TreeNode] = []
    private var flatItemsByPath: [String: TreeNode] = [:]
    private var currentDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    private var sortColumn: VeloSortColumn = .name
    private var sortAscending: Bool = true
    private var visibleColumns: [VeloSortColumn] = VeloSortColumn.defaultVisibleColumns
    private var showHidden: Bool = false
    private var rowDensity: RowDensity = .default
    private var isFuzzyFlatList: Bool = false
    private var editingNode: TreeNode?

    public init() {
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
        self.view = root
        setupOutlineView(in: root)
    }

    private func setupOutlineView(in root: NSView) {
        outlineView.allowsMultipleSelection = true
        outlineView.allowsColumnReordering = true
        outlineView.allowsColumnResizing = true
        outlineView.usesAlternatingRowBackgroundColors = true
        outlineView.rowHeight = rowDensity.rowHeight
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.target = self
        outlineView.doubleAction = #selector(doubleClicked)
        outlineView.menu = buildContextMenu()

        for colKind in VeloSortColumn.allCases {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(colKind.rawValue))
            col.title = colKind.title
            col.width = defaultWidth(for: colKind)
            col.minWidth = colKind == .name ? 180 : 48
            col.sortDescriptorPrototype = NSSortDescriptor(key: colKind.rawValue, ascending: true)
            col.isHidden = !visibleColumns.contains(colKind)
            outlineView.addTableColumn(col)
            if colKind == .name {
                outlineView.outlineTableColumn = col
            }
        }

        if let header = outlineView.headerView {
            header.menu = buildHeaderMenu()
        }

        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.documentView = outlineView
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scrollView)

        setupSearchOverlay(in: root)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
    }

    private func setupSearchOverlay(in root: NSView) {
        searchOverlayView.wantsLayer = true
        searchOverlayView.isHidden = true
        searchOverlayView.translatesAutoresizingMaskIntoConstraints = false

        overlaySpinner.style = .spinning
        overlaySpinner.controlSize = .regular
        overlaySpinner.isDisplayedWhenStopped = false

        overlayIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search")
        overlayIcon.contentTintColor = .secondaryLabelColor
        overlayIcon.imageScaling = .scaleProportionallyDown
        overlayIcon.widthAnchor.constraint(equalToConstant: 28).isActive = true
        overlayIcon.heightAnchor.constraint(equalToConstant: 28).isActive = true
        overlayIcon.isHidden = true

        overlayTitle.font = .systemFont(ofSize: 14, weight: .semibold)
        overlayTitle.alignment = .center
        overlayTitle.textColor = .labelColor

        overlayDetail.font = VeloThemePalette.monoSmall
        overlayDetail.alignment = .center
        overlayDetail.textColor = .secondaryLabelColor
        overlayDetail.maximumNumberOfLines = 3

        overlayClearButton.bezelStyle = .rounded
        overlayClearButton.controlSize = .small
        overlayClearButton.target = self
        overlayClearButton.action = #selector(overlayClearPressed)
        overlayClearButton.isHidden = true

        let stack = NSStackView(views: [overlaySpinner, overlayIcon, overlayTitle, overlayDetail, overlayClearButton])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.veloAllowSplitResize()

        searchOverlayView.addSubview(stack)
        root.addSubview(searchOverlayView)

        NSLayoutConstraint.activate([
            searchOverlayView.topAnchor.constraint(equalTo: root.topAnchor, constant: 28),
            searchOverlayView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            searchOverlayView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            searchOverlayView.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            stack.centerXAnchor.constraint(equalTo: searchOverlayView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: searchOverlayView.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: searchOverlayView.widthAnchor, constant: -48)
        ])
    }

    @objc private func overlayClearPressed() {
        onRequestClearSearch?()
    }

    public func setSearchOverlayState(isActive: Bool, isSearching: Bool, query: String, rootName: String) {
        overlaySearchActive = isActive
        overlayIsSearching = isSearching
        overlayQuery = query
        overlayRootName = rootName
        updateSearchOverlayVisibility()
    }

    private func updateSearchOverlayVisibility() {
        guard overlaySearchActive && rootNodes.isEmpty else {
            overlaySpinner.stopAnimation(nil)
            searchOverlayView.isHidden = true
            return
        }
        searchOverlayView.isHidden = false
        if overlayIsSearching {
            overlayIcon.isHidden = true
            overlayClearButton.isHidden = true
            overlaySpinner.isHidden = false
            overlaySpinner.startAnimation(nil)
            overlayTitle.stringValue = "Searching recursively in \(overlayRootName)…"
            overlayDetail.stringValue = overlayQuery
        } else {
            overlaySpinner.stopAnimation(nil)
            overlaySpinner.isHidden = true
            overlayIcon.isHidden = false
            overlayClearButton.isHidden = false
            overlayTitle.stringValue = "No matching files or folders"
            overlayDetail.stringValue = "Nothing under \(overlayRootName) matched \"\(overlayQuery)\"."
        }
    }

    private func defaultWidth(for col: VeloSortColumn) -> CGFloat {
        switch col {
        case .name: return 280
        case .git: return 46
        case .size: return 92
        case .modified: return 134
        case .lastUsed: return 134
        case .kind: return 120
        case .permissions: return 96
        case .owner: return 74
        case .tags: return 100
        case .ext: return 68
        }
    }

    // MARK: - Public Interface

    public func setItems(
        _ items: [BrowserFileItem],
        directory: URL,
        sortColumn: VeloSortColumn,
        sortAscending: Bool,
        visibleColumns: [VeloSortColumn],
        showHidden: Bool,
        density: RowDensity,
        isFuzzyFlatList: Bool
    ) {
        let dirChanged = (self.currentDirectory.path != directory.path)
        let prevSelectedPaths = selectedItems().map(\.url.path)
        let prevFirstMatchLine = selectedItems().first?.contentMatchLine
        self.currentDirectory = directory
        self.sortColumn = sortColumn
        self.sortAscending = sortAscending
        self.visibleColumns = visibleColumns
        self.showHidden = showHidden
        self.rowDensity = density
        self.isFuzzyFlatList = isFuzzyFlatList

        outlineView.rowHeight = density.rowHeight
        applyVisibleColumns(visibleColumns)

        let ordered = isFuzzyFlatList ? items : BrowserFormatting.sort(items, by: sortColumn, ascending: sortAscending)
        self.rootNodes = ordered.map { TreeNode(item: $0) }
        self.flatItemsByPath = Dictionary(rootNodes.map { ($0.item.url.path, $0) }, uniquingKeysWith: { first, _ in first })
        outlineView.reloadData()

        if !rootNodes.isEmpty {
            if !dirChanged, let prevPath = prevSelectedPaths.first,
               let matchRow = rootNodes.firstIndex(where: { $0.item.url.path == prevPath }) {
                outlineView.selectRowIndexes(IndexSet(integer: matchRow), byExtendingSelection: false)
            } else {
                outlineView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
                outlineView.scrollRowToVisible(0)
            }
        }

        updateSearchOverlayVisibility()

        let newSel = selectedItems()
        let newSelectedPaths = newSel.map(\.url.path)
        let newFirstMatchLine = newSel.first?.contentMatchLine
        // Avoid re-triggering Preview + Inspector + BLAKE3 hashing on streaming crawl ticks when selection is unchanged
        if dirChanged || newSelectedPaths != prevSelectedPaths || newFirstMatchLine != prevFirstMatchLine {
            emitSelection()
        }
    }

    public func applyDensity(_ density: RowDensity) {
        self.rowDensity = density
        outlineView.rowHeight = density.rowHeight
        outlineView.reloadData()
    }

    public func applyVisibleColumns(_ cols: [VeloSortColumn]) {
        self.visibleColumns = cols
        for tableCol in outlineView.tableColumns {
            if let kind = VeloSortColumn(rawValue: tableCol.identifier.rawValue) {
                tableCol.isHidden = (kind != .name) && !cols.contains(kind)
            }
        }
    }

    public func selectedItems() -> [BrowserFileItem] {
        outlineView.selectedRowIndexes.compactMap { row in
            (outlineView.item(atRow: row) as? TreeNode)?.item
        }
    }

    public func focusedItem() -> BrowserFileItem? {
        let row = outlineView.selectedRow
        guard row >= 0 else { return nil }
        return (outlineView.item(atRow: row) as? TreeNode)?.item
    }

    // MARK: - Keyboard / Vim Navigation Helpers

    public func moveSelection(delta: Int, extendSelection: Bool = false) {
        let total = outlineView.numberOfRows
        guard total > 0 else { return }
        let cur = outlineView.selectedRow >= 0 ? outlineView.selectedRow : 0
        let next = max(0, min(total - 1, cur + delta))
        outlineView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: extendSelection)
        outlineView.scrollRowToVisible(next)
        emitSelection()
    }

    public func moveToTop(extendSelection: Bool = false) {
        guard outlineView.numberOfRows > 0 else { return }
        outlineView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: extendSelection)
        outlineView.scrollRowToVisible(0)
        emitSelection()
    }

    public func moveToBottom(extendSelection: Bool = false) {
        let total = outlineView.numberOfRows
        guard total > 0 else { return }
        outlineView.selectRowIndexes(IndexSet(integer: total - 1), byExtendingSelection: extendSelection)
        outlineView.scrollRowToVisible(total - 1)
        emitSelection()
    }

    public func toggleSelectCurrentAndAdvance() {
        let total = outlineView.numberOfRows
        guard total > 0 else { return }
        let cur = outlineView.selectedRow >= 0 ? outlineView.selectedRow : 0
        var set = outlineView.selectedRowIndexes
        if set.contains(cur) { set.remove(cur) } else { set.insert(cur) }
        outlineView.selectRowIndexes(set, byExtendingSelection: false)
        let next = min(total - 1, cur + 1)
        outlineView.scrollRowToVisible(next)
        emitSelection()
    }

    public func selectAllItems() {
        outlineView.selectAll(nil)
        emitSelection()
    }

    public func clearSelection() {
        outlineView.deselectAll(nil)
        emitSelection()
    }

    public func beginInlineRename() {
        let row = outlineView.selectedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? TreeNode else { return }
        guard let nameColIdx = outlineView.column(withIdentifier: NSUserInterfaceItemIdentifier(VeloSortColumn.name.rawValue)) as Int?,
              nameColIdx >= 0,
              let cell = outlineView.view(atColumn: nameColIdx, row: row, makeIfNecessary: false) as? OutlineNameCell else {
            return
        }
        editingNode = node
        cell.beginEditing(delegate: self)
    }

    // MARK: - NSTextFieldDelegate (Inline Rename)

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if let field = control as? NSTextField {
                field.isEditable = false
                field.stringValue = editingNode?.item.name ?? field.stringValue
            }
            editingNode = nil
            view.window?.makeFirstResponder(outlineView)
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            commitInlineRename(control as? NSTextField)
            return true
        }
        return false
    }

    public func controlTextDidEndEditing(_ obj: Notification) {
        commitInlineRename(obj.object as? NSTextField)
    }

    private func commitInlineRename(_ field: NSTextField?) {
        guard let field, let node = editingNode else { return }
        let newName = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        field.isEditable = false
        editingNode = nil
        view.window?.makeFirstResponder(outlineView)

        if !newName.isEmpty && newName != node.item.name {
            onRequestRename?(node.item.url, newName)
        } else {
            field.stringValue = node.item.name
        }
    }

    // MARK: - NSOutlineViewDataSource

    public func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil { return rootNodes.count }
        guard let node = item as? TreeNode else { return 0 }
        return node.children?.count ?? 0
    }

    public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard !isFuzzyFlatList, let node = item as? TreeNode else { return false }
        return node.item.isDirectory && !node.item.isAppBundle
    }

    public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil { return rootNodes[index] }
        let node = item as! TreeNode
        return node.children![index]
    }

    public func outlineView(_ outlineView: NSOutlineView, shouldExpandItem item: Any) -> Bool {
        guard let node = item as? TreeNode else { return false }
        if node.children == nil && !node.isLoading {
            loadChildren(for: node)
        }
        return true
    }

    public func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let first = outlineView.sortDescriptors.first,
              let key = first.key,
              let col = VeloSortColumn(rawValue: key) else { return }
        self.sortColumn = col
        self.sortAscending = first.ascending
        onSortChanged?(col, first.ascending)

        if !isFuzzyFlatList {
            let items = rootNodes.map(\.item)
            let sorted = BrowserFormatting.sort(items, by: col, ascending: first.ascending)
            self.rootNodes = sorted.map { flatItemsByPath[$0.url.path] ?? TreeNode(item: $0) }
            outlineView.reloadData()
        }
    }

    private func loadChildren(for node: TreeNode) {
        node.isLoading = true
        let dirURL = node.item.url
        let incHidden = showHidden
        let sCol = sortColumn
        let sAsc = sortAscending

        VeloBackgroundQueues.vfsIO.async { [weak self] in
            let listing = try? VeloVFS.listDirBulk(path: dirURL.path, includeHidden: incHidden)
            let items = (listing?.entries ?? []).map {
                BrowserFileItem(dirEntry: $0, parentURL: dirURL)
            }
            let sorted = BrowserFormatting.sort(items, by: sCol, ascending: sAsc)

            Task { @MainActor [weak self] in
                guard let self else { return }
                node.isLoading = false
                node.children = sorted.map { TreeNode(item: $0) }
                self.outlineView.reloadItem(node, reloadChildren: true)
            }
        }
    }

    // MARK: - NSOutlineViewDelegate

    public func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? TreeNode,
              let colID = tableColumn?.identifier.rawValue,
              let colKind = VeloSortColumn(rawValue: colID) else {
            return nil
        }

        let entry = node.item
        let palette = VeloThemeManager.shared.palette

        if colKind == .name {
            let id = NSUserInterfaceItemIdentifier("NameCell")
            let cell = (outlineView.makeView(withIdentifier: id, owner: nil) as? OutlineNameCell) ?? OutlineNameCell(identifier: id)
            cell.configure(item: entry, palette: palette)
            return cell
        }

        let id = NSUserInterfaceItemIdentifier("CenterTextCell")
        let cell = (outlineView.makeView(withIdentifier: id, owner: nil) as? OutlineCenterTextCell) ?? OutlineCenterTextCell(identifier: id)
        let label = cell.label

        switch colKind {
        case .git:
            let (txt, col) = BrowserFormatting.gitBadge(entry.gitStatus)
            label.stringValue = txt
            label.textColor = col
            label.alignment = .center
            label.font = VeloThemePalette.monoDigitSmall
        case .size:
            label.stringValue = entry.isDirectory && !entry.isAppBundle ? "—" : BrowserFormatting.formatBytes(entry.logicalBytes)
            label.textColor = palette.secondaryForeground
            label.alignment = .right
            label.font = VeloThemePalette.monoDigitSmall
        case .modified:
            label.stringValue = BrowserFormatting.formatDate(entry.mtimeSec)
            label.textColor = palette.secondaryForeground
            label.alignment = .left
            label.font = VeloThemePalette.monoDigitSmall
        case .lastUsed:
            label.stringValue = BrowserFormatting.formatDate(entry.lastUsedSec ?? entry.mtimeSec)
            label.textColor = palette.secondaryForeground
            label.alignment = .left
            label.font = VeloThemePalette.monoDigitSmall
        case .kind:
            label.stringValue = entry.kindDescription
            label.textColor = palette.secondaryForeground
            label.alignment = .left
            label.font = VeloThemePalette.uiSmall
        case .permissions:
            label.stringValue = BrowserFormatting.formatPermissions(entry.mode, isDir: entry.isDirectory, isSymlink: entry.isSymlink)
            label.textColor = palette.secondaryForeground
            label.alignment = .left
            label.font = VeloThemePalette.monoSmall
        case .owner:
            label.stringValue = "\(entry.uid):\(entry.gid)"
            label.textColor = palette.secondaryForeground
            label.alignment = .left
            label.font = VeloThemePalette.monoDigitSmall
        case .tags:
            label.stringValue = entry.finderTags.joined(separator: ", ")
            label.textColor = palette.secondaryForeground
            label.alignment = .left
            label.font = VeloThemePalette.uiSmall
        case .ext:
            label.stringValue = entry.ext
            label.textColor = palette.secondaryForeground
            label.alignment = .left
            label.font = VeloThemePalette.monoSmall
        case .name:
            break
        }
        return cell
    }

    public func outlineViewSelectionDidChange(_ notification: Notification) {
        emitSelection()
    }

    private func emitSelection() {
        onSelectionChanged?(selectedItems())
    }

    // MARK: - Menus & Actions

    @objc private func doubleClicked() {
        let row = outlineView.clickedRow >= 0 ? outlineView.clickedRow : outlineView.selectedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? TreeNode else { return }
        onActivateItem?(node.item)
    }

    private func buildHeaderMenu() -> NSMenu {
        let menu = NSMenu(title: "Columns")
        for col in VeloSortColumn.allCases where col != .name {
            let item = NSMenuItem(title: col.title, action: #selector(toggleColumnFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = col.rawValue
            item.state = visibleColumns.contains(col) ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    @objc private func toggleColumnFromMenu(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let col = VeloSortColumn(rawValue: raw) else { return }
        if visibleColumns.contains(col) {
            visibleColumns.removeAll { $0 == col }
        } else {
            visibleColumns.append(col)
        }
        sender.state = visibleColumns.contains(col) ? .on : .off
        applyVisibleColumns(visibleColumns)
        onVisibleColumnsChanged?(visibleColumns)
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu(title: "Actions")
        let entries: [(String, String)] = [
            ("Open", "file.open"),
            ("Rename", "file.rename"),
            ("Batch Rename...", "file.batchRename"),
            ("-", ""),
            ("Copy / Yank", "file.copy"),
            ("Cut", "file.cut"),
            ("Paste (APFS Clone)", "file.pasteClone"),
            ("-", ""),
            ("Copy Full Path", "forensics.copyPath"),
            ("Copy BLAKE3 Hash", "forensics.copyBlake3"),
            ("Open Containing Folder", "nav.revealParent"),
            ("Reveal in Finder", "forensics.revealInFinder"),
            ("-", ""),
            ("Move to Trash", "file.trash")
        ]
        for (title, actionID) in entries {
            if title == "-" {
                menu.addItem(.separator())
            } else {
                let item = NSMenuItem(title: title, action: #selector(contextAction(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = actionID
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc private func contextAction(_ sender: NSMenuItem) {
        guard let actionID = sender.representedObject as? String else { return }
        var targets = selectedItems()
        if targets.isEmpty, outlineView.clickedRow >= 0,
           let node = outlineView.item(atRow: outlineView.clickedRow) as? TreeNode {
            targets = [node.item]
        }
        onRequestAction?(actionID, targets)
    }
}

@MainActor
private final class OutlineCenterTextCell: NSTableCellView {
    let label = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

@MainActor
private final class OutlineNameCell: NSTableCellView {
    private let iconView = NSImageView()
    private let nameField = NSTextField(labelWithString: "")
    private let subpathLabel = NSTextField(labelWithString: "")
    private let badgeLabel = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        iconView.imageScaling = .scaleProportionallyDown
        iconView.widthAnchor.constraint(equalToConstant: 16).isActive = true
        iconView.heightAnchor.constraint(equalToConstant: 16).isActive = true

        nameField.lineBreakMode = .byTruncatingMiddle
        nameField.font = VeloThemePalette.uiFont
        nameField.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        subpathLabel.font = VeloThemePalette.monoSmall
        subpathLabel.textColor = .tertiaryLabelColor
        subpathLabel.lineBreakMode = .byTruncatingMiddle
        subpathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subpathLabel.isHidden = true

        badgeLabel.font = VeloThemePalette.monoSmall
        badgeLabel.textColor = .tertiaryLabelColor
        badgeLabel.setContentHuggingPriority(.required, for: .horizontal)

        let stack = NSStackView(views: [iconView, nameField, subpathLabel, NSView(), badgeLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 0, right: 4)
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.veloAllowSplitResize()
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private static var iconCache: [String: NSImage] = [:]

    private static func cachedIcon(for item: BrowserFileItem) -> NSImage {
        if item.isAppBundle {
            return NSWorkspace.shared.icon(forFile: item.url.path)
        }
        let key = item.isDirectory ? "__dir__" : "ext:\(item.ext.lowercased())"
        if let cached = iconCache[key] {
            return cached
        }
        let img = NSWorkspace.shared.icon(forFile: item.url.path)
        if iconCache.count < 256 {
            iconCache[key] = img
        }
        return img
    }

    func configure(item: BrowserFileItem, palette: VeloThemePalette) {
        iconView.image = Self.cachedIcon(for: item)
        nameField.isEditable = false
        nameField.isBordered = false
        nameField.drawsBackground = false

        let baseColor = item.isHidden ? palette.secondaryForeground : palette.foreground
        if item.matchPositions.isEmpty {
            nameField.stringValue = item.name
            nameField.textColor = baseColor
            nameField.font = item.isDirectory ? VeloThemePalette.uiSemibold : VeloThemePalette.uiFont
        } else {
            nameField.attributedStringValue = BrowserFormatting.highlightedName(
                item.name,
                matchPositions: item.matchPositions,
                baseColor: baseColor,
                accentColor: palette.accent,
                font: VeloThemePalette.uiFont
            )
        }

        if let line = item.contentMatchLine, let preview = item.contentMatchPreview {
            let trimmedPrev = preview.trimmingCharacters(in: .whitespacesAndNewlines)
            let relPart = item.relativeSubpath.map { "\($0)  •  " } ?? ""
            subpathLabel.stringValue = "\(relPart)L\(line): \(trimmedPrev)"
            subpathLabel.textColor = .systemTeal
            subpathLabel.isHidden = false
        } else if let rel = item.relativeSubpath, !rel.isEmpty {
            subpathLabel.stringValue = rel
            subpathLabel.textColor = .tertiaryLabelColor
            subpathLabel.isHidden = false
        } else {
            subpathLabel.stringValue = ""
            subpathLabel.isHidden = true
        }

        if item.isDataless {
            badgeLabel.stringValue = "☁"
        } else if item.isSymlink {
            badgeLabel.stringValue = "↗"
        } else if item.isClone {
            badgeLabel.stringValue = "CoW"
        } else {
            badgeLabel.stringValue = ""
        }
    }

    func beginEditing(delegate: NSTextFieldDelegate) {
        nameField.isEditable = true
        nameField.isSelectable = true
        nameField.delegate = delegate
        window?.makeFirstResponder(nameField)
        // Select stem before extension if file
        let name = nameField.stringValue
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            let stemLen = name.distance(from: name.startIndex, to: dot)
            nameField.currentEditor()?.selectedRange = NSRange(location: 0, length: stemLen)
        } else {
            nameField.selectText(nil)
        }
    }
}
