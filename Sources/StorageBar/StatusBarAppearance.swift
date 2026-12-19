import AppKit

/// Draws the menu bar item without `contentTintColor`.
///
/// On modern macOS, setting `NSStatusBarButton.contentTintColor` paints the
/// status item black instead of the requested color (FB8530353). That is
/// especially hard to see on a dark wallpaper, where neighboring items stay
/// white. Warning and critical states therefore bake orange/red into a
/// non-template image and an attributed title. The normal state keeps a
/// template image so AppKit can tint it for the current menu bar.
enum StatusBarAppearance {
    static let symbolName = "internaldrive"
    static let accessibilityDescription = "Storage"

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

    static func templateImage() -> NSImage? {
        let image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: accessibilityDescription
        )
        image?.isTemplate = true
        return image
    }

    /// Non-template image with the warning color already drawn into the pixels.
    static func coloredImage(
        color: NSColor,
        appearance: NSAppearance = NSAppearance.currentDrawing()
    ) -> NSImage? {
        var rendered: NSImage?
        appearance.performAsCurrentDrawingAppearance {
            rendered = renderColoredImage(color: color)
        }
        return rendered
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
        // Never leave a tint behind: a non-nil value is what turns the item black.
        button.contentTintColor = nil

        let font = button.font
            ?? NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)

        guard let color = color(for: severity) else {
            button.image = templateImage()
            button.attributedTitle = NSAttributedString(string: "")
            button.title = title
            return
        }

        button.image = coloredImage(color: color, appearance: button.effectiveAppearance)
            ?? templateImage()
        if title.isEmpty {
            button.attributedTitle = NSAttributedString(string: "")
            button.title = ""
        } else {
            button.attributedTitle = attributedTitle(title, color: color, font: font)
        }
    }

    private static func renderColoredImage(color: NSColor) -> NSImage? {
        guard let base = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: accessibilityDescription
        ) else { return nil }

        let sizeConfig = NSImage.SymbolConfiguration(
            pointSize: NSFont.smallSystemFontSize,
            weight: .regular
        )
        let symbol = base.withSymbolConfiguration(sizeConfig) ?? base
        let size = symbol.size
        guard size.width > 0, size.height > 0 else { return nil }

        let scale: CGFloat = 2
        let pixelsWide = max(1, Int(ceil(size.width * scale)))
        let pixelsHigh = max(1, Int(ceil(size.height * scale)))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelsWide,
            pixelsHigh: pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = size

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let rect = NSRect(origin: .zero, size: size)
        symbol.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        color.set()
        rect.fill(using: .sourceAtop)
        NSGraphicsContext.restoreGraphicsState()

        let image = NSImage(size: size)
        image.addRepresentation(rep)
        image.isTemplate = false
        image.accessibilityDescription = accessibilityDescription
        return image
    }
}
