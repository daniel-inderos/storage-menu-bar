import AppKit

/// Draws the menu bar item without `contentTintColor`.
///
/// On modern macOS, setting `NSStatusBarButton.contentTintColor` paints the
/// status item black instead of the requested color (FB8530353), which is
/// unreadable on a dark wallpaper. Warning and critical states use a
/// non-template symbol and an attributed title in the warning color instead.
/// The normal state keeps a template image so AppKit can tint it for the
/// current menu bar.
enum StatusBarAppearance {
    private static let normalImage = symbol()
    private static let warningImage = symbol(color: .systemOrange)
    private static let criticalImage = symbol(color: .systemRed)

    static func color(for severity: StatusPresentation.Severity) -> NSColor? {
        switch severity {
        case .normal:
            return nil
        case .warning:
            return .systemOrange
        case .critical:
            return .systemRed
        }
    }

    static func image(for severity: StatusPresentation.Severity) -> NSImage? {
        switch severity {
        case .normal:
            return normalImage
        case .warning:
            return warningImage
        case .critical:
            return criticalImage
        }
    }

    static func attributedTitle(
        _ title: String,
        color: NSColor,
        font: NSFont
    ) -> NSAttributedString {
        NSAttributedString(string: title, attributes: [
            .foregroundColor: color,
            .font: font,
        ])
    }

    static func apply(
        to button: NSStatusBarButton,
        title: String,
        severity: StatusPresentation.Severity
    ) {
        let image = image(for: severity)
        if button.image !== image {
            button.image = image
        }

        guard let color = color(for: severity), !title.isEmpty else {
            // Clears the warning color left by an earlier attributed title.
            button.attributedTitle = NSAttributedString(string: "")
            button.title = title
            return
        }
        let font = button.font
            ?? NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        button.attributedTitle = attributedTitle(title, color: color, font: font)
    }

    private static func symbol(color: NSColor? = nil) -> NSImage? {
        guard let base = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: "Storage") else {
            return nil
        }
        guard let color else {
            base.isTemplate = true
            return base
        }
        let image = base.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [color]))
        image?.isTemplate = false
        return image
    }
}
