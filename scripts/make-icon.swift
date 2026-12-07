#!/usr/bin/env swift
// Regenerate the iconset from the DropShelf branding master.
import AppKit
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    fatalError("usage: make-icon.swift <output-iconset-dir>")
}
let outDir = URL(fileURLWithPath: arguments[1], isDirectory: true)
let masterURL = URL(fileURLWithPath: arguments[0]).standardizedFileURL
    .deletingLastPathComponent().appendingPathComponent("DropShelfIcon.png")
let source = try Data(contentsOf: masterURL)
guard let bitmap = NSBitmapImageRep(data: source), let image = bitmap.cgImage else {
    fatalError("Invalid DropShelf icon master")
}
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let renditions: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
]
for (name, pixels) in renditions {
    guard let context = CGContext(data: nil, width: pixels, height: pixels,
        bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        fatalError("Unable to allocate icon rendition")
    }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(pixels), height: CGFloat(pixels)))
    guard let rendered = context.makeImage(),
          let png = NSBitmapImageRep(cgImage: rendered).representation(using: .png, properties: [:]) else {
        fatalError("Unable to encode icon rendition")
    }
    try png.write(to: outDir.appendingPathComponent(name), options: .atomic)
}
