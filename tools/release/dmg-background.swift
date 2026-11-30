// Dual Control: draws the DMG window's background (D29), tools/release/dmg/background.tiff. Run it only to change
// the picture, then commit the result; make-dmg.sh uses the committed file, so every image gets the same bytes:
//
//     /usr/bin/xcrun swift tools/release/dmg-background.swift tools/release/dmg/background.tiff
//
// Plain on purpose: a light background, an arrow from the app's icon to the Applications link, and one line of
// text. The positions match dmg-layout.swift (a 600 × 400 window, icon centres at x 150 and 450, y 190).
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

let width = 600
let height = 400
let iconY = 190.0
let text = "Drag Dual Control onto Applications to install it."

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("dmg-background: \(message)\n".utf8))
    exit(1)
}

guard CommandLine.arguments.count == 2 else { fail("usage: dmg-background.swift <out.tiff>") }
let out = URL(fileURLWithPath: CommandLine.arguments[1])

func gray(_ value: CGFloat) -> CGColor { CGColor(gray: value, alpha: 1) }

func draw(scale: Int) -> CGImage {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
        let context = CGContext(
            data: nil,
            width: width * scale,
            height: height * scale,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ),
        let font = CTFontCreateUIFontForLanguage(.system, 15, nil)
    else { fail("no drawing context") }
    context.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    // Top-left origin, as Finder places the icons.
    context.translateBy(x: 0, y: CGFloat(height))
    context.scaleBy(x: 1, y: -1)

    context.setFillColor(gray(0.96))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))

    // The arrow, between the two icons (128 points wide, centred at x 150 and 450).
    context.setStrokeColor(gray(0.6))
    context.setFillColor(gray(0.6))
    context.setLineWidth(6)
    context.setLineCap(.round)
    context.move(to: CGPoint(x: 236, y: iconY))
    context.addLine(to: CGPoint(x: 346, y: iconY))
    context.strokePath()
    context.move(to: CGPoint(x: 366, y: iconY))
    context.addLine(to: CGPoint(x: 342, y: iconY - 16))
    context.addLine(to: CGPoint(x: 342, y: iconY + 16))
    context.closePath()
    context.fillPath()

    // The line of text, centred under the icons' labels. Core Text draws with a bottom-left origin.
    let attributes: [NSAttributedString.Key: Any] = [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): gray(0.25),
    ]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    let bounds = CTLineGetBoundsWithOptions(line, [])
    context.saveGState()
    context.translateBy(x: (CGFloat(width) - bounds.width) / 2, y: 330)
    context.scaleBy(x: 1, y: -1)
    context.textPosition = .zero
    CTLineDraw(line, context)
    context.restoreGState()

    guard let image = context.makeImage() else { fail("the picture could not be made") }
    return image
}

// One TIFF with both sizes, 72 and 144 dpi, which Finder picks from by the screen.
guard let destination = CGImageDestinationCreateWithURL(out as CFURL, UTType.tiff.identifier as CFString, 2, nil)
else { fail("\(out.path) could not be written") }
for scale in [1, 2] {
    let dpi = 72 * scale
    let properties: [CFString: Any] = [
        kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi,
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 5],  // LZW
    ]
    CGImageDestinationAddImage(destination, draw(scale: scale), properties as CFDictionary)
}
guard CGImageDestinationFinalize(destination) else { fail("\(out.path) could not be written") }
print("wrote \(out.path)")
