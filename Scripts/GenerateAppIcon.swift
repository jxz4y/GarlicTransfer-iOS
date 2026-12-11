import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Christmas artwork is the primary icon. Preserve Angel, Classic and
// Enhanced Garlic as alternates. iOS applies its own icon mask.
func render(_ source: String, to output: String, size: Int) {
    let input = URL(fileURLWithPath: source)
    let destination = URL(fileURLWithPath: output)
    guard let reader = CGImageSourceCreateWithURL(input as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(reader, 0, nil),
          let space = CGColorSpace(name: CGColorSpace.sRGB),
          let canvas = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                 bytesPerRow: 0, space: space,
                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
        fatalError("Cannot load or render icon: \(source)")
    }
    let rect = CGRect(x: 0, y: 0, width: CGFloat(size), height: CGFloat(size))
    canvas.setFillColor(red: 23.0/255, green: 38.0/255, blue: 54.0/255, alpha: 1)
    canvas.fill(rect)
    canvas.interpolationQuality = .high
    canvas.draw(image, in: rect)
    guard let rendered = canvas.makeImage(),
          let writer = CGImageDestinationCreateWithURL(destination as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fatalError("Cannot write icon: \(output)")
    }
    CGImageDestinationAddImage(writer, rendered, nil)
    guard CGImageDestinationFinalize(writer),
          let check = CGImageSourceCreateWithURL(destination as CFURL, nil),
          let png = CGImageSourceCreateImageAtIndex(check, 0, nil),
          png.width == size, png.height == size,
          [.none, .noneSkipFirst, .noneSkipLast].contains(png.alphaInfo) else {
        fatalError("Generated icon must be opaque and \(size) x \(size): \(output)")
    }
    print("Verified \(output): \(size) x \(size), opaque")
}

let assets = "App/Assets.xcassets/"
render("Branding/ChristmasGarlic.png", to: assets + "AppIcon.appiconset/AppIcon.png", size: 1024)
render("Branding/AngelGarlic.webp", to: assets + "AngelIcon.appiconset/AngelIcon.png", size: 1024)
render("Branding/ChristmasGarlic.png", to: assets + "ChristmasIconPreview.imageset/Preview.png", size: 144)
render("Branding/WindowsIcon.png", to: assets + "ClassicIcon.appiconset/ClassicIcon.png", size: 1024)
render("Branding/AngelGarlic.webp", to: assets + "AngelIconPreview.imageset/Preview.png", size: 144)
render("Branding/WindowsIcon.png", to: assets + "ClassicIconPreview.imageset/Preview.png", size: 144)
render("Branding/EnhancedGarlic.webp", to: assets + "EnhancedIcon.appiconset/EnhancedIcon.png", size: 1024)
render("Branding/EnhancedGarlic.webp", to: assets + "EnhancedIconPreview.imageset/Preview.png", size: 144)

// Explicit loose Home Screen files are retained alongside the asset catalogue
// for alternate-icon resolution after third-party IPA signing.
for (prefix, source) in [("GarlicChristmas", "Branding/ChristmasGarlic.png"),
                         ("GarlicAngel", "Branding/AngelGarlic.webp"),
                         ("GarlicClassic", "Branding/WindowsIcon.png"),
                         ("GarlicEnhanced", "Branding/EnhancedGarlic.webp")] {
    for (suffix, size) in [("60@2x", 120), ("60@3x", 180),
                           ("76@2x~ipad", 152), ("83_5@2x~ipad", 167)] {
        render(source, to: "App/Resources/" + prefix + suffix + ".png", size: size)
    }
}
