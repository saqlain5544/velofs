import AppKit
import DiskArbitration
import Foundation
import VeloCoreSwift

@MainActor
public final class BusyVolumeSheetController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    public var onVolumeEjected: ((URL) -> Void)?

    private let volumeURL: URL
    private var busyPIDs: [VeloBusyPIDItem]
    private let tableView = NSTableView()
    private let statusLabel = NSTextField(labelWithString: "")

    public init(volumeURL: URL, busyPIDs: [VeloBusyPIDItem]) {
        self.volumeURL = volumeURL
        self.busyPIDs = busyPIDs
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 680, height: 380))
        self.view = root
        setupUI(in: root)
    }

    private func setupUI(in root: NSView) {
        let title = NSTextField(labelWithString: "Volume \"\(volumeURL.lastPathComponent)\" Is In Use")
        title.font = .systemFont(ofSize: 15, weight: .semibold)

        statusLabel.font = VeloThemePalette.uiSmall
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.stringValue = busyPIDs.isEmpty
            ? "The system reported the volume is busy. Retry eject or force unmount."
            : "\(busyPIDs.count) open file handle(s) blocking safe eject:"

        let cols: [(String, String, CGFloat)] = [
            ("pid", "PID", 70),
            ("proc", "Process", 160),
            ("path", "Open File Path", 320),
            ("actions", "Action", 100)
        ]
        for (id, name, width) in cols {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = name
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

        let refreshBtn = NSButton(title: "Rescan PIDs", target: self, action: #selector(rescanPressed))
        let retryBtn = NSButton(title: "Retry Eject", target: self, action: #selector(retryEjectPressed))
        let forceBtn = NSButton(title: "Force Eject", target: self, action: #selector(forceEjectPressed))
        let closeBtn = NSButton(title: "Close", target: self, action: #selector(closePressed))

        let footer = NSStackView(views: [refreshBtn, NSView(), closeBtn, forceBtn, retryBtn])
        footer.orientation = .horizontal
        footer.spacing = 8

        let stack = NSStackView(views: [title, statusLabel, scroll, footer])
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
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32)
        ])
    }

    @objc private func rescanPressed() {
        let path = volumeURL.path
        Task.detached(priority: .userInitiated) { [weak self] in
            let pids = (try? VeloIO.findBusyPIDs(mountOrPath: path)) ?? []
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.busyPIDs = pids
                self.statusLabel.stringValue = pids.isEmpty
                    ? "No open handles detected — ready to eject."
                    : "\(pids.count) open file handle(s) blocking safe eject:"
                self.tableView.reloadData()
            }
        }
    }

    @objc private func retryEjectPressed() {
        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: volumeURL)
            onVolumeEjected?(volumeURL)
            dismiss(nil)
        } catch {
            statusLabel.stringValue = "Eject failed: \(error.localizedDescription)"
            statusLabel.textColor = .systemRed
            rescanPressed()
        }
    }

    @objc private func forceEjectPressed() {
        let url = volumeURL
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL) else {
            statusLabel.stringValue = "Could not obtain DiskArbitration handle for \(url.path)"
            statusLabel.textColor = .systemRed
            return
        }
        DADiskUnmount(disk, DADiskUnmountOptions(kDADiskUnmountOptionForce), nil, nil)
        statusLabel.stringValue = "Force unmount requested for \(url.lastPathComponent)."
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.onVolumeEjected?(url)
            self?.dismiss(nil)
        }
    }

    @objc private func closePressed() {
        dismiss(nil)
    }

    @objc private func quitAppPressed(_ sender: NSButton) {
        let row = sender.tag
        guard row >= 0 && row < busyPIDs.count else { return }
        let pid = busyPIDs[row].pid
        if let app = NSRunningApplication(processIdentifier: pid) {
            app.terminate()
        } else {
            kill(pid, SIGTERM)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.rescanPressed()
        }
    }

    @objc private func revealFilePressed(_ sender: NSButton) {
        let row = sender.tag
        guard row >= 0 && row < busyPIDs.count else { return }
        let path = busyPIDs[row].openPath
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    // MARK: - NSTableView

    public func numberOfRows(in tableView: NSTableView) -> Int {
        busyPIDs.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < busyPIDs.count, let id = tableColumn?.identifier.rawValue else { return nil }
        let item = busyPIDs[row]

        if id == "actions" {
            let quitBtn = NSButton(title: "Quit", target: self, action: #selector(quitAppPressed(_:)))
            quitBtn.bezelStyle = .rounded
            quitBtn.controlSize = .mini
            quitBtn.tag = row

            let revBtn = NSButton(title: "Reveal", target: self, action: #selector(revealFilePressed(_:)))
            revBtn.bezelStyle = .rounded
            revBtn.controlSize = .mini
            revBtn.tag = row

            let stack = NSStackView(views: [quitBtn, revBtn])
            stack.orientation = .horizontal
            stack.spacing = 4
            return stack
        }

        let label = NSTextField(labelWithString: "")
        label.font = VeloThemePalette.monoSmall
        label.lineBreakMode = .byTruncatingMiddle
        switch id {
        case "pid": label.stringValue = "\(item.pid)"
        case "proc": label.stringValue = item.processName
        case "path": label.stringValue = item.openPath
        default: break
        }
        return label
    }
}
