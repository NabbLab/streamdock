import AppKit
import CoreText
import Foundation

public enum KeyFaceRenderingError: LocalizedError {
    case bitmapCreationFailed
    case jpegEncodingFailed

    public var errorDescription: String? {
        switch self {
        case .bitmapCreationFailed: "Could not create a key-face bitmap."
        case .jpegEncodingFailed: "Could not encode a key face as JPEG."
        }
    }
}

@MainActor
public enum KeyFaceRenderer {
    public static func jpegData(
        for key: KeyConfiguration,
        baseDirectory: URL? = nil,
        size: Int = StreamDockProtocol.keyPixelSize,
        isActive: Bool = false,
        flashing: Bool = false
    ) throws -> Data {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: size,
            pixelsHigh: size,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            throw KeyFaceRenderingError.bitmapCreationFailed
        }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let bounds = NSRect(x: 0, y: 0, width: size, height: size)
        NSColor.black.setFill()
        bounds.fill()

        if let imagePath = key.image, !imagePath.isEmpty {
            let expanded = NSString(string: imagePath).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded, relativeTo: baseDirectory)
            if let image = NSImage(contentsOf: url) {
                image.draw(in: bounds, from: .zero, operation: .copy, fraction: 1)
            } else {
                drawGeneratedFace(key, in: bounds, isActive: isActive)
            }
        } else {
            drawGeneratedFace(key, in: bounds, isActive: isActive)
        }
        if isActive || flashing { drawIndicator(in: bounds, dotVisible: isActive, flashing: flashing) }
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()

        guard let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 1.0]) else {
            throw KeyFaceRenderingError.jpegEncodingFailed
        }
        return jpeg
    }

    private static func drawIndicator(in bounds: NSRect, dotVisible: Bool, flashing: Bool) {
        let ring = NSBezierPath(
            roundedRect: bounds.insetBy(dx: 3, dy: 3),
            xRadius: 7,
            yRadius: 7
        )
        NSColor.systemGreen.setStroke()
        ring.lineWidth = flashing && dotVisible ? 6 : 4
        ring.stroke()

        guard dotVisible else { return }
        let dot = NSBezierPath(ovalIn: NSRect(x: bounds.maxX - 14, y: bounds.maxY - 14, width: 8, height: 8))
        NSColor.systemGreen.setFill()
        dot.fill()
    }

    private static func drawGeneratedFace(_ key: KeyConfiguration, in bounds: NSRect, isActive: Bool) {
        let color = isActive ? (key.activeColor ?? key.color) : key.color
        let base = NSColor(hex: color) ?? NSColor(calibratedRed: 0.17, green: 0.24, blue: 0.31, alpha: 1)
        let top = base.blended(withFraction: 0.18, of: .white) ?? base
        let bottom = base.blended(withFraction: 0.24, of: .black) ?? base
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 8, yRadius: 8)
        NSGradient(starting: top, ending: bottom)?.draw(in: path, angle: -90)
        NSColor.white.withAlphaComponent(0.16).setStroke()
        path.lineWidth = 1
        path.stroke()

        let lines = KeyLabelLayout.lines(for: key.label, width: bounds.width - 8)
        let hasLabel = !lines.isEmpty
        if let symbol = KeyIcon.symbol(for: key),
           let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) {
            let iconSize: CGFloat = lines.count == 2 ? 24 : (hasLabel ? 28 : 34)
            let y: CGFloat = lines.count == 2 ? 34 : (hasLabel ? 25 : 15)
            let iconRect = NSRect(
                x: bounds.midX - iconSize / 2,
                y: y,
                width: iconSize,
                height: iconSize
            )
            let configured = image.withSymbolConfiguration(
                .init(pointSize: iconSize, weight: symbol == "minus" ? .light : .medium)
            ) ?? image
            let scale = iconSize / max(1, max(configured.size.width, configured.size.height))
            let fitted = iconRect.insetBy(
                dx: (iconSize - configured.size.width * scale) / 2,
                dy: (iconSize - configured.size.height * scale) / 2
            )
            configured.draw(in: fitted, from: .zero, operation: .sourceOver, fraction: 0.96)
        }

        if hasLabel {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            for (index, line) in lines.enumerated() {
                let text = NSAttributedString(string: line, attributes: [
                    .font: KeyLabelLayout.font,
                    .foregroundColor: NSColor.white,
                    .paragraphStyle: paragraph,
                ])
                let y = 7 + 12 * (lines.count - index - 1)
                text.draw(in: NSRect(x: 4, y: CGFloat(y), width: bounds.width - 8, height: 13))
            }
        }
    }
}

