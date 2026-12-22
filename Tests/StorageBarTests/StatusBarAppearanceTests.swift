import AppKit
import XCTest
@testable import StorageBar

final class StatusBarAppearanceTests: XCTestCase {
    func testWarningAndCriticalColorsAreSet() {
        XCTAssertNil(StatusBarAppearance.color(for: .normal))
        XCTAssertEqual(StatusBarAppearance.color(for: .warning), .systemOrange)
        XCTAssertEqual(StatusBarAppearance.color(for: .critical), .systemRed)
    }

    func testTemplateImageIsMarkedAsTemplate() {
        let image = StatusBarAppearance.image(for: .normal)
        XCTAssertNotNil(image)
        XCTAssertEqual(image?.isTemplate, true)
    }

    func testWarningImageIsOrangeRatherThanBlack() throws {
        try assertColoredImage(
            StatusBarAppearance.image(for: .warning),
            matches: .systemOrange
        )
    }

    func testCriticalImageIsRedRatherThanBlack() throws {
        try assertColoredImage(
            StatusBarAppearance.image(for: .critical),
            matches: .systemRed
        )
    }

    func testWarningImageKeepsNormalSize() {
        let normal = StatusBarAppearance.image(for: .normal)?.size
        XCTAssertNotNil(normal)
        XCTAssertEqual(StatusBarAppearance.image(for: .warning)?.size, normal)
        XCTAssertEqual(StatusBarAppearance.image(for: .critical)?.size, normal)
    }

    func testAttributedTitleUsesWarningColor() {
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        let title = StatusBarAppearance.attributedTitle(" 12.0 GB", color: .systemOrange, font: font)
        let color = title.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        XCTAssertEqual(color, .systemOrange)
        XCTAssertEqual(title.string, " 12.0 GB")
    }

    private func assertColoredImage(_ image: NSImage?, matches expected: NSColor) throws {
        let image = try XCTUnwrap(image)
        XCTAssertFalse(image.isTemplate)

        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else {
            return XCTFail("Could not read colored status image pixels")
        }

        var sampled = 0
        var matched = 0
        var black = 0
        let expectedRGB = expected.usingColorSpace(.deviceRGB) ?? expected

        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide {
                guard let pixel = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                guard pixel.alphaComponent > 0.6 else { continue }
                sampled += 1
                if pixel.redComponent < 0.15, pixel.greenComponent < 0.15, pixel.blueComponent < 0.15 {
                    black += 1
                }
                if abs(pixel.redComponent - expectedRGB.redComponent) < 0.25,
                   abs(pixel.greenComponent - expectedRGB.greenComponent) < 0.25,
                   abs(pixel.blueComponent - expectedRGB.blueComponent) < 0.25 {
                    matched += 1
                }
            }
        }

        XCTAssertGreaterThan(sampled, 10, "Expected opaque pixels in the status image")
        XCTAssertEqual(black, 0, "Warning image should not contain black pixels")
        XCTAssertGreaterThan(
            Double(matched) / Double(sampled),
            0.7,
            "Most opaque pixels should match the warning color"
        )
    }
}
