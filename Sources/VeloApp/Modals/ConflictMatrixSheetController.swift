import AppKit
import Foundation
import VeloCoreSwift

@MainActor
public final class ConflictMatrixSheetController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    public var onApplyCompleted: ((URL) -> Void)?

    private let sourceDir: URL
    private let destinationDir: URL
    private let isMove: Bool
    private var entries: [VeloConflictItem]

    private let summaryLabel = NSTextField(labelWithString: "")
    private let tableView = NSTableView()
    private let applyButton = NSButton(title: "Apply Resolutions", target: nil, action: nil)

    public init(sourceDir: URL, destinationDir: URL, isMove: Bool, entries: [VeloConflictItem]) {
        self.sourceDir = sourceDir
        self.destinationDir = destinationDir
        self.isMove = isMove
        self.entries = entries
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 820, height: 520))
        root.wantsLayer = true
        self.view = root
        setupUI(in: root)
        refreshSummary()
    }

    private func setupUI(in root: NSView) {
        let header = NSTextField(labelWithString: isMove ? "Folder Merge & Move Conflict Matrix" : "Folder Merge & Clone Conflict Matrix")
        header.font = .systemFont(ofSize: 15, weight: .semibold)

        summaryLabel.font = VeloThemePalette.monoSmall
        summaryLabel.textColor = .secondaryLabelColor

        let bulkNewer = NSButton(title: "Merge & Keep Newer", target: self, action: #selector(bulkKeepNewer))
        let bulkSkipIdentical = NSButton(title: "Skip Identical", target: self, action: #selector(bulkSkipIdentical))
        let bulkRenameBoth = NSButton(title: "Rename Both", target: self, action: #selector(bulkRenameBoth))
        let bulkCloneBackup = NSButton(title: "Clone Backup", target: self, action: #selector(bulkCloneBackup))

        let bulkBar = NSStackView(views: [bulkNewer, bulkSkipIdentical, bulkRenameBoth, bulkCloneBackup, NSView()])
        bulkBar.orientation = .horizontal
        bulkBar.spacing = 8

        let cols: [(String, String, CGFloat)] = [
            ("relPath", "Relative Path", 240),
            ("kind", "Status", 110),
            ("src", "Source (Size / Modified)", 165),
            ("dst", "Destination (Size / Modified)", 165),
            ("resolution", "Resolution", 130)
        ]
        for (id, title, width) in cols {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            tableView.addTableColumn(col)
        }
        tableView.rowHeight = 28
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.dataSource = self
        tableView.delegate = self

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = tableView

        let cancelBtn = NSButton(title: "Cancel", target: self, action: #selector(cancelPressed))
        applyButton.bezelStyle = .rounded
        applyButton.keyEquivalent = "\r"
        applyButton.target = self
        applyButton.action = #selector(applyPressed)

        let footer = NSStackView(views: [NSView(), cancelBtn, applyButton])
        footer.orientation = .horizontal
        footer.spacing = 10

        let stack = NSStackView(views: [header, summaryLabel, bulkBar, scroll, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bulkBar.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32)
        ])
    }

    private func refreshSummary() {
        var counts: [VeloConflictKindSwift: Int] = [:]
        for e in entries { counts[e.kind, default: 0] += 1 }
        summaryLabel.stringValue = "\(sourceDir.lastPathComponent) -> \(destinationDir.path)  |  Total: \(entries.count)  |  Newer: \(counts[.newer, default: 0])  Older: \(counts[.older, default: 0])  Identical: \(counts[.identical, default: 0])  Unique: \(counts[.unique, default: 0])  Mismatch: \(counts[.typeMismatch, default: 0])"
    }

    @objc private func bulkKeepNewer() {
        for i in entries.indices {
            if entries[i].kind == .newer || entries[i].kind == .unique {
                entries[i].resolution = .overwrite
            } else if entries[i].kind == .older || entries[i].kind == .identical {
                entries[i].resolution = .skip
            } else {
                entries[i].resolution = .keepNewer
            }
        }
        tableView.reloadData()
    }

    @objc private func bulkSkipIdentical() {
        for i in entries.indices where entries[i].kind == .identical {
            entries[i].resolution = .skip
        }
        tableView.reloadData()
    }

    @objc private func bulkRenameBoth() {
        for i in entries.indices where entries[i].kind != .unique {
            entries[i].resolution = .renameBoth
        }
        tableView.reloadData()
    }

    @objc private func bulkCloneBackup() {
        for i in entries.indices where entries[i].kind != .unique {
            entries[i].resolution = .cloneBackup
        }
        tableView.reloadData()
    }

    @objc private func cancelPressed() {
        dismiss(nil)
    }

    @objc private func applyPressed() {
        applyButton.isEnabled = false
        let items = entries
        let moveMode = isMove
        let dstDir = destinationDir

        Task.detached(priority: .userInitiated) {
            do {
                try VeloIO.applyConflicts(items, isMove: moveMode)
                await MainActor.run { [weak self] in
                    VeloFileJobsManager.shared.recordIOUndo(
                        summary: "\(moveMode ? "Merge Move" : "Merge Clone") \(items.count) item(s) -> \(dstDir.lastPathComponent)"
                    )
                    self?.onApplyCompleted?(dstDir)
                    self?.dismiss(nil)
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.applyButton.isEnabled = true
                    let alert = NSAlert(error: error)
                    if let win = self?.view.window {
                        alert.beginSheetModal(for: win)
                    } else {
                        alert.runModal()
                    }
                }
            }
        }
    }

    // MARK: - NSTableView

    public func numberOfRows(in tableView: NSTableView) -> Int {
        entries.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < entries.count, let colID = tableColumn?.identifier.rawValue else { return nil }
        let entry = entries[row]

        if colID == "resolution" {
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            for res in VeloConflictResolutionSwift.allCases {
                popup.addItem(withTitle: res.label)
                popup.lastItem?.tag = Int(res.rawValue)
            }
            popup.selectItem(withTag: Int(entry.resolution.rawValue))
            popup.tag = row
            popup.target = self
            popup.action = #selector(rowResolutionChanged(_:))
            return popup
        }

        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingMiddle
        switch colID {
        case "relPath":
            label.font = VeloThemePalette.monoSmall
            label.stringValue = entry.relPath
        case "kind":
            label.font = VeloThemePalette.uiSmallBold
            label.stringValue = entry.kind.label
            switch entry.kind {
            case .newer: label.textColor = .systemGreen
            case .older: label.textColor = .systemOrange
            case .identical: label.textColor = .secondaryLabelColor
            case .unique: label.textColor = .systemBlue
            case .typeMismatch: label.textColor = .systemRed
            }
        case "src":
            label.font = VeloThemePalette.monoDigitSmall
            label.stringValue = "\(BrowserFormatting.formatBytes(entry.srcSize)) · \(BrowserFormatting.formatDate(entry.srcMtime))"
        case "dst":
            label.font = VeloThemePalette.monoDigitSmall
            label.stringValue = entry.kind == .unique
                ? "—"
                : "\(BrowserFormatting.formatBytes(entry.dstSize)) · \(BrowserFormatting.formatDate(entry.dstMtime))"
        default:
            break
        }
        return label
    }

    @objc private func rowResolutionChanged(_ sender: NSPopUpButton) {
        let row = sender.tag
        guard row >= 0 && row < entries.count,
              let raw = sender.selectedItem?.tag,
              let res = VeloConflictResolutionSwift(rawValue: UInt32(raw)) else { return }
        entries[row].resolution = res
    }
}
