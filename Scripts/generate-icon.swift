#!/usr/bin/env swift

import AppKit
import CoreGraphics
import Foundation
import SwiftUI

// Generates an original macOS 26 layered rounded-square icon (no text, no third-party logos),
// populates MacCleaner/Resources/Assets.xcassets/AppIcon.appiconset, and builds AppIcon.icns via sips + iconutil.

let rootDir = URL(filePath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath)
let resourcesDir = rootDir.appendingPathComponent("MacCleaner/Resources", isDirectory: true)
let xcassetsDir = resourcesDir.appendingPathComponent("Assets.xcassets", isDirectory: true)
let appIconSetDir = xcassetsDir.appendingPathComponent("AppIcon.appiconset", isDirectory: true)
let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("MacCleanerIconBuild-\(UUID().uuidString)", isDirectory: true)
let iconsetDir = tempDir.appendingPathComponent("AppIcon.iconset", isDirectory: true)
let masterPNG = tempDir.appendingPathComponent("master_1024.png")
let icnsOutput = resourcesDir.appendingPathComponent("AppIcon.icns")

try FileManager.default.createDirectory(at: appIconSetDir, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tempDir) }

func makeContinuousSquirclePath(in rect: CGRect, cornerRatio: CGFloat = 0.225) -> CGPath {
    let radius = min(rect.width, rect.height) * cornerRatio
    return SwiftUI.Path(
        roundedRect: rect,
        cornerSize: CGSize(width: radius, height: radius),
        style: .continuous
    ).cgPath
}

func makeSparklePath(center: CGPoint, radius: CGFloat, waist: CGFloat = 0.27) -> CGPath {
    // Symmetric 4-point concave star with smooth tapered tips.
    let path = CGMutablePath()
    let c = radius * waist

    let top = CGPoint(x: center.x, y: center.y + radius)
    let right = CGPoint(x: center.x + radius, y: center.y)
    let bottom = CGPoint(x: center.x, y: center.y - radius)
    let left = CGPoint(x: center.x - radius, y: center.y)

    path.move(to: top)
    path.addQuadCurve(to: right, control: CGPoint(x: center.x + c, y: center.y + c))
    path.addQuadCurve(to: bottom, control: CGPoint(x: center.x + c, y: center.y - c))
    path.addQuadCurve(to: left, control: CGPoint(x: center.x - c, y: center.y - c))
    path.addQuadCurve(to: top, control: CGPoint(x: center.x - c, y: center.y + c))
    path.closeSubpath()
    return path
}

