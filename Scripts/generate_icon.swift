// 改编自 Caby 的 macOS 图标生成脚本。
import AppKit
import ImageIO

do {
    guard CommandLine.arguments.count == 2 else {
        throw CocoaError(.fileWriteInvalidFileName)
    }
    let output = URL(fileURLWithPath: CommandLine.arguments[1])
    let side: CGFloat = 1024
    let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
        let tile = NSBezierPath(roundedRect: NSRect(x: 104, y: 104, width: 816, height: 816), xRadius: 188, yRadius: 188)
        NSColor(srgbRed: 0.17, green: 0.23, blue: 0.30, alpha: 1).setFill()
        tile.fill()

        let root = NSPoint(x: 512, y: 660)
        let left = NSPoint(x: 352, y: 382)
        let right = NSPoint(x: 672, y: 382)
        let links = NSBezierPath()
        links.lineWidth = 34
        links.lineCapStyle = .round
        links.move(to: left)
        links.line(to: root)
        links.line(to: right)
        NSColor(srgbRed: 0.51, green: 0.65, blue: 0.71, alpha: 1).setStroke()
        links.stroke()

        for (center, radius) in [(root, 61.0), (left, 49.0), (right, 49.0)] {
            let node = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius,
                                                width: radius * 2, height: radius * 2))
            NSColor(srgbRed: 0.83, green: 0.93, blue: 0.93, alpha: 1).setFill()
            node.fill()
        }
        return true
    }
    guard let tiff = image.tiffRepresentation,
          let bitmap = NSBitmapImageRep(data: tiff),
          let source = bitmap.cgImage,
          let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let data = CFDataCreateMutable(nil, 0),
          let destination = CGImageDestinationCreateWithData(data, "com.apple.icns" as CFString, 10, nil)
    else { throw CocoaError(.fileWriteUnknown) }

    for size in [16, 32, 128, 256, 512] {
        for scale in [1, 2] {
            let pixels = size * scale
            guard let context = CGContext(
                data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { throw CocoaError(.fileWriteUnknown) }
            context.interpolationQuality = .high
            context.draw(source, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
            guard let representation = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
            let dpi = 72 * scale
            CGImageDestinationAddImage(destination, representation, [
                kCGImagePropertyDPIWidth: dpi,
                kCGImagePropertyDPIHeight: dpi,
            ] as CFDictionary)
        }
    }
    guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    try (data as Data).write(to: output)
} catch {
    FileHandle.standardError.write(Data("无法生成 micod 图标：\(error.localizedDescription)\n".utf8))
    exit(1)
}
