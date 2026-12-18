import AppKit
import Foundation
import VeloCoreSwift

@MainActor
public final class StatusChordBarView: NSView {
    private let modeBadge = NSTextField(labelWithString: "NORMAL")
    private let profileBadge = NSTextField(labelWithString: "macOS Pro")
    private let hintsLabel = NSTextField(labelWithString: "")
    private let selectionLabel = NSTextField(labelWithString: "0 items")
    private let telemetryLabel = NSTextField(labelWithString: "Ready")
    private let topBorder = NSBox()

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupUI()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupUI() {
        wantsLayer = true

        topBorder.boxType = .separator
        topBorder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(topBorder)

        modeBadge.font = VeloThemePalette.monoDigitSmall
        modeBadge.alignment = .center
        modeBadge.wantsLayer = true
        modeBadge.layer?.cornerRadius = 4
        modeBadge.setContentHuggingPriority(.required, for: .horizontal)

        profileBadge.font = VeloThemePalette.uiSmall
        profileBadge.textColor = .secondaryLabelColor
        profileBadge.setContentHuggingPriority(.required, for: .horizontal)

        hintsLabel.font = VeloThemePalette.monoSmall
        hintsLabel.textColor = .labelColor
        hintsLabel.lineBreakMode = .byTruncatingTail
        hintsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        selectionLabel.font = VeloThemePalette.monoDigitSmall
        selectionLabel.textColor = .secondaryLabelColor
        selectionLabel.alignment = .right
        selectionLabel.setContentHuggingPriority(.required, for: .horizontal)

        telemetryLabel.font = VeloThemePalette.monoDigitSmall
        telemetryLabel.textColor = .tertiaryLabelColor
        telemetryLabel.alignment = .right
        telemetryLabel.setContentHuggingPriority(.required, for: .horizontal)

        let stack = NSStackView(views: [
            modeBadge,
            profileBadge,
            hintsLabel,
            NSView(),
            selectionLabel,
            telemetryLabel
        ])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            topBorder.topAnchor.constraint(equalTo: topAnchor),
            topBorder.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBorder.trailingAnchor.constraint(equalTo: trailingAnchor),
            modeBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 62),
            stack.topAnchor.constraint(equalTo: topBorder.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        applyTheme(VeloThemeManager.shared.palette)
        updateMode(.normal, profile: VeloConfigManager.shared.config.keymapProfile)
    }

    public func applyTheme(_ palette: VeloThemePalette) {
        layer?.backgroundColor = palette.surface.cgColor
        profileBadge.textColor = palette.secondaryForeground
        selectionLabel.textColor = palette.secondaryForeground
        telemetryLabel.textColor = palette.secondaryForeground
    }

    public func updateMode(_ mode: VeloInputMode, profile: KeymapProfile) {
        modeBadge.stringValue = " \(mode.rawValue) "
        profileBadge.stringValue = profile.displayName

        let badgeColor: NSColor
        switch mode {
        case .normal: badgeColor = .systemBlue.withAlphaComponent(0.22)
        case .fuzzy:  badgeColor = .systemPurple.withAlphaComponent(0.28)
        case .select: badgeColor = .systemOrange.withAlphaComponent(0.28)
        case .rename: badgeColor = .systemGreen.withAlphaComponent(0.28)
        }
        modeBadge.layer?.backgroundColor = badgeColor.cgColor
        modeBadge.textColor = .labelColor
    }

    public func updateChordHints(prefix: String, hints: [KeyChordHint]) {
        if prefix.isEmpty || hints.isEmpty {
            hintsLabel.stringValue = ""
            return
        }
        let summary = hints.prefix(6).map { "\(prefix)\($0.key): \($0.label)" }.joined(separator: "   ")
        hintsLabel.stringValue = "which-key [\(prefix)]  \(summary)"
    }

    public func updateStatusMessage(_ message: String) {
        hintsLabel.stringValue = message
    }

    public func updateSelectionStats(
        totalItems: Int,
        selectedCount: Int,
        selectedBytes: UInt64,
        indexedCount: UInt32,
        fuzzyMs: Double?
    ) {
        if selectedCount > 0 {
            let sizeStr = BrowserFormatting.formatBytes(selectedBytes)
            selectionLabel.stringValue = "\(selectedCount) selected (\(sizeStr)) · \(totalItems) items"
        } else {
            selectionLabel.stringValue = "\(totalItems) items"
        }

        if let fuzzyMs {
            telemetryLabel.stringValue = String(format: "%u indexed · Fuzzy %.1f ms", indexedCount, fuzzyMs)
        } else {
            telemetryLabel.stringValue = "\(indexedCount) indexed"
        }
    }
}
