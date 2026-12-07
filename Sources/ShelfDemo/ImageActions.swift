import CoreImage
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// ImageIO-only operations: no NSImage focus, Retina points, or main-thread drawing.
/// Each operation produces a new, verified file and never overwrites its input.
// Reusing a context avoids rebuilding the render pipeline on every still image.
// Serialize these optional GPU renders; never share a context with live capture.
enum ShelfStillImageRender {
    private static let lock = NSLock()
    private static var context: CIContext?
    private static var releaseToken = UUID()
    private static var releaseWork: DispatchWorkItem?
    static func render(_ image: CIImage, extent: CGRect) -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        guard !Task.isCancelled else { return nil }
        releaseWork?.cancel()
        if context == nil { context = CIContext(options: [.cacheIntermediates: false]) }
        guard let context else { return nil }
        let token = UUID(); releaseToken = token
        defer {
            context.clearCaches()
            let work = DispatchWorkItem {
                lock.lock(); defer { lock.unlock() }
                guard releaseToken == token else { return }
                Self.context = nil; releaseWork = nil
            }
            releaseWork = work
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15, execute: work)
        }
        return context.createCGImage(image, from: extent)
    }
}

enum ImageActions {
    static func error(_ message: String) -> NSError {
        NSError(domain: "DropShelf.Image", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    static func orientedSize(of source: CGImageSource) -> ShelfPixelSize? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return [5, 6, 7, 8].contains(orientation)
            ? ShelfPixelSize(width: height, height: width)
            : ShelfPixelSize(width: width, height: height)
    }

    static func open(_ url: URL) throws -> CGImageSource {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else {
            throw error("Cannot decode \(url.lastPathComponent).")
        }
        return source
    }

    /// ImageIO applies EXIF orientation while downsampling. Exact pixel sizing
    /// is verified and a final high-quality draw handles rounding/upscaling.
    static func normalizedImage(_ source: CGImageSource, target: ShelfPixelSize) throws -> CGImage {
        guard target.isSafeToRender, let original = orientedSize(of: source) else {
            throw error("Image dimensions are invalid or exceed the 40 megapixel processing limit.")
        }
        let maxPixel = min(max(original.width, original.height), max(target.width, target.height))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw error("Image decoder could not render the pixels.")
        }
        if image.width == target.width && image.height == target.height { return image }
        guard let context = CGContext(data: nil, width: target.width, height: target.height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw error("Not enough memory to resize this image.")
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(target.width), height: CGFloat(target.height)))
        guard let result = context.makeImage() else { throw error("Could not render resized image.") }
        return result
    }

    static func fullImage(_ url: URL) throws -> CGImage {
        let source = try open(url)
        guard let size = orientedSize(of: source) else { throw error("Cannot read image dimensions.") }
        return try normalizedImage(source, target: size)
    }

    /// Conservative local sharpening; no invented detail or pixel enlargement.
    static func enhanced(_ image: CGImage, enabled: Bool, strength: Double = 0.45) throws -> CGImage {
        guard enabled, strength > 0 else { return image }
        guard ShelfPixelSize(width: image.width, height: image.height).isSafeToRender else { throw error("Image exceeds enhancement size limit.") }
        let input = CIImage(cgImage: image)
        let result = input.clampedToExtent().applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: max(0, min(1, strength))]).cropped(to: input.extent)
        guard let output = ShelfStillImageRender.render(result, extent: input.extent) else { throw error("Unable to enhance image.") }
        return output
    }

    static func enhance(url: URL, format: String, quality: Double, folder: URL, strength: Double = 0.45) throws -> URL {
        let source = try open(url)
        let type: UTType
        if format == "original" { type = originalFormat(source, url: url) }
        else if let selected = UTType(filenameExtension: format), [.png, .jpeg, .heic, .tiff].contains(selected) { type = selected }
        else { throw error("Unsupported output format.") }
        guard let size = orientedSize(of: source) else { throw error("Cannot read image dimensions.") }
        let image = try normalizedImage(source, target: size)
        return try write(try enhanced(image, enabled: true, strength: strength), source: url, suffix: " (enhanced)", type: type, folder: folder, properties: encodingProperties(type, quality))
    }

    static func encodingProperties(_ type: UTType, _ quality: Double) -> [CFString: Any]? {
        [.jpeg, .heic].contains(type) ? [kCGImageDestinationLossyCompressionQuality: max(0.1, min(1, quality))] : nil
    }

    private static func originalFormat(_ source: CGImageSource, url: URL) -> UTType {
        guard let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String),
              encoderIdentifiers.contains(type.identifier),
              type.preferredFilenameExtension != nil else { return .png }
        return type
    }

    static func resize(url: URL, width: Int, height: Int, allowEnlargement: Bool = false, folder: URL, enhance: Bool = false, quality: Double = 1, outputName: String? = nil) throws -> URL {
        let source = try open(url)
        guard let size = orientedSize(of: source),
              let target = size.fitted(maxWidth: width, maxHeight: height, allowEnlargement: allowEnlargement) else {
            throw error("Enter dimensions between 1 and 16000 pixels.")
        }
        let image = try enhanced(normalizedImage(source, target: target), enabled: enhance)
        let type = originalFormat(source, url: url)
        return try write(image, source: url, suffix: " (resized)", type: type, folder: folder, properties: encodingProperties(type, quality), outputName: outputName)
    }

    // ImageIO encoder availability is stable for the lifetime of this process.
    private static let encoderIdentifiers = Set(CGImageDestinationCopyTypeIdentifiers() as? [String] ?? [])
    private static let supportedConversionFormats: [(String, String)] = {
        let candidates = [("png", "PNG"), ("jpg", "JPEG"), ("heic", "HEIC"), ("tiff", "TIFF"), ("bmp", "BMP"), ("gif", "GIF (Still)"), ("webp", "WebP")]
        return candidates.filter { pair in
            guard let type = UTType(filenameExtension: pair.0) else { return false }
            return encoderIdentifiers.contains(type.identifier)
        }
    }()
    static func conversionFormats() -> [(String, String)] { supportedConversionFormats }
    static func convert(url: URL, format: String, folder: URL, quality: Double = 1, enhance: Bool = false, outputName: String? = nil) throws -> URL {
        guard conversionFormats().contains(where: { $0.0 == format }), let type = UTType(filenameExtension: format) else {
            throw error("This image encoder is unavailable on your Mac.")
        }
        let source = try open(url)
        // Do not silently discard animation or multipage content.
        guard CGImageSourceGetCount(source) == 1 else { throw error("Animated or multipage images require a dedicated conversion tool.") }
        guard let size = orientedSize(of: source) else { throw error("Cannot read image dimensions.") }
        let image = try enhanced(normalizedImage(source, target: size), enabled: enhance)
        return try write(image, source: url, suffix: " (converted)", type: type, folder: folder, properties: encodingProperties(type, quality), outputName: outputName)
    }

    static func compress(url: URL, quality: Double, folder: URL, enhance: Bool = false, outputName: String? = nil) throws -> URL {
        guard quality.isFinite, (0.1...1).contains(quality) else { throw error("Invalid image quality.") }
        let source = try open(url)
        guard CGImageSourceGetCount(source) == 1 else { throw error("Animated or multipage images are not compressed by this tool.") }
        guard let identifier = CGImageSourceGetType(source), let type = UTType(identifier as String),
              encoderIdentifiers.contains(type.identifier),
              let size = orientedSize(of: source), size.isSafeToRender,
              let originalBytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            throw error("Cannot safely compress this image in its original format.")
        }
        let lossy = type == .jpeg || type == .heic || type.identifier == "public.heif" || type.identifier == "org.webmproject.webp"
        guard lossy || type == .png || type == .tiff else { throw error("Compression is not supported for this image format.") }
        // No sharpening, scaling or format conversion. ImageIO preserves source orientation
        // and color/profile information using the original image source rather than a thumbnail.
        let ext = UTType(filenameExtension: url.pathExtension) == type ? url.pathExtension : (type.preferredFilenameExtension ?? "png")
        let final = try ActionOutputName.destination(folder: folder, name: outputName, fallback: url.deletingPathExtension().lastPathComponent + " (compressed)", extension: ext)
        let temp = ShelfWritableStorage.temporarySibling(of: final)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard let encoder = CGImageDestinationCreateWithURL(temp as CFURL, type.identifier as CFString, 1, nil) else { throw error("Cannot create the original-format encoder.") }
        var properties: [CFString: Any] = [:]
        if lossy { properties[kCGImageDestinationLossyCompressionQuality] = quality }
        if type == .tiff { properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFCompression: 5] }
        CGImageDestinationAddImageFromSource(encoder, source, 0, properties as CFDictionary)
        guard CGImageDestinationFinalize(encoder), let output = CGImageSourceCreateWithURL(temp as CFURL, nil),
              CGImageSourceGetCount(output) == 1, CGImageSourceGetType(output).map({ $0 as String }) == Optional(identifier as String),
              let pixels = orientedSize(of: output), pixels.width == size.width, pixels.height == size.height else { throw error("Compressed output could not be verified.") }
        guard let bytes = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes < originalBytes else { throw error("Already optimized at this quality. No larger copy was created.") }
        func orientation(_ s: CGImageSource) -> Int {
            let properties = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any]
            return (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        }
        guard orientation(source) == orientation(output), let after = CGImageSourceCreateImageAtIndex(output, 0, nil),
              let before = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw error("Image orientation or decoding changed. Original preserved.") }
        let alpha: (CGImage) -> Bool = { [.first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly].contains($0.alphaInfo) }
        // For alpha-bearing inputs, use only exact pixel-preserving compression. This is
        // deliberately conservative for HEIC/WebP encoders that can alter alpha samples.
        if !lossy || alpha(before) {
            guard identicalPixelStorage(before, after) else { throw error("The encoder cannot verify lossless pixels and transparency. Original preserved.") }
        }
        try FileManager.default.moveItem(at: temp, to: final)
        return final
    }

    private static func identicalPixelStorage(_ a: CGImage, _ b: CGImage) -> Bool {
        guard a.width == b.width, a.height == b.height, a.bitsPerComponent == b.bitsPerComponent,
              a.bitsPerPixel == b.bitsPerPixel, a.bitmapInfo == b.bitmapInfo,
              let ac = a.colorSpace, let bc = b.colorSpace, CFEqual(ac, bc),
              let ad = a.dataProvider?.data, let bd = b.dataProvider?.data,
              let ap = CFDataGetBytePtr(ad), let bp = CFDataGetBytePtr(bd) else { return false }
        let row = (a.width * a.bitsPerPixel + 7) / 8
        guard row <= a.bytesPerRow, row <= b.bytesPerRow,
              CFDataGetLength(ad) >= a.bytesPerRow * (a.height - 1) + row,
              CFDataGetLength(bd) >= b.bytesPerRow * (b.height - 1) + row else { return false }
        for y in 0..<a.height {
            if memcmp(ap.advanced(by: y * a.bytesPerRow), bp.advanced(by: y * b.bytesPerRow), row) != 0 { return false }
        }
        return true
    }

    static func removeMetadata(url: URL, folder: URL, outputName: String? = nil) throws -> URL {
        let source = try open(url)
        guard let size = orientedSize(of: source) else { throw error("Cannot read image dimensions.") }
        let image = try normalizedImage(source, target: size)
        return try write(image, source: url, suffix: " (no metadata)", type: originalFormat(source, url: url), folder: folder, outputName: outputName)
    }

    static func write(_ image: CGImage, source: URL, suffix: String, type: UTType,
                              folder: URL, properties: [CFString: Any]? = nil, outputName: String? = nil) throws -> URL {
        let ext = type.preferredFilenameExtension ?? "png"
        let final = try ActionOutputName.destination(folder: folder, name: outputName, fallback: source.deletingPathExtension().lastPathComponent + suffix, extension: ext)
        let temporary = ShelfWritableStorage.temporarySibling(of: final)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let encoder = CGImageDestinationCreateWithURL(temporary as CFURL, type.identifier as CFString, 1, nil) else {
            throw error("Cannot create the image encoder. Check the output folder and format.")
        }
        let encoded: CGImage
        if type == .jpeg, let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
            let rect = CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height))
            ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(rect); ctx.draw(image, in: rect)
            guard let flattened = ctx.makeImage() else { throw error("Cannot render JPEG output.") }; encoded = flattened
        } else { encoded = image }
        CGImageDestinationAddImage(encoder, encoded, properties as CFDictionary?)
        guard CGImageDestinationFinalize(encoder) else { throw error("The image encoder could not save the file.") }
        guard let verification = CGImageSourceCreateWithURL(temporary as CFURL, nil),
              let pixels = orientedSize(of: verification), pixels.width == image.width, pixels.height == image.height else {
            throw error("The generated file did not pass pixel-size verification.")
        }
        try FileManager.default.moveItem(at: temporary, to: final)
        return final
    }
}