func renderMasterIcon(size: Int, to url: URL) throws {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
        CGColor(colorSpace: colorSpace, components: [r, g, b, a])!
    }
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: size * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fatalError("Failed to create CGContext")
    }

    let s = CGFloat(size)
    ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let tileInset = s * (100.0 / 1024.0)
    let tileRect = CGRect(x: tileInset, y: tileInset, width: s - 2 * tileInset, height: s - 2 * tileInset)
    let tilePath = makeContinuousSquirclePath(in: tileRect)

    // 1. Ambient elevation shadow under the rounded-square tile
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.016),
        blur: s * 0.028,
        color: rgba(0.02, 0.08, 0.24, 0.36)
    )
    ctx.addPath(tilePath)
    ctx.setFillColor(rgba(0.07, 0.36, 0.88, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Base luminous layered ocean-to-cobalt gradient clipped to tile
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()

    let baseGradient = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            rgba(0.22, 0.69, 1.00, 1.0),
            rgba(0.07, 0.44, 0.96, 1.0),
            rgba(0.05, 0.24, 0.72, 1.0)
        ] as CFArray,
        locations: [0.0, 0.52, 1.0]
    )!
    ctx.drawLinearGradient(
        baseGradient,
        start: CGPoint(x: tileRect.midX, y: tileRect.maxY),
        end: CGPoint(x: tileRect.midX, y: tileRect.minY),
        options: []
    )

    // Radial top-left glass specular glow
    let topGlow = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            rgba(0.88, 0.96, 1.0, 0.36),
            rgba(0.88, 0.96, 1.0, 0.0)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawRadialGradient(
        topGlow,
        startCenter: CGPoint(x: tileRect.minX + tileRect.width * 0.34, y: tileRect.maxY - tileRect.height * 0.20),
        startRadius: 0,
        endCenter: CGPoint(x: tileRect.minX + tileRect.width * 0.34, y: tileRect.maxY - tileRect.height * 0.20),
        endRadius: tileRect.width * 0.72,
        options: []
    )

    // 3. Middle Liquid Glass layered ring / clean disc
    let center = CGPoint(x: tileRect.midX, y: tileRect.midY)
    let discRadius = tileRect.width * 0.325
    let discRect = CGRect(
        x: center.x - discRadius,
        y: center.y - discRadius,
        width: discRadius * 2,
        height: discRadius * 2
    )

    // Soft glass backdrop behind central disc
    ctx.saveGState()
    ctx.addEllipse(in: discRect)
    ctx.clip()
    let discGradient = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            rgba(1.0, 1.0, 1.0, 0.24),
            rgba(0.85, 0.94, 1.0, 0.09),
            rgba(0.70, 0.88, 1.0, 0.14)
        ] as CFArray,
        locations: [0.0, 0.6, 1.0]
    )!
    ctx.drawLinearGradient(
        discGradient,
        start: CGPoint(x: discRect.midX, y: discRect.maxY),
        end: CGPoint(x: discRect.midX, y: discRect.minY),
        options: []
    )
    ctx.restoreGState()

    // Specular rim around glass disc
    ctx.saveGState()
    ctx.addEllipse(in: discRect.insetBy(dx: s * 0.002, dy: s * 0.002))
    ctx.setLineWidth(s * 0.005)
    ctx.setStrokeColor(rgba(1.0, 1.0, 1.0, 0.42))
    ctx.strokePath()
    ctx.restoreGState()

    // 4. Foreground layered geometric sparkles (primary + accent)
    let primaryCenter = CGPoint(x: center.x - s * 0.028, y: center.y - s * 0.018)
    let primarySparkle = makeSparklePath(center: primaryCenter, radius: s * 0.215, waist: 0.215)

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.010),
        blur: s * 0.020,
        color: rgba(0.02, 0.10, 0.35, 0.34)
    )
    ctx.addPath(primarySparkle)
    ctx.setFillColor(rgba(1.0, 1.0, 1.0, 1.0))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(primarySparkle)
    ctx.clip()
    let sparkleGradient = CGGradient(
        colorsSpace: colorSpace,
        colors: [
            rgba(1.00, 1.00, 1.00, 1.0),
            rgba(0.89, 0.95, 1.00, 1.0)
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(
        sparkleGradient,
        start: CGPoint(x: primaryCenter.x, y: primaryCenter.y + s * 0.215),
        end: CGPoint(x: primaryCenter.x, y: primaryCenter.y - s * 0.215),
        options: []
    )
    ctx.restoreGState()

    // Accent secondary sparkle (upper-right)
    let accentCenter = CGPoint(x: center.x + s * 0.165, y: center.y + s * 0.165)
    let accentSparkle = makeSparklePath(center: accentCenter, radius: s * 0.074, waist: 0.225)
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -s * 0.006),
        blur: s * 0.012,
        color: rgba(0.02, 0.10, 0.35, 0.28)
    )
    ctx.addPath(accentSparkle)
    ctx.setFillColor(rgba(0.97, 0.99, 1.0, 0.96))
    ctx.fillPath()
    ctx.restoreGState()

    // Inner glass bezel around the whole squircle
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.setLineWidth(s * 0.008)
    ctx.setStrokeColor(rgba(1.0, 1.0, 1.0, 0.26))
    ctx.strokePath()
    ctx.restoreGState()

    ctx.restoreGState() // End tile clip

    guard let image = ctx.makeImage() else {
        fatalError("Failed to create CGImage")
    }
    let rep = NSBitmapImageRep(cgImage: image)
    rep.size = NSSize(width: size, height: size)
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG")
    }
    try pngData.write(to: url)
}

