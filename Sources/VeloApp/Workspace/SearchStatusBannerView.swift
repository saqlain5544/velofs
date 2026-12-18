import AppKit
import Foundation
import VeloCoreSwift

public struct VeloSearchBannerState: Sendable {
    public let isActive: Bool
    public let isSearching: Bool
    public let isCrawling: Bool
    public let query: String
    public let rootDisplayName: String
    public let matchCount: Int
    public let indexedCount: UInt32
    public let contentFilesScanned: Int
    public let elapsedMs: Double?
    public let scopeHereOnly: Bool
    public let stages: [VeloPipeStageSummary]
    public let errorMessage: String?

    public static let inactive = VeloSearchBannerState(
        isActive: false,
        isSearching: false,
        isCrawling: false,
        query: "",
        rootDisplayName: "",
        matchCount: 0,
        indexedCount: 0,
        contentFilesScanned: 0,
        elapsedMs: nil,
        scopeHereOnly: false,
        stages: [],
        errorMessage: nil
    )

    public init(
        isActive: Bool,
        isSearching: Bool,
        isCrawling: Bool,
        query: String,
        rootDisplayName: String,
        matchCount: Int,
        indexedCount: UInt32,
        contentFilesScanned: Int,
        elapsedMs: Double?,
        scopeHereOnly: Bool,
        stages: [VeloPipeStageSummary],
        errorMessage: String?
    ) {
        self.isActive = isActive
        self.isSearching = isSearching
        self.isCrawling = isCrawling
        self.query = query
        self.rootDisplayName = rootDisplayName
        self.matchCount = matchCount
        self.indexedCount = indexedCount
        self.contentFilesScanned = contentFilesScanned
        self.elapsedMs = elapsedMs
        self.scopeHereOnly = scopeHereOnly
        self.stages = stages
        self.errorMessage = errorMessage
    }
}

/// Compact, animated live Search & Pipe feedback bar docked above the file viewport.
/// Displays a live spinner + animated progress bar while indexing/searching, live match & node
/// telemetry, a 1-click `Subtree | Here` scope toggle, and a `Clear` button.
@MainActor
public final class SearchStatusBannerView: NSView {
    public var onScopeChanged: ((_ hereOnly: Bool) -> Void)?
    public var onClearRequested: (() -> Void)?

