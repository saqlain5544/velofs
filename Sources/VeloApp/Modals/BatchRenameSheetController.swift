import AppKit
import Foundation
import VeloCoreSwift

@MainActor
public final class BatchRenameSheetController: NSViewController, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    public var onRenamed: ((BatchRenameExecutionResult) -> Void)?

    private let sourceURLs: [URL]
    private var previewRows: [BatchRenamePreviewRow] = []

    private let patternField = NSTextField()
    private let replacementField = NSTextField()
    private let regexCheck = NSButton(checkboxWithTitle: "Regex", target: nil, action: nil)
    private let caseCheck = NSButton(checkboxWithTitle: "Case Sensitive", target: nil, action: nil)
    private let startField = NSTextField(string: "1")
    private let paddingField = NSTextField(string: "2")
    private let statusBanner = NSTextField(labelWithString: "")
    private let tableView = NSTableView()
    private let executeButton = NSButton(title: "Rename Files", target: nil, action: nil)

    public init(urls: [URL]) {
        self.sourceURLs = urls
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 480))
        root.wantsLayer = true
        self.view = root
        setupUI(in: root)
        recomputePreview()
    }

    private func setupUI(in root: NSView) {
        let title = NSTextField(labelWithString: "Batch Rename (\(sourceURLs.count) items)")
        title.font = .systemFont(ofSize: 15, weight: .semibold)

        patternField.placeholderString = "Match pattern (e.g. ^IMG_(\\d+) or foo)"
        patternField.font = VeloThemePalette.monoFont
        patternField.delegate = self

        replacementField.placeholderString = "Replacement (supports $1, $2, {n} counter)"
        replacementField.font = VeloThemePalette.monoFont
        replacementField.delegate = self

        regexCheck.state = .on
        regexCheck.target = self
        regexCheck.action = #selector(optionsChanged)

        caseCheck.state = .off
        caseCheck.target = self
        caseCheck.action = #selector(optionsChanged)

        startField.font = VeloThemePalette.monoDigitSmall
        startField.delegate = self
        startField.widthAnchor.constraint(equalToConstant: 46).isActive = true

        paddingField.font = VeloThemePalette.monoDigitSmall
        paddingField.delegate = self
        paddingField.widthAnchor.constraint(equalToConstant: 40).isActive = true

        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Find:"), patternField],
            [NSTextField(labelWithString: "Replace:"), replacementField]
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 8
        grid.columnSpacing = 10

        let optsRow = NSStackView(views: [
            regexCheck,
            caseCheck,
            NSTextField(labelWithString: "Start {n}:"),
            startField,
            NSTextField(labelWithString: "Pad:"),
            paddingField,
            NSView()
        ])
        optsRow.orientation = .horizontal
        optsRow.alignment = .centerY
        optsRow.spacing = 10

        statusBanner.font = VeloThemePalette.monoSmall
        statusBanner.textColor = .secondaryLabelColor

        let cols: [(String, String, CGFloat)] = [
            ("orig", "Original Name", 240),
            ("proposed", "Proposed Name", 240),
            ("status", "Plan Status", 220)
        ]
        for (id, name, width) in cols {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = name
            c.width = width
            tableView.addTableColumn(c)
        }
        tableView.rowHeight = 24
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.dataSource = self
        tableView.delegate = self

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = tableView

        let cancelBtn = NSButton(title: "Cancel", target: self, action: #selector(cancelPressed))
        executeButton.bezelStyle = .rounded
        executeButton.keyEquivalent = "\r"
        executeButton.target = self
        executeButton.action = #selector(executePressed)

        let footer = NSStackView(views: [statusBanner, NSView(), cancelBtn, executeButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 10

        let stack = NSStackView(views: [title, grid, optsRow, scroll, footer])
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
            grid.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            optsRow.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32)
        ])
    }

    private func recomputePreview() {
        let spec = BatchRenameSpec(
            pattern: patternField.stringValue,
            replacement: replacementField.stringValue,
            useRegex: regexCheck.state == .on,
            caseSensitive: caseCheck.state == .on,
            startCounter: Int(startField.stringValue) ?? 1,
            counterStep: 1,
            counterPadding: max(1, Int(paddingField.stringValue) ?? 2)
        )

        do {
            previewRows = try BatchRenamer.plan(urls: sourceURLs, spec: spec)
            let errors = previewRows.filter { $0.status.isError }.count
            let ready = previewRows.filter { $0.status.isExecutable }.count
            let twoPhase = previewRows.filter { $0.needsTwoPhaseTemp }.count

            if errors > 0 {
                statusBanner.stringValue = "\(errors) collision(s) detected — resolve before renaming"
                statusBanner.textColor = .systemRed
                executeButton.isEnabled = false
            } else {
                statusBanner.stringValue = "\(ready) rename(s) ready" + (twoPhase > 0 ? " (\(twoPhase) via 2-phase UUID temp)" : "")
                statusBanner.textColor = .secondaryLabelColor
                executeButton.isEnabled = ready > 0
            }
        } catch {
            previewRows = []
            statusBanner.stringValue = error.localizedDescription
            statusBanner.textColor = .systemRed
            executeButton.isEnabled = false
        }
        tableView.reloadData()
    }

    public func controlTextDidChange(_ obj: Notification) {
        recomputePreview()
    }

    @objc private func optionsChanged() {
        recomputePreview()
    }

    @objc private func cancelPressed() {
        dismiss(nil)
    }

    @objc private func executePressed() {
        do {
            let result = try BatchRenamer.execute(rows: previewRows, undoStore: .shared)
            VeloFileJobsManager.shared.recordBatchRename(result)
            onRenamed?(result)
            dismiss(nil)
        } catch {
            let alert = NSAlert(error: error)
            if let win = view.window {
                alert.beginSheetModal(for: win)
            } else {
                alert.runModal()
            }
        }
    }

    // MARK: - NSTableView

    public func numberOfRows(in tableView: NSTableView) -> Int {
        previewRows.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < previewRows.count, let id = tableColumn?.identifier.rawValue else { return nil }
        let r = previewRows[row]
        let label = NSTextField(labelWithString: "")
        label.font = VeloThemePalette.monoSmall
        label.lineBreakMode = .byTruncatingMiddle

        switch id {
        case "orig":
            label.stringValue = r.originalName
        case "proposed":
            label.stringValue = r.proposedName
            label.textColor = r.originalName == r.proposedName ? .secondaryLabelColor : .labelColor
        case "status":
            label.stringValue = r.status.label
            switch r.status {
            case .unchanged: label.textColor = .tertiaryLabelColor
            case .ready: label.textColor = .systemGreen
            case .caseOnlyRename, .cycleParticipant: label.textColor = .systemOrange
            case .collision, .invalidName: label.textColor = .systemRed
            }
        default:
            break
        }
        return label
    }
}
