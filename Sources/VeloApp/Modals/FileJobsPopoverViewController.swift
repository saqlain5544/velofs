import AppKit
import Foundation
import VeloCoreSwift

@MainActor
public final class FileJobsPopoverViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let jobsTable = NSTableView()
    private let undoTable = NSTableView()
    private let undoButton = NSButton(title: "Undo Last (⌘Z)", target: nil, action: nil)
    private let redoButton = NSButton(title: "Redo (⇧⌘Z)", target: nil, action: nil)
    private let clearButton = NSButton(title: "Clear Completed", target: nil, action: nil)
    private var observerToken: UUID?

    public init() {
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        // Token cleanup handled on viewWillDisappear or main actor
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 420))
        self.view = root
        setupUI(in: root)
        refreshData()

        observerToken = VeloFileJobsManager.shared.addObserver { [weak self] in
            self?.refreshData()
        }
    }

    public override func viewWillDisappear() {
        super.viewWillDisappear()
        if let token = observerToken {
            VeloFileJobsManager.shared.removeObserver(token)
            observerToken = nil
        }
    }

    private func setupUI(in root: NSView) {
        let jobsTitle = NSTextField(labelWithString: "Background File Operations")
        jobsTitle.font = VeloThemePalette.uiSemibold

        clearButton.bezelStyle = .rounded
        clearButton.controlSize = .small
        clearButton.target = self
        clearButton.action = #selector(clearPressed)

        let jobsHeader = NSStackView(views: [jobsTitle, NSView(), clearButton])
        jobsHeader.orientation = .horizontal
        jobsHeader.alignment = .centerY

        let jobCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("job"))
        jobCol.resizingMask = .autoresizingMask
        jobsTable.addTableColumn(jobCol)
        jobsTable.headerView = nil
        jobsTable.rowHeight = 52
        jobsTable.dataSource = self
        jobsTable.delegate = self

        let jobsScroll = NSScrollView()
        jobsScroll.hasVerticalScroller = true
        jobsScroll.borderType = .bezelBorder
        jobsScroll.documentView = jobsTable

        let undoTitle = NSTextField(labelWithString: "Transactional Undo / Redo History")
        undoTitle.font = VeloThemePalette.uiSemibold

        undoButton.bezelStyle = .rounded
        undoButton.controlSize = .small
        undoButton.target = self
        undoButton.action = #selector(undoPressed)

        redoButton.bezelStyle = .rounded
        redoButton.controlSize = .small
        redoButton.target = self
        redoButton.action = #selector(redoPressed)

        let undoHeader = NSStackView(views: [undoTitle, NSView(), undoButton, redoButton])
        undoHeader.orientation = .horizontal
        undoHeader.alignment = .centerY
        undoHeader.spacing = 6

        let undoCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("undo"))
        undoCol.resizingMask = .autoresizingMask
        undoTable.addTableColumn(undoCol)
        undoTable.headerView = nil
        undoTable.rowHeight = 24
        undoTable.dataSource = self
        undoTable.delegate = self

        let undoScroll = NSScrollView()
        undoScroll.hasVerticalScroller = true
        undoScroll.borderType = .bezelBorder
        undoScroll.documentView = undoTable

        let stack = NSStackView(views: [jobsHeader, jobsScroll, undoHeader, undoScroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            jobsHeader.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            jobsScroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            jobsScroll.heightAnchor.constraint(equalToConstant: 190),
            undoHeader.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24),
            undoScroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24)
        ])
    }

    private func refreshData() {
        jobsTable.reloadData()
        undoTable.reloadData()
        let hist = VeloFileJobsManager.shared.undoHistory
        undoButton.isEnabled = hist.contains { !$0.undone }
        redoButton.isEnabled = hist.contains { $0.undone }
    }

    @objc private func clearPressed() {
        VeloFileJobsManager.shared.clearCompleted()
    }

    @objc private func undoPressed() {
        _ = try? VeloFileJobsManager.shared.undoLast()
    }

    @objc private func redoPressed() {
        _ = try? VeloFileJobsManager.shared.redoLast()
    }

    @objc private func pauseJobPressed(_ sender: NSButton) {
        let idx = sender.tag
        let jobs = VeloFileJobsManager.shared.jobs
        guard idx >= 0 && idx < jobs.count else { return }
        VeloFileJobsManager.shared.togglePause(jobID: jobs[idx].id)
    }

    @objc private func cancelJobPressed(_ sender: NSButton) {
        let idx = sender.tag
        let jobs = VeloFileJobsManager.shared.jobs
        guard idx >= 0 && idx < jobs.count else { return }
        VeloFileJobsManager.shared.cancelJob(jobID: jobs[idx].id)
    }

    // MARK: - NSTableView

    public func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === jobsTable {
            return VeloFileJobsManager.shared.jobs.count
        }
        return VeloFileJobsManager.shared.undoHistory.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === jobsTable {
            let jobs = VeloFileJobsManager.shared.jobs
            guard row < jobs.count else { return nil }
            let job = jobs[row]
            let cell = JobRowView(
                job: job,
                row: row,
                target: self,
                pauseAction: #selector(pauseJobPressed(_:)),
                cancelAction: #selector(cancelJobPressed(_:))
            )
            return cell
        } else {
            let hist = VeloFileJobsManager.shared.undoHistory
            let revIdx = hist.count - 1 - row
            guard revIdx >= 0 && revIdx < hist.count else { return nil }
            let rec = hist[revIdx]
            let label = NSTextField(labelWithString: (rec.undone ? "[Undone] " : "") + rec.summary)
            label.font = VeloThemePalette.monoSmall
            label.textColor = rec.undone ? .tertiaryLabelColor : .labelColor
            label.lineBreakMode = .byTruncatingMiddle
            return label
        }
    }
}

