import AppKit
import Foundation
import VeloCoreSwift

@MainActor
public final class PreferencesStudioWindowController: NSWindowController {
    private var draftConfig: VeloConfig
    private var observerToken: UUID?

    private let tabView = NSTabView()

    // General Tab
    private let keymapPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let returnPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let densityPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let showHiddenCheck = NSButton(checkboxWithTitle: "Show hidden dotfiles by default", target: nil, action: nil)
    private let autoPlayCheck = NSButton(checkboxWithTitle: "Auto-play media in Universal Preview", target: nil, action: nil)
    private let previewWidthSlider = NSSlider(value: 420, minValue: 260, maxValue: 780, target: nil, action: nil)
    private let previewWidthLabel = NSTextField(labelWithString: "420 pt")

    // Theme Tab
    private let themeModePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let accentField = NSTextField()
    private let bgField = NSTextField()
    private let fgField = NSTextField()
    private let selectionField = NSTextField()

    // Raw TOML Tab
    private let tomlTextView = NSTextView()
    private let tomlStatusLabel = NSTextField(labelWithString: "")

    public init() {
        self.draftConfig = VeloConfigManager.shared.config
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = "VeloFS Preferences Studio"
        win.isReleasedWhenClosed = false
        super.init(window: win)
        setupUI(in: win)
        loadFields(from: draftConfig)

        observerToken = VeloConfigManager.shared.addObserver { [weak self] updated in
            guard let self else { return }
            if updated != self.draftConfig {
                self.draftConfig = updated
                self.loadFields(from: updated)
            }
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func present() {
        draftConfig = VeloConfigManager.shared.config
        loadFields(from: draftConfig)
        window?.center()
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func setupUI(in window: NSWindow) {
        let root = NSView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentView = root

        tabView.translatesAutoresizingMaskIntoConstraints = false
        tabView.addTabViewItem(makeGeneralTab())
        tabView.addTabViewItem(makeThemeTab())
        tabView.addTabViewItem(makeRawTOMLTab())

        let pathLabel = NSTextField(labelWithString: VeloConfigManager.shared.configFileURL.path)
        pathLabel.font = VeloThemePalette.monoSmall
        pathLabel.textColor = .secondaryLabelColor
        pathLabel.lineBreakMode = .byTruncatingMiddle

        let openInFinderBtn = NSButton(title: "Reveal config.toml", target: self, action: #selector(revealConfigFile))
        let resetBtn = NSButton(title: "Reset Defaults", target: self, action: #selector(resetDefaults))
        let footer = NSStackView(views: [pathLabel, NSView(), openInFinderBtn, resetBtn])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8
        footer.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(tabView)
        root.addSubview(footer)

        NSLayoutConstraint.activate([
            tabView.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            tabView.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            tabView.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            tabView.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10),

            footer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            footer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12)
        ])
    }

    private func makeGeneralTab() -> NSTabViewItem {
        let item = NSTabViewItem(identifier: "general")
        item.label = "General & Keymap"
        let container = NSView()

        for p in KeymapProfile.allCases {
            keymapPopup.addItem(withTitle: p.displayName)
            keymapPopup.lastItem?.representedObject = p.rawValue
        }
        keymapPopup.target = self
        keymapPopup.action = #selector(generalControlChanged)

        for r in ReturnKeyAction.allCases {
            returnPopup.addItem(withTitle: r.displayName)
            returnPopup.lastItem?.representedObject = r.rawValue
        }
        returnPopup.target = self
        returnPopup.action = #selector(generalControlChanged)

        for d in RowDensity.allCases {
            densityPopup.addItem(withTitle: d.displayName)
            densityPopup.lastItem?.representedObject = d.rawValue
        }
        densityPopup.target = self
        densityPopup.action = #selector(generalControlChanged)

        showHiddenCheck.target = self
        showHiddenCheck.action = #selector(generalControlChanged)

        autoPlayCheck.target = self
        autoPlayCheck.action = #selector(generalControlChanged)

        previewWidthSlider.target = self
        previewWidthSlider.action = #selector(previewSliderChanged)
        previewWidthLabel.font = VeloThemePalette.monoDigitSmall

        let sliderRow = NSStackView(views: [previewWidthSlider, previewWidthLabel])
        sliderRow.orientation = .horizontal
        sliderRow.spacing = 8

        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Keymap Profile:"), keymapPopup],
            [NSTextField(labelWithString: "Return Key Action:"), returnPopup],
            [NSTextField(labelWithString: "Row Density:"), densityPopup],
            [NSTextField(labelWithString: "Preview Width:"), sliderRow],
            [NSView(), showHiddenCheck],
            [NSView(), autoPlayCheck]
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 12
        grid.columnSpacing = 12
        grid.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(grid)

        NSLayoutConstraint.activate([
            grid.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            grid.topAnchor.constraint(equalTo: container.topAnchor, constant: 28),
            grid.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 24),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -24)
        ])

        item.view = container
        return item
    }

    private func makeThemeTab() -> NSTabViewItem {
        let item = NSTabViewItem(identifier: "theme")
        item.label = "Appearance & Theme"
        let container = NSView()

        for m in ThemeMode.allCases {
            themeModePopup.addItem(withTitle: m.displayName)
            themeModePopup.lastItem?.representedObject = m.rawValue
        }
        themeModePopup.target = self
        themeModePopup.action = #selector(themeControlChanged)

        for field in [accentField, bgField, fgField, selectionField] {
            field.font = VeloThemePalette.monoFont
            field.widthAnchor.constraint(equalToConstant: 120).isActive = true
        }

        let applyColorsBtn = NSButton(title: "Apply Theme Colors", target: self, action: #selector(themeControlChanged))

        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Theme Mode:"), themeModePopup],
            [NSTextField(labelWithString: "Accent Hex:"), accentField],
            [NSTextField(labelWithString: "Background Hex:"), bgField],
            [NSTextField(labelWithString: "Foreground Hex:"), fgField],
            [NSTextField(labelWithString: "Selection Hex:"), selectionField],
            [NSView(), applyColorsBtn]
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 12
        grid.columnSpacing = 12
        grid.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(grid)

        NSLayoutConstraint.activate([
            grid.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            grid.topAnchor.constraint(equalTo: container.topAnchor, constant: 28),
            grid.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 24),
            grid.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -24)
        ])

        item.view = container
        return item
    }

