import AppKit
import Darwin
import Foundation
import VeloCoreSwift

private final class NotificationTokenBox: @unchecked Sendable {
    var tokens: [NSObjectProtocol] = []
    deinit {
        let nc = NSWorkspace.shared.notificationCenter
        for t in tokens { nc.removeObserver(t) }
    }
}

@MainActor
public final class PlacesSidebarViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    public var onSelectLocation: ((URL) -> Void)?
    public var onSelectSmartSearch: ((SmartSearchPreset) -> Void)?

    private enum SidebarRow {
        case header(String)
        case favorite(title: String, url: URL, icon: String)
        case smartSearch(SmartSearchPreset)
        case volume(VolumeEntry)
        case recent(URL)
    }

    private struct VolumeEntry {
        let name: String
        let url: URL
        let totalBytes: UInt64
        let freeBytes: UInt64
        let isEjectable: Bool
    }

    private let tableView = NSTableView()
    private var rows: [SidebarRow] = []
    private var recentURLs: [URL] = []
    private var configObserverToken: UUID?
    private let workspaceObserverBox = NotificationTokenBox()

    public init() {
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 185, height: 600))
        self.view = root
        setupUI(in: root)
        rebuildRows()
        installObservers()
    }

    private func setupUI(in root: NSView) {
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("place"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.style = .sourceList
        tableView.floatsGroupRows = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked)

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.documentView = tableView
        scroll.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scroll)

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: root.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
    }

    private func installObservers() {
        configObserverToken = VeloConfigManager.shared.addObserver { [weak self] _ in
            self?.rebuildRows()
        }
        let nc = NSWorkspace.shared.notificationCenter
        let mountObs = nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.rebuildRows() }
        }
        let unmountObs = nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.rebuildRows() }
        }
        workspaceObserverBox.tokens = [mountObs, unmountObs]
    }

    public func recordRecentWorkspace(_ url: URL) {
        let std = url.standardizedFileURL
        recentURLs.removeAll { $0.path == std.path }
        recentURLs.insert(std, at: 0)
        if recentURLs.count > 8 {
            recentURLs = Array(recentURLs.prefix(8))
        }
        rebuildRows()
    }

    public func rebuildRows() {
        var newRows: [SidebarRow] = []

        // 1. Favorites
        newRows.append(.header("FAVORITES"))
        let home = FileManager.default.homeDirectoryForCurrentUser
        let favs: [(String, URL, String)] = [
            ("Home", home, "house.fill"),
            ("Desktop", home.appendingPathComponent("Desktop", isDirectory: true), "menubar.dock.rectangle"),
            ("Documents", home.appendingPathComponent("Documents", isDirectory: true), "doc.fill"),
            ("Downloads", home.appendingPathComponent("Downloads", isDirectory: true), "arrow.down.circle.fill"),
            ("Applications", URL(fileURLWithPath: "/Applications", isDirectory: true), "square.grid.2x2.fill"),
            ("Macintosh HD", URL(fileURLWithPath: "/", isDirectory: true), "internaldrive.fill")
        ]
        for (title, url, icon) in favs {
            if FileManager.default.fileExists(atPath: url.path) {
                newRows.append(.favorite(title: title, url: url, icon: icon))
            }
        }

        // 2. Smart Searches
        let searches = VeloConfigManager.shared.config.savedSmartSearches
        if !searches.isEmpty {
            newRows.append(.header("SMART SEARCHES"))
            for preset in searches {
                newRows.append(.smartSearch(preset))
            }
        }

        // 3. Mounted Volumes (with statfs space telemetry)
        let volURLs = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [
                .volumeNameKey,
                .volumeIsEjectableKey,
                .volumeIsRemovableKey,
                .volumeIsInternalKey
            ],
            options: [.skipHiddenVolumes]
        ) ?? []

        if !volURLs.isEmpty {
            newRows.append(.header("VOLUMES"))
            for vURL in volURLs {
                let vals = try? vURL.resourceValues(forKeys: [.volumeNameKey, .volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsInternalKey])
                let name = vals?.volumeName ?? (vURL.path == "/" ? "Macintosh HD" : vURL.lastPathComponent)
                let ejectable = (vals?.volumeIsEjectable ?? false) || (vals?.volumeIsRemovable ?? false) || !(vals?.volumeIsInternal ?? true)

                var sfs = statfs()
                var total: UInt64 = 0
                var free: UInt64 = 0
                if statfs(vURL.path, &sfs) == 0 {
                    let bsize = UInt64(sfs.f_bsize)
                    total = UInt64(sfs.f_blocks) * bsize
                    free = UInt64(sfs.f_bavail) * bsize
                }
                newRows.append(.volume(VolumeEntry(name: name, url: vURL, totalBytes: total, freeBytes: free, isEjectable: ejectable)))
            }
        }

        // 4. Recent Workspaces
        if !recentURLs.isEmpty {
            newRows.append(.header("RECENT"))
            for u in recentURLs {
                newRows.append(.recent(u))
            }
        }

        self.rows = newRows
        tableView.reloadData()
    }

    @objc private func rowClicked() {
        let row = tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow
        guard row >= 0 && row < rows.count else { return }
        switch rows[row] {
        case .header:
            break
        case .favorite(_, let url, _):
            onSelectLocation?(url)
        case .smartSearch(let preset):
            onSelectSmartSearch?(preset)
        case .volume(let vol):
            onSelectLocation?(vol.url)
        case .recent(let url):
            onSelectLocation?(url)
        }
    }

    @objc private func ejectVolumePressed(_ sender: NSButton) {
        let row = sender.tag
        guard row >= 0 && row < rows.count, case .volume(let vol) = rows[row] else { return }
        let targetURL = vol.url

        do {
            try NSWorkspace.shared.unmountAndEjectDevice(at: targetURL)
            rebuildRows()
        } catch {
            // Inspect offending PIDs via libproc and show BusyVolumeSheetController
            let path = targetURL.path
            Task.detached(priority: .userInitiated) { [weak self] in
                let busy = (try? VeloIO.findBusyPIDs(mountOrPath: path)) ?? []
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    let sheet = BusyVolumeSheetController(volumeURL: targetURL, busyPIDs: busy)
                    sheet.onVolumeEjected = { [weak self] _ in
                        self?.rebuildRows()
                    }
                    self.presentAsSheet(sheet)
                }
            }
        }
    }

    // MARK: - NSTableView

    public func numberOfRows(in tableView: NSTableView) -> Int {
        rows.count
    }

    public func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        if case .header = rows[row] { return true }
        return false
    }

    public func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        if case .header = rows[row] { return false }
        return true
    }

    public func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch rows[row] {
        case .header: return 22
        case .volume: return 34
        default: return 24
        }
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < rows.count else { return nil }
        switch rows[row] {
        case .header(let title):
            let lbl = NSTextField(labelWithString: title)
            lbl.font = .systemFont(ofSize: 10, weight: .semibold)
            lbl.textColor = .secondaryLabelColor
            return lbl

        case .favorite(let title, _, let iconName):
            return makeSimpleCell(title: title, symbolName: iconName)

        case .smartSearch(let preset):
            return makeSimpleCell(title: preset.name, symbolName: preset.icon ?? "magnifyingglass")

        case .recent(let url):
            return makeSimpleCell(title: url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent, symbolName: "clock")

        case .volume(let vol):
            return VolumeSidebarCell(
                name: vol.name,
                totalBytes: vol.totalBytes,
                freeBytes: vol.freeBytes,
                isEjectable: vol.isEjectable,
                row: row,
                target: self,
                ejectAction: #selector(ejectVolumePressed(_:))
            )
        }
    }

    private func makeSimpleCell(title: String, symbolName: String) -> NSView {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)
        icon.contentTintColor = .secondaryLabelColor
        icon.widthAnchor.constraint(equalToConstant: 15).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 15).isActive = true

        let label = NSTextField(labelWithString: title)
        label.font = VeloThemePalette.uiFont
        label.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)
        stack.veloAllowSplitResize()
        return stack
    }
}

