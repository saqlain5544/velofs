import AppKit

@MainActor
extension NSStackView {
    /// Lowers AppKit's default `.required` (1000) clipping-resistance priority on both axes so
    /// `NSStackView` instances inside `NSSplitViewController` children never lock split dividers.
    @discardableResult
    func veloAllowSplitResize() -> Self {
        setClippingResistancePriority(.defaultLow, for: .horizontal)
        setClippingResistancePriority(.defaultLow, for: .vertical)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return self
    }
}