    private let spinner = NSProgressIndicator()
    private let statusIcon = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let scopeSegment = NSSegmentedControl(
        labels: ["Subtree", "Here"],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let clearButton = NSButton(title: "Clear", target: nil, action: nil)
    private let progressBar = NSProgressIndicator()
    private let bottomBorder = NSBox()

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

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        statusIcon.imageScaling = .scaleProportionallyDown
        statusIcon.isHidden = true
        statusIcon.translatesAutoresizingMaskIntoConstraints = false

        let indicatorBox = NSView()
        indicatorBox.translatesAutoresizingMaskIntoConstraints = false
        indicatorBox.addSubview(spinner)
        indicatorBox.addSubview(statusIcon)

        statusLabel.font = VeloThemePalette.monoDigitSmall
        statusLabel.textColor = .labelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        scopeSegment.selectedSegment = 0
        scopeSegment.segmentStyle = .texturedRounded
        scopeSegment.controlSize = .mini
        scopeSegment.target = self
        scopeSegment.action = #selector(scopeChanged)
        scopeSegment.setContentHuggingPriority(.required, for: .horizontal)

        clearButton.bezelStyle = .inline
        clearButton.controlSize = .small
        clearButton.font = VeloThemePalette.uiSmall
        clearButton.target = self
        clearButton.action = #selector(clearPressed)
        clearButton.setContentHuggingPriority(.required, for: .horizontal)

        let row = NSStackView(views: [indicatorBox, statusLabel, scopeSegment, clearButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.veloAllowSplitResize()

        progressBar.style = .bar
        progressBar.controlSize = .mini
        progressBar.isIndeterminate = true
        progressBar.isDisplayedWhenStopped = false
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        bottomBorder.boxType = .separator
        bottomBorder.translatesAutoresizingMaskIntoConstraints = false

        addSubview(row)
        addSubview(progressBar)
        addSubview(bottomBorder)

        NSLayoutConstraint.activate([
            indicatorBox.widthAnchor.constraint(equalToConstant: 16),
            indicatorBox.heightAnchor.constraint(equalToConstant: 16),
            spinner.centerXAnchor.constraint(equalTo: indicatorBox.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: indicatorBox.centerYAnchor),
            statusIcon.centerXAnchor.constraint(equalTo: indicatorBox.centerXAnchor),
            statusIcon.centerYAnchor.constraint(equalTo: indicatorBox.centerYAnchor),
            statusIcon.widthAnchor.constraint(equalToConstant: 14),
            statusIcon.heightAnchor.constraint(equalToConstant: 14),

            row.topAnchor.constraint(equalTo: topAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.bottomAnchor.constraint(equalTo: bottomBorder.topAnchor),

            progressBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            progressBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            progressBar.bottomAnchor.constraint(equalTo: bottomBorder.topAnchor),
            progressBar.heightAnchor.constraint(equalToConstant: 2),

            bottomBorder.leadingAnchor.constraint(equalTo: leadingAnchor),
            bottomBorder.trailingAnchor.constraint(equalTo: trailingAnchor),
            bottomBorder.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        applyTheme(VeloThemeManager.shared.palette)
    }

    public func applyTheme(_ palette: VeloThemePalette) {
        layer?.backgroundColor = palette.elevatedSurface.cgColor
    }

    public func update(state: VeloSearchBannerState) {
        scopeSegment.selectedSegment = state.scopeHereOnly ? 1 : 0

        if let err = state.errorMessage, !err.isEmpty {
            spinner.stopAnimation(nil)
            progressBar.stopAnimation(nil)
            progressBar.isHidden = true
            statusIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Error")
            statusIcon.contentTintColor = .systemRed
            statusIcon.isHidden = false
            statusLabel.stringValue = "Query error: \(err)"
            statusLabel.textColor = .systemRed
            return
        }

        let scopeLabel = state.scopeHereOnly ? "in \(state.rootDisplayName) (folder)" : "recursively in \(state.rootDisplayName)"
        let countFmt = NumberFormatter.localizedString(from: NSNumber(value: state.indexedCount), number: .decimal)

        if state.isSearching || state.isCrawling {
            statusIcon.isHidden = true
            spinner.startAnimation(nil)
            progressBar.isHidden = false
            progressBar.startAnimation(nil)
            statusLabel.textColor = .labelColor

            if state.indexedCount > 0 {
                let msPart = state.elapsedMs.map { String(format: " · %.1f ms", $0) } ?? ""
                statusLabel.stringValue = "Searching \(scopeLabel)…  \(countFmt) items scanned · \(state.matchCount) match\(state.matchCount == 1 ? "" : "es")\(msPart)"
            } else {
                statusLabel.stringValue = "Searching \(scopeLabel) for \"\(state.query)\"…"
            }
        } else {
            spinner.stopAnimation(nil)
            progressBar.stopAnimation(nil)
            progressBar.isHidden = true
            statusIcon.image = NSImage(
                systemSymbolName: state.matchCount > 0 ? "checkmark.circle.fill" : "magnifyingglass.circle",
                accessibilityDescription: "Done"
            )
            statusIcon.contentTintColor = state.matchCount > 0 ? .systemGreen : .secondaryLabelColor
            statusIcon.isHidden = false
            statusLabel.textColor = .labelColor

            let msPart = state.elapsedMs.map { String(format: " · %.1f ms", $0) } ?? ""
            let contentPart = state.contentFilesScanned > 0 ? " · \(state.contentFilesScanned) files scanned" : ""
            statusLabel.stringValue = "\(state.matchCount) match\(state.matchCount == 1 ? "" : "es") \(scopeLabel) · \(countFmt) indexed\(contentPart)\(msPart)"
        }
    }

    @objc private func scopeChanged() {
        onScopeChanged?(scopeSegment.selectedSegment == 1)
    }

    @objc private func clearPressed() {
        onClearRequested?()
    }
}