@MainActor
private final class VolumeSidebarCell: NSView {
    init(
        name: String,
        totalBytes: UInt64,
        freeBytes: UInt64,
        isEjectable: Bool,
        row: Int,
        target: AnyObject,
        ejectAction: Selector
    ) {
        super.init(frame: .zero)

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: isEjectable ? "externaldrive.fill" : "internaldrive.fill", accessibilityDescription: name)
        icon.contentTintColor = .secondaryLabelColor
        icon.widthAnchor.constraint(equalToConstant: 15).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 15).isActive = true

        let title = NSTextField(labelWithString: name)
        title.font = VeloThemePalette.uiSmallBold
        title.lineBreakMode = .byTruncatingTail

        let freeStr = BrowserFormatting.formatBytes(freeBytes)
        let sub = NSTextField(labelWithString: totalBytes > 0 ? "\(freeStr) free" : "")
        sub.font = VeloThemePalette.monoDigitSmall
        sub.textColor = .tertiaryLabelColor

        let usedFrac = totalBytes > 0 ? Double(totalBytes - min(totalBytes, freeBytes)) / Double(totalBytes) : 0.0
        let bar = VolumeSpaceMicroBar(usedFraction: usedFrac)

        let vStack = NSStackView(views: [title, bar, sub])
        vStack.orientation = .vertical
        vStack.alignment = .leading
        vStack.spacing = 1.5
        vStack.veloAllowSplitResize()

        var views: [NSView] = [icon, vStack]
        if isEjectable {
            let ejectBtn = NSButton()
            ejectBtn.image = NSImage(systemSymbolName: "eject.fill", accessibilityDescription: "Eject \(name)")
            ejectBtn.isBordered = false
            ejectBtn.tag = row
            ejectBtn.target = target
            ejectBtn.action = ejectAction
            ejectBtn.widthAnchor.constraint(equalToConstant: 18).isActive = true
            views.append(NSView())
            views.append(ejectBtn)
        }

        let hStack = NSStackView(views: views)
        hStack.orientation = .horizontal
        hStack.alignment = .centerY
        hStack.spacing = 6
        hStack.edgeInsets = NSEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)
        hStack.translatesAutoresizingMaskIntoConstraints = false
        hStack.veloAllowSplitResize()
        addSubview(hStack)

        NSLayoutConstraint.activate([
            bar.widthAnchor.constraint(equalTo: vStack.widthAnchor),
            bar.heightAnchor.constraint(equalToConstant: 3),
            hStack.topAnchor.constraint(equalTo: topAnchor),
            hStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            hStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            hStack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

@MainActor
private final class VolumeSpaceMicroBar: NSView {
    private let usedFraction: Double

    init(usedFraction: Double) {
        self.usedFraction = min(1.0, max(0.0, usedFraction))
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let bg = NSBezierPath(roundedRect: bounds, xRadius: 1.5, yRadius: 1.5)
        NSColor.separatorColor.withAlphaComponent(0.35).setFill()
        bg.fill()

        var fillRect = bounds
        fillRect.size.width = bounds.width * CGFloat(usedFraction)
        let color: NSColor = usedFraction > 0.9 ? .systemRed : (usedFraction > 0.75 ? .systemOrange : .controlAccentColor)
        ctx.saveGState()
        bg.addClip()
        color.setFill()
        ctx.fill(fillRect)
        ctx.restoreGState()
    }
}
