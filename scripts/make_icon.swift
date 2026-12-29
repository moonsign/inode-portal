#!/usr/bin/env swift
import AppKit
import Foundation

let outputDirectory = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset", isDirectory: true)
try? FileManager.default.removeItem(at: outputDirectory)
try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

func makeIcon(size: Int) -> Data? {
    let s = CGFloat(size)
    let image = NSImage(size: NSSize(width: s, height: s))
    image.lockFocus()
    guard let context = NSGraphicsContext.current else { image.unlockFocus(); return nil }
    context.imageInterpolation = .high

    let inset = s * 0.055
    let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = s * 0.225
    let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    let gradient = NSGradient(starting: NSColor(calibratedRed: 0.20, green: 0.49, blue: 0.99, alpha: 1.0),
                              ending: NSColor(calibratedRed: 0.04, green: 0.22, blue: 0.62, alpha: 1.0))!
    gradient.draw(in: shape, angle: -45)

    // Subtle inner highlight ring.
    NSColor.white.withAlphaComponent(0.16).setStroke()
    let ring = NSBezierPath(roundedRect: rect.insetBy(dx: s * 0.018, dy: s * 0.018), xRadius: radius * 0.88, yRadius: radius * 0.88)
    ring.lineWidth = max(1, s * 0.012)
    ring.stroke()

    // Padlock body.
    let bodyWidth = s * 0.44
    let bodyHeight = s * 0.34
    let bodyX = (s - bodyWidth) / 2
    let bodyY = s * 0.215
    let bodyRect = NSRect(x: bodyX, y: bodyY, width: bodyWidth, height: bodyHeight)
    let body = NSBezierPath(roundedRect: bodyRect, xRadius: s * 0.075, yRadius: s * 0.075)
    NSColor.white.setFill()
    body.fill()

    // Padlock shackle.
    let shackle = NSBezierPath()
    let shackleRadius = s * 0.135
    let shackleCenterY = s * 0.555
    shackle.appendArc(withCenter: NSPoint(x: s / 2, y: shackleCenterY), radius: shackleRadius, startAngle: 0, endAngle: 180, clockwise: false)
    shackle.lineWidth = s * 0.068
    shackle.lineCapStyle = .round
    NSColor.white.setStroke()
    shackle.stroke()
    let left = NSBezierPath()
    left.move(to: NSPoint(x: s / 2 - shackleRadius, y: shackleCenterY))
    left.line(to: NSPoint(x: s / 2 - shackleRadius, y: s * 0.52))
    left.lineWidth = s * 0.068
    left.lineCapStyle = .butt
    left.stroke()
    let right = NSBezierPath()
    right.move(to: NSPoint(x: s / 2 + shackleRadius, y: shackleCenterY))
    right.line(to: NSPoint(x: s / 2 + shackleRadius, y: s * 0.52))
    right.lineWidth = s * 0.068
    right.lineCapStyle = .butt
    right.stroke()

    // Keyhole.
    NSColor(calibratedRed: 0.06, green: 0.27, blue: 0.70, alpha: 1.0).setFill()
    let hole = NSBezierPath(ovalIn: NSRect(x: s / 2 - s * 0.035, y: s * 0.36, width: s * 0.07, height: s * 0.07))
    hole.fill()
    let stem = NSBezierPath(roundedRect: NSRect(x: s / 2 - s * 0.018, y: s * 0.285, width: s * 0.036, height: s * 0.10), xRadius: s * 0.015, yRadius: s * 0.015)
    stem.fill()

    image.unlockFocus()
    guard let tiff = image.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff) else { return nil }
    // Match the exact pixel dimensions instead of points.
    rep.size = NSSize(width: size, height: size)
    return rep.representation(using: .png, properties: [:])
}

let entries: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (name, size) in entries {
    guard let data = makeIcon(size: size) else {
        fputs("Failed to render \(name)\n", stderr)
        exit(1)
    }
    try data.write(to: outputDirectory.appendingPathComponent(name))
}
print("Wrote iconset to \(outputDirectory.path)")