/// Break at the actual deck width even when the editor's tile is larger.
@MainActor
public enum KeyLabelLayout {
    public static let fontSize: CGFloat = 10
    static let font = NSFont.systemFont(ofSize: fontSize, weight: .semibold)

    public static func lines(for label: String, width: CGFloat = CGFloat(StreamDockProtocol.keyPixelSize - 8)) -> [String] {
        let text = label.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !text.isEmpty, width > 0 else { return [] }
        let source = text as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        let typesetter = CTTypesetterCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let firstCount = CTTypesetterSuggestLineBreak(typesetter, 0, Double(width))
        guard firstCount > 0 else { return [] }
        let first = source.substring(to: firstCount).trimmingCharacters(in: .whitespaces)
        var start = firstCount
        if start < source.length, source.character(at: start) == 32 { start += 1 }
        guard start < source.length else { return [first] }

        let secondCount = CTTypesetterSuggestClusterBreak(typesetter, start, Double(width))
        let second = source.substring(with: NSRange(location: start, length: secondCount))
        guard start + secondCount < source.length else { return [first, second] }

        // Keep as much of the last line as fits, without splitting a grapheme.
        var prefix = second.trimmingCharacters(in: .whitespaces)
        while !prefix.isEmpty, ((prefix + "…") as NSString).size(withAttributes: attributes).width > width {
            prefix.removeLast()
        }
        return [first, prefix.trimmingCharacters(in: .whitespaces) + "…"]
    }
}

public enum KeyIcon {
    public static let symbols = [
        "brightness": "sun.max.fill", "sun": "sun.max.fill",
        "bulb": "lightbulb.fill", "fan": "fan.ceiling.fill", "contrast": "circle.lefthalf.filled",
        "cycle": "arrow.triangle.2.circlepath", "dot": "circle.fill",
        "droplet": "drop.fill", "gear": "gearshape.fill", "lock": "lock.fill",
        "meter": "gauge.with.dots.needle.67percent", "minus": "minus",
        "monitor": "display", "moon": "moon.fill", "play": "play.fill",
        "plus": "plus", "power": "power", "refresh": "arrow.clockwise",
        "shortcut": "square.stack.3d.up.fill", "questionmark.circle": "questionmark.circle",
        "speaker.wave.2": "speaker.wave.2", "speaker.slash": "speaker.slash",
    ]

    public static func symbol(for key: KeyConfiguration) -> String? {
        if let icon = key.icon, !icon.isEmpty { return symbols[icon] ?? symbols["dot"] }
        return key.trigger.kind == .shortcut ? symbols["shortcut"] : nil
    }

    public static func editorSymbol(for key: KeyConfiguration) -> String? {
        key.trigger == .native(.mute) ? symbols["speaker.slash"] : symbol(for: key)
    }
}

private extension NSColor {
    convenience init?(hex: String) {
        let value = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard value.count == 6, let number = UInt64(value, radix: 16) else { return nil }
        self.init(
            calibratedRed: CGFloat((number >> 16) & 0xff) / 255,
            green: CGFloat((number >> 8) & 0xff) / 255,
            blue: CGFloat(number & 0xff) / 255,
            alpha: 1
        )
    }
}