@MainActor
private final class JobRowView: NSView {
    init(job: VeloFileJob, row: Int, target: AnyObject, pauseAction: Selector, cancelAction: Selector) {
        super.init(frame: .zero)

        let title = NSTextField(labelWithString: job.title)
        title.font = VeloThemePalette.uiSmallBold
        title.lineBreakMode = .byTruncatingMiddle

        let cloneTag = job.usedAPFSClone ? " · APFS CoW" : ""
        let statsText = String(
            format: "%@ · %u/%u items · %.1f MB/s · %.0f IOPS%@",
            job.status.rawValue,
            job.itemsDone,
            job.itemsTotal,
            job.throughputMBps,
            job.iops,
            cloneTag
        )
        let stats = NSTextField(labelWithString: job.errorMessage ?? statsText)
        stats.font = VeloThemePalette.monoDigitSmall
        stats.textColor = job.status == .failed ? .systemRed : .secondaryLabelColor
        stats.lineBreakMode = .byTruncatingTail

        let bar = NSProgressIndicator()
        bar.style = .bar
        bar.isIndeterminate = (job.status == .running && job.bytesTotal == 0 && job.itemsTotal <= 1)
        bar.minValue = 0
        bar.maxValue = 1
        bar.doubleValue = job.fractionCompleted

        let leftStack = NSStackView(views: [title, bar, stats])
        leftStack.orientation = .vertical
        leftStack.alignment = .leading
        leftStack.spacing = 3

        let active = (job.status == .running || job.status == .paused)
        let pauseBtn = NSButton(title: job.status == .paused ? "Resume" : "Pause", target: target, action: pauseAction)
        pauseBtn.bezelStyle = .rounded
        pauseBtn.controlSize = .mini
        pauseBtn.tag = row
        pauseBtn.isHidden = !active

        let cancelBtn = NSButton(title: "Cancel", target: target, action: cancelAction)
        cancelBtn.bezelStyle = .rounded
        cancelBtn.controlSize = .mini
        cancelBtn.tag = row
        cancelBtn.isHidden = !active

        let rowStack = NSStackView(views: [leftStack, pauseBtn, cancelBtn])
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = 6
        rowStack.edgeInsets = NSEdgeInsets(top: 4, left: 6, bottom: 4, right: 6)
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rowStack)

        NSLayoutConstraint.activate([
            bar.widthAnchor.constraint(greaterThanOrEqualToConstant: 240),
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
}
