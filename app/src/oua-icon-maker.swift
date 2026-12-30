import Cocoa
import Foundation

// ==============================================================================
// oua-icon-maker — Native macOS placeholder icon generator for OUA v1.1+
//
// Renders an iOS-style offloaded app icon:
//   - Original app icon at 50% opacity (works for .app bundles, Asset Catalogs,
//     Catalyst/iOS apps via NSWorkspace, or raw .icns/.png files)
//   - OUA photorealistic cumulus cloud overlay at bottom-right with soft shadow
//   - Crisp Apple-blue circular download badge (↓) with white border ring
//
// Usage: oua-icon-maker <input-app-or-icns> <cloud-overlay.png> <output.icns>
// ==============================================================================

guard CommandLine.arguments.count == 4 else {
    fputs("Usage: oua-icon-maker <input-app-or-icns> <cloud-overlay.png> <output.icns>\n", stderr)
    exit(1)
}

let inputPath = CommandLine.arguments[1]
let cloudPath = CommandLine.arguments[2]
let outputPath = CommandLine.arguments[3]

guard let cloudImage = NSImage(contentsOfFile: cloudPath) else {
    fputs("Error: could not load cloud overlay at \(cloudPath)\n", stderr)
    exit(1)
}

let fm = FileManager.default
var isDir: ObjCBool = false
let exists = fm.fileExists(atPath: inputPath, isDirectory: &isDir)
guard exists else {
    fputs("Error: input path does not exist: \(inputPath)\n", stderr)
    exit(1)
}

let origIcon: NSImage
if !isDir.boolValue {
    guard let loaded = NSImage(contentsOfFile: inputPath) else {
        fputs("Error: could not load image file at \(inputPath)\n", stderr)
        exit(1)
    }
    origIcon = loaded
} else {
    origIcon = NSWorkspace.shared.icon(forFile: inputPath)
}
let tmpBase = fm.temporaryDirectory.appendingPathComponent("oua-iconset-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)")
let iconsetDir = tmpBase.appendingPathComponent("PlaceholderIcon.iconset")

defer {
    try? fm.removeItem(at: tmpBase)
}

do {
    try fm.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
} catch {
    fputs("Error creating iconset directory: \(error)\n", stderr)
    exit(1)
}

let cloudSize = cloudImage.size
let cloudAspect = (cloudSize.width > 0) ? (cloudSize.height / cloudSize.width) : 0.62

let sizes: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png")
]

for (px, filename) in sizes {
    let size = CGFloat(px)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        continue
    }

    NSGraphicsContext.saveGraphicsState()
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else {
        NSGraphicsContext.restoreGraphicsState()
        continue
    }
    ctx.imageInterpolation = .high
    NSGraphicsContext.current = ctx

    // 1. Draw original icon at 50% opacity (iOS-style offloaded look)
    let iconRect = NSRect(x: 0, y: 0, width: size, height: size)
    origIcon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 0.50)

    // 2. Draw OUA photorealistic cumulus cloud centered across the lower base (Option B)
    let targetW = size * 0.84
    let targetH = targetW * cloudAspect
    let cloudRect = NSRect(
        x: (size - targetW) / 2.0,
        y: size * 0.05,
        width: targetW,
        height: targetH
    )

    NSGraphicsContext.saveGraphicsState()
    let cloudShadow = NSShadow()
    cloudShadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.44)
    cloudShadow.shadowBlurRadius = max(1.0, size * 0.045)
    cloudShadow.shadowOffset = NSSize(width: 0, height: -size * 0.015)
    cloudShadow.set()
    cloudImage.draw(in: cloudRect, from: .zero, operation: .sourceOver, fraction: 0.98)
    NSGraphicsContext.restoreGraphicsState()

    // 3. Draw crisp Apple-blue circular download badge (↓) tucked at bottom-right (Option C badge)
    let pillD = size * 0.23
    let pillRect = NSRect(
        x: size - pillD - size * 0.055,
        y: size * 0.045,
        width: pillD,
        height: pillD
    )

    NSGraphicsContext.saveGraphicsState()
    let pillShadow = NSShadow()
    pillShadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.36)
    pillShadow.shadowBlurRadius = max(0.8, size * 0.025)
    pillShadow.shadowOffset = NSSize(width: 0, height: -size * 0.01)
    pillShadow.set()
    NSColor(calibratedRed: 0.0, green: 0.443, blue: 0.89, alpha: 1.0).setFill()
    NSBezierPath(ovalIn: pillRect).fill()
    NSGraphicsContext.restoreGraphicsState()

    if px >= 32 {
        NSColor.white.withAlphaComponent(0.92).setStroke()
        let ringWidth = max(0.8, size * 0.012)
        let ring = NSBezierPath(ovalIn: pillRect.insetBy(dx: ringWidth * 0.6, dy: ringWidth * 0.6))
        ring.lineWidth = ringWidth
        ring.stroke()
    }

    // Crisp vector down arrow drawn directly with NSBezierPath (consistent at every resolution)
    NSGraphicsContext.saveGraphicsState()
    let cx = pillRect.midX
    let cy = pillRect.midY
    let r = pillD * 0.25
    let strokeW = max(1.1, pillD * 0.13)

    let arrow = NSBezierPath()
    arrow.lineWidth = strokeW
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    // Vertical stem
    arrow.move(to: NSPoint(x: cx, y: cy + r * 0.95))
    arrow.line(to: NSPoint(x: cx, y: cy - r * 0.85))
    // Chevron head
    arrow.move(to: NSPoint(x: cx - r * 0.82, y: cy - r * 0.12))
    arrow.line(to: NSPoint(x: cx, y: cy - r * 0.92))
    arrow.line(to: NSPoint(x: cx + r * 0.82, y: cy - r * 0.12))

    NSColor.white.setStroke()
    arrow.stroke()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.restoreGraphicsState()

    if let pngData = rep.representation(using: .png, properties: [:]) {
        let outFile = iconsetDir.appendingPathComponent(filename)
        try? pngData.write(to: outFile)
    }
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetDir.path, "-o", outputPath]
do {
    try proc.run()
    proc.waitUntilExit()
    if proc.terminationStatus != 0 {
        fputs("Error: iconutil exited with status \(proc.terminationStatus)\n", stderr)
        exit(proc.terminationStatus)
    }
} catch {
    fputs("Error running iconutil: \(error)\n", stderr)
    exit(1)
}