    private func makeRawTOMLTab() -> NSTabViewItem {
        let item = NSTabViewItem(identifier: "toml")
        item.label = "config.toml (Live)"
        let container = NSView()

        tomlTextView.isEditable = true
        tomlTextView.isRichText = false
        tomlTextView.isAutomaticQuoteSubstitutionEnabled = false
        tomlTextView.isAutomaticDashSubstitutionEnabled = false
        tomlTextView.isVerticallyResizable = true
        tomlTextView.isHorizontallyResizable = false
        tomlTextView.minSize = NSSize(width: 0, height: 240)
        tomlTextView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tomlTextView.textContainer?.widthTracksTextView = true
        tomlTextView.font = VeloThemePalette.monoFont
        tomlTextView.autoresizingMask = [.width]

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.documentView = tomlTextView
        scroll.translatesAutoresizingMaskIntoConstraints = false

        tomlStatusLabel.font = VeloThemePalette.monoSmall
        tomlStatusLabel.textColor = .secondaryLabelColor

        let saveBtn = NSButton(title: "Validate & Save TOML", target: self, action: #selector(saveRawTOML))
        saveBtn.bezelStyle = .rounded

        let bar = NSStackView(views: [tomlStatusLabel, NSView(), saveBtn])
        bar.orientation = .horizontal
        bar.alignment = .centerY
        bar.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(scroll)
        container.addSubview(bar)

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -8),

            bar.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            bar.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            bar.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12)
        ])

        item.view = container
        return item
    }

    private func loadFields(from cfg: VeloConfig) {
        if let idx = KeymapProfile.allCases.firstIndex(of: cfg.keymapProfile) {
            keymapPopup.selectItem(at: idx)
        }
        if let idx = ReturnKeyAction.allCases.firstIndex(of: cfg.returnKeyAction) {
            returnPopup.selectItem(at: idx)
        }
        if let idx = RowDensity.allCases.firstIndex(of: cfg.density) {
            densityPopup.selectItem(at: idx)
        }
        showHiddenCheck.state = cfg.showHidden ? .on : .off
        autoPlayCheck.state = cfg.autoPlayPreviewMedia ? .on : .off
        previewWidthSlider.doubleValue = cfg.previewWidth
        previewWidthLabel.stringValue = "\(Int(cfg.previewWidth)) pt"

        if let idx = ThemeMode.allCases.firstIndex(of: cfg.theme.mode) {
            themeModePopup.selectItem(at: idx)
        }
        accentField.stringValue = cfg.theme.accentHex
        bgField.stringValue = cfg.theme.bgHex
        fgField.stringValue = cfg.theme.fgHex
        selectionField.stringValue = cfg.theme.selectionHex

        tomlTextView.string = cfg.toTOMLString()
        tomlStatusLabel.stringValue = "Synced with config.toml"
        tomlStatusLabel.textColor = .secondaryLabelColor
    }

    private func persistDraft() {
        do {
            try VeloConfigManager.shared.save(draftConfig)
            tomlTextView.string = draftConfig.toTOMLString()
            tomlStatusLabel.stringValue = "Saved to config.toml"
            tomlStatusLabel.textColor = .systemGreen
        } catch {
            tomlStatusLabel.stringValue = error.localizedDescription
            tomlStatusLabel.textColor = .systemRed
        }
    }

    @objc private func generalControlChanged() {
        if let raw = keymapPopup.selectedItem?.representedObject as? String,
           let prof = KeymapProfile(rawValue: raw) {
            draftConfig.keymapProfile = prof
        }
        if let raw = returnPopup.selectedItem?.representedObject as? String,
           let ret = ReturnKeyAction(rawValue: raw) {
            draftConfig.returnKeyAction = ret
        }
        if let raw = densityPopup.selectedItem?.representedObject as? String,
           let den = RowDensity(rawValue: raw) {
            draftConfig.density = den
        }
        draftConfig.showHidden = (showHiddenCheck.state == .on)
        draftConfig.autoPlayPreviewMedia = (autoPlayCheck.state == .on)
        persistDraft()
    }

    @objc private func previewSliderChanged() {
        let w = Double(Int(previewWidthSlider.doubleValue))
        previewWidthLabel.stringValue = "\(Int(w)) pt"
        draftConfig.previewWidth = w
        persistDraft()
    }

    @objc private func themeControlChanged() {
        if let raw = themeModePopup.selectedItem?.representedObject as? String,
           let mode = ThemeMode(rawValue: raw) {
            draftConfig.theme.mode = mode
        }
        draftConfig.theme.accentHex = accentField.stringValue
        draftConfig.theme.bgHex = bgField.stringValue
        draftConfig.theme.fgHex = fgField.stringValue
        draftConfig.theme.selectionHex = selectionField.stringValue
        persistDraft()
    }

    @objc private func saveRawTOML() {
        do {
            let parsed = try VeloConfig.fromTOML(tomlTextView.string)
            draftConfig = parsed
            try VeloConfigManager.shared.save(parsed)
            loadFields(from: parsed)
            tomlStatusLabel.stringValue = "Valid TOML — applied live"
            tomlStatusLabel.textColor = .systemGreen
        } catch {
            tomlStatusLabel.stringValue = error.localizedDescription
            tomlStatusLabel.textColor = .systemRed
        }
    }

    @objc private func revealConfigFile() {
        try? VeloConfigManager.shared.ensureDefaultConfigFileExists()
        NSWorkspace.shared.activateFileViewerSelecting([VeloConfigManager.shared.configFileURL])
    }

    @objc private func resetDefaults() {
        draftConfig = VeloConfig()
        loadFields(from: draftConfig)
        persistDraft()
    }
}
