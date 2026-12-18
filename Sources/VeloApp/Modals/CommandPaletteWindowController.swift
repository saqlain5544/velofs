import AppKit
import Foundation
import VeloCoreSwift

@MainActor
public final class CommandPaletteWindowController: NSWindowController, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    public var onExecuteCommand: ((VeloCommand) -> Void)?

    private let searchField = NSTextField()
    private let tableView = NSTableView()
    private let countLabel = NSTextField(labelWithString: "")
    private var rankedCommands: [RankedVeloCommand] = []

    public init() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.standardWindowButton(.closeButton)?.isHidden = true
        panel.standardWindowButton(.miniaturizeButton)?.isHidden = true
        panel.standardWindowButton(.zoomButton)?.isHidden = true
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        super.init(window: panel)
        setupUI(in: panel)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI(in panel: NSPanel) {
        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 10
        effect.layer?.masksToBounds = true
        panel.contentView = effect

        searchField.placeholderString = "Type a command, action, or preset..."
        searchField.font = .systemFont(ofSize: 16, weight: .regular)
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false

        countLabel.font = VeloThemePalette.monoDigitSmall
        countLabel.textColor = .secondaryLabelColor
        countLabel.alignment = .right
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        let topRow = NSStackView(views: [searchField, countLabel])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 8
        topRow.edgeInsets = NSEdgeInsets(top: 12, left: 16, bottom: 10, right: 16)
        topRow.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("cmd"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.rowHeight = 42
        tableView.backgroundColor = .clear
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(rowDoubleClicked)

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.documentView = tableView
        scroll.translatesAutoresizingMaskIntoConstraints = false

        effect.addSubview(topRow)
        effect.addSubview(divider)
        effect.addSubview(scroll)

        NSLayoutConstraint.activate([
            topRow.topAnchor.constraint(equalTo: effect.topAnchor),
            topRow.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            topRow.trailingAnchor.constraint(equalTo: effect.trailingAnchor),

            divider.topAnchor.constraint(equalTo: topRow.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: effect.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: divider.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: effect.bottomAnchor)
        ])
    }

    public func present(relativeTo parentWindow: NSWindow?) {
        CommandRegistry.shared.syncCustomActions(from: VeloConfigManager.shared.config)
        searchField.stringValue = ""
        refreshResults(query: "")

        if let parentFrame = parentWindow?.frame, let win = window {
            let x = parentFrame.midX - win.frame.width / 2
            let y = parentFrame.maxY - win.frame.height - 90
            win.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            window?.center()
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(searchField)
    }

    private func refreshResults(query: String) {
        rankedCommands = CommandRegistry.shared.search(query, maxResults: 80)
        countLabel.stringValue = "\(rankedCommands.count) commands"
        tableView.reloadData()
        if !rankedCommands.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            tableView.scrollRowToVisible(0)
        }
    }

    private func executeSelected() {
        let row = tableView.selectedRow
        guard row >= 0 && row < rankedCommands.count else { return }
        let cmd = rankedCommands[row].command
        close()
        onExecuteCommand?(cmd)
    }

    @objc private func rowDoubleClicked() {
        executeSelected()
    }

    // MARK: - NSTextFieldDelegate

    public func controlTextDidChange(_ obj: Notification) {
        refreshResults(query: searchField.stringValue)
    }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            close()
            return true
        }
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            executeSelected()
            return true
        }
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            let next = min(rankedCommands.count - 1, max(0, tableView.selectedRow + 1))
            if next >= 0 && !rankedCommands.isEmpty {
                tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
                tableView.scrollRowToVisible(next)
            }
            return true
        }
        if commandSelector == #selector(NSResponder.moveUp(_:)) {
            let prev = max(0, tableView.selectedRow - 1)
            if !rankedCommands.isEmpty {
                tableView.selectRowIndexes(IndexSet(integer: prev), byExtendingSelection: false)
                tableView.scrollRowToVisible(prev)
            }
            return true
        }
        return false
    }

    // MARK: - NSTableViewDataSource & Delegate

    public func numberOfRows(in tableView: NSTableView) -> Int {
        rankedCommands.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rankedCommands.count else { return nil }
        let ranked = rankedCommands[row]
        let cmd = ranked.command
        let id = NSUserInterfaceItemIdentifier("PaletteRow")
        let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? PaletteRowCell) ?? PaletteRowCell(identifier: id)
        cell.configure(with: ranked, cmd: cmd)
        return cell
    }
}

@MainActor
private final class PaletteRowCell: NSTableCellView {
    private let categoryBadge = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let shortcutLabel = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier

        categoryBadge.font = VeloThemePalette.monoSmall
        categoryBadge.alignment = .center
        categoryBadge.wantsLayer = true
        categoryBadge.layer?.cornerRadius = 4
        categoryBadge.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor
        categoryBadge.textColor = .controlAccentColor
        categoryBadge.setContentHuggingPriority(.required, for: .horizontal)

        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail

        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail

        shortcutLabel.font = VeloThemePalette.monoDigitSmall
        shortcutLabel.textColor = .secondaryLabelColor
        shortcutLabel.alignment = .right
        shortcutLabel.setContentHuggingPriority(.required, for: .horizontal)

        let textStack = NSStackView(views: [titleLabel, subtitleLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1

        let rowStack = NSStackView(views: [categoryBadge, textStack, NSView(), shortcutLabel])
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = 10
        rowStack.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rowStack)

        NSLayoutConstraint.activate([
            categoryBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 82),
            rowStack.topAnchor.constraint(equalTo: topAnchor),
            rowStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rowStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            rowStack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(with ranked: RankedVeloCommand, cmd: VeloCommand) {
        categoryBadge.stringValue = " \(cmd.category) "
        titleLabel.attributedStringValue = BrowserFormatting.highlightedName(
            cmd.title,
            matchPositions: ranked.matchPositions,
            baseColor: .labelColor,
            accentColor: .controlAccentColor,
            font: .systemFont(ofSize: 13, weight: .medium)
        )
        subtitleLabel.stringValue = cmd.subtitle
        shortcutLabel.stringValue = cmd.shortcutHint
    }
}