func runTool(_ executable: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(filePath: executable)
    process.arguments = arguments
    let stderr = Pipe()
    process.standardOutput = Pipe()
    process.standardError = stderr
    try process.run()
    let errData = stderr.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    if process.terminationStatus != 0 {
        let msg = String(data: errData, encoding: .utf8) ?? ""
        throw NSError(domain: "IconGen", code: Int(process.terminationStatus), userInfo: [
            NSLocalizedDescriptionKey: "\(executable) failed: \(msg)"
        ])
    }
}

try renderMasterIcon(size: 1024, to: masterPNG)

struct IconSpec {
    let filename: String
    let sizePt: String
    let scale: String
    let pixels: Int
}

let specs: [IconSpec] = [
    IconSpec(filename: "icon_16x16.png", sizePt: "16x16", scale: "1x", pixels: 16),
    IconSpec(filename: "icon_16x16@2x.png", sizePt: "16x16", scale: "2x", pixels: 32),
    IconSpec(filename: "icon_32x32.png", sizePt: "32x32", scale: "1x", pixels: 32),
    IconSpec(filename: "icon_32x32@2x.png", sizePt: "32x32", scale: "2x", pixels: 64),
    IconSpec(filename: "icon_128x128.png", sizePt: "128x128", scale: "1x", pixels: 128),
    IconSpec(filename: "icon_128x128@2x.png", sizePt: "128x128", scale: "2x", pixels: 256),
    IconSpec(filename: "icon_256x256.png", sizePt: "256x256", scale: "1x", pixels: 256),
    IconSpec(filename: "icon_256x256@2x.png", sizePt: "256x256", scale: "2x", pixels: 512),
    IconSpec(filename: "icon_512x512.png", sizePt: "512x512", scale: "1x", pixels: 512),
    IconSpec(filename: "icon_512x512@2x.png", sizePt: "512x512", scale: "2x", pixels: 1024)
]

for spec in specs {
    let iconsetTarget = iconsetDir.appendingPathComponent(spec.filename)
    let xcassetsTarget = appIconSetDir.appendingPathComponent(spec.filename)
    if spec.pixels == 1024 {
        try FileManager.default.copyItem(at: masterPNG, to: iconsetTarget)
    } else {
        try runTool("/usr/bin/sips", ["-z", "\(spec.pixels)", "\(spec.pixels)", masterPNG.path, "--out", iconsetTarget.path])
    }
    if FileManager.default.fileExists(atPath: xcassetsTarget.path) {
        try FileManager.default.removeItem(at: xcassetsTarget)
    }
    try FileManager.default.copyItem(at: iconsetTarget, to: xcassetsTarget)
}

// Write Assets.xcassets/Contents.json
let rootCatalogJSON = """
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
"""
try Data(rootCatalogJSON.utf8).write(to: xcassetsDir.appendingPathComponent("Contents.json"))

// Write AppIcon.appiconset/Contents.json
let imagesEntries = specs.map { spec in
    """
        {
          "filename" : "\(spec.filename)",
          "idiom" : "mac",
          "scale" : "\(spec.scale)",
          "size" : "\(spec.sizePt)"
        }
    """
}.joined(separator: ",\n")

let appIconJSON = """
{
  "images" : [
\(imagesEntries)
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
"""
try Data(appIconJSON.utf8).write(to: appIconSetDir.appendingPathComponent("Contents.json"))

// Build AppIcon.icns via iconutil
try runTool("/usr/bin/iconutil", ["-c", "icns", iconsetDir.path, "-o", icnsOutput.path])
print("Generated \(icnsOutput.path) and \(appIconSetDir.path)")
