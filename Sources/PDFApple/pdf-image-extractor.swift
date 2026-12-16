import CoreGraphics
import Foundation
import ImageIO
import IO
import Readers

public enum PDFImageFormat: String, Sendable, CaseIterable {
    /// The stream's own DCT (JPEG) bytes, unchanged.
    case jpeg
    /// The stream's own JPX (JPEG 2000) bytes, unchanged.
    case jpeg2000
    /// Decoded samples re-encoded losslessly, with SMask or stencil Mask as alpha.
    case png

    public var fileExtension: String {
        switch self {
        case .jpeg: "jpg"
        case .jpeg2000: "jp2"
        case .png: "png"
        }
    }
}

/// One image XObject. An image drawn on several pages, or stored twice with
/// identical bytes, is reported once with every page it appears on.
public struct PDFEmbeddedImage: Sendable {
    /// Resource path on the first page it was found, e.g. `Im0` or `Fm1/Im3`.
    public let name: String
    public let pageIndices: [Int]
    public let width: Int
    public let height: Int
    public let bitsPerComponent: Int
    public let colorSpace: String
    /// The image has an SMask or Mask entry.
    public let hasMask: Bool
    /// The mask became the PNG's alpha channel; false for colour-key masks
    /// and masks that could not be decoded.
    public let maskApplied: Bool
    public let format: PDFImageFormat
    public let data: Data
    public let fingerprint: ContentFingerprint
}

/// An image XObject that was found but could not be exported.
public struct PDFSkippedImage: Sendable {
    public let name: String
    public let pageIndex: Int
    public let reason: String
}

public struct PDFImageExtraction: Sendable {
    public let sourceFingerprint: ContentFingerprint
    public let images: [PDFEmbeddedImage]
    public let skipped: [PDFSkippedImage]
}

/// Exports image XObjects from page resources, including those inside form
/// XObjects. Inline images (BI…EI in content streams) are not covered.
public struct PDFImageExtractor: Sendable {
    public init() {}

    public func extract(
        _ url: URL,
        pages: [Int]? = nil
    ) throws -> PDFImageExtraction {
        try extract(DataFileReader(url).read().data, pages: pages)
    }

    /// Zero-based page indices in order, or every page.
    public func extract(
        _ data: Data,
        pages: [Int]? = nil
    ) throws -> PDFImageExtraction {
        let document = try PDFPageRenderer.document(data)
        var collector = Collector()
        for index in pages ?? Array(0..<document.numberOfPages) {
            guard index >= 0, let page = document.page(at: index + 1) else {
                throw PDFRenderError.missing_page(index)
            }
            guard let pageDictionary = page.dictionary,
                  let resources = PDFObjects.dictionary(pageDictionary, "Resources") else {
                continue
            }
            var visited = Set<Int>()
            collector.walk(resources: resources, prefix: "", pageIndex: index, visited: &visited)
        }
        return PDFImageExtraction(
            sourceFingerprint: .fingerprint(for: data),
            images: collector.images,
            skipped: collector.skipped
        )
    }
}

private struct Collector {
    var images: [PDFEmbeddedImage] = []
    var skipped: [PDFSkippedImage] = []
    private var byStream: [Int: Int] = [:]
    private var byFingerprint: [ContentFingerprint: Int] = [:]

    mutating func walk(
        resources: CGPDFDictionaryRef,
        prefix: String,
        pageIndex: Int,
        visited: inout Set<Int>
    ) {
        guard let xobjects = PDFObjects.dictionary(resources, "XObject") else {
            return
        }
        for (name, object) in PDFObjects.entries(xobjects) {
            var stream: CGPDFStreamRef?
            guard CGPDFObjectGetValue(object, .stream, &stream), let stream,
                  let dictionary = CGPDFStreamGetDictionary(stream) else {
                continue
            }
            let identity = unsafeBitCast(stream, to: Int.self)
            // Within a page an XObject counts once, however often it is drawn.
            guard visited.insert(identity).inserted else { continue }
            let path = prefix + name

            switch PDFObjects.name(dictionary, "Subtype") {
            case "Form":
                if let nested = PDFObjects.dictionary(dictionary, "Resources") {
                    walk(resources: nested, prefix: path + "/", pageIndex: pageIndex, visited: &visited)
                }
            case "Image":
                if let existing = byStream[identity] {
                    record(page: pageIndex, at: existing)
                    continue
                }
                switch PDFImageDecoder.export(stream: stream, dictionary: dictionary, resources: resources) {
                case .success(let exported):
                    let fingerprint = ContentFingerprint.fingerprint(for: exported.data)
                    if let existing = byFingerprint[fingerprint] {
                        byStream[identity] = existing
                        record(page: pageIndex, at: existing)
                        continue
                    }
                    byStream[identity] = images.count
                    byFingerprint[fingerprint] = images.count
                    images.append(PDFEmbeddedImage(
                        name: path,
                        pageIndices: [pageIndex],
                        width: exported.width,
                        height: exported.height,
                        bitsPerComponent: exported.bitsPerComponent,
                        colorSpace: exported.colorSpace,
                        hasMask: exported.hasMask,
                        maskApplied: exported.maskApplied,
                        format: exported.format,
                        data: exported.data,
                        fingerprint: fingerprint
                    ))
                case .failure(let failure):
                    skipped.append(PDFSkippedImage(name: path, pageIndex: pageIndex, reason: failure.reason))
                }
            default:
                continue
            }
        }
    }

    private mutating func record(
        page: Int,
        at index: Int
    ) {
        let image = images[index]
        guard image.pageIndices.last != page else { return }
        images[index] = PDFEmbeddedImage(
            name: image.name,
            pageIndices: image.pageIndices + [page],
            width: image.width,
            height: image.height,
            bitsPerComponent: image.bitsPerComponent,
            colorSpace: image.colorSpace,
            hasMask: image.hasMask,
            maskApplied: image.maskApplied,
            format: image.format,
            data: image.data,
            fingerprint: image.fingerprint
        )
    }
}

private struct ExportedImage {
    let width: Int
    let height: Int
    let bitsPerComponent: Int
    let colorSpace: String
    let hasMask: Bool
    let maskApplied: Bool
    let format: PDFImageFormat
    let data: Data
}

private struct ExportFailure: Error {
    let reason: String
}

private struct ResolvedColorSpace {
    let space: CGColorSpace
    let components: Int
    let label: String
    /// Decoded samples are drawn into a gray rather than an RGB bitmap.
    let isGray: Bool
}

private enum PDFImageDecoder {
    /// Where an image's transparency comes from.
    private enum Alpha {
        /// An SMask: gray samples are alpha.
        case soft(CGPDFStreamRef)
        /// A stencil Mask stream: sample 1 masks out, 0 paints.
        case stencil(CGPDFStreamRef)
        /// A colour-key Mask array; reported, not applied.
        case colorKey
    }

    static func export(
        stream: CGPDFStreamRef,
        dictionary: CGPDFDictionaryRef,
        resources: CGPDFDictionaryRef
    ) -> Result<ExportedImage, ExportFailure> {
        guard let width = PDFObjects.integer(dictionary, "Width"), width > 0,
              let height = PDFObjects.integer(dictionary, "Height"), height > 0 else {
            return .failure(ExportFailure(reason: "missing or invalid Width/Height"))
        }
        let isMask = PDFObjects.boolean(dictionary, "ImageMask") ?? false
        let bitsPerComponent = isMask ? 1 : (PDFObjects.integer(dictionary, "BitsPerComponent") ?? 8)
        let colorSpaceObject = PDFObjects.object(dictionary, "ColorSpace")
        let label = isMask ? "ImageMask" : colorSpaceObject.flatMap { describe($0) } ?? "unspecified"
        let alpha = alpha(dictionary)

        var format = CGPDFDataFormat.raw
        guard let bytes = CGPDFStreamCopyData(stream, &format) as Data? else {
            return .failure(ExportFailure(reason: "stream could not be read (\(filters(dictionary)))"))
        }

        func exported(
            _ format: PDFImageFormat,
            _ data: Data,
            maskApplied: Bool
        ) -> Result<ExportedImage, ExportFailure> {
            .success(ExportedImage(
                width: width, height: height, bitsPerComponent: bitsPerComponent,
                colorSpace: label, hasMask: alpha != nil, maskApplied: maskApplied,
                format: format, data: data
            ))
        }

        let base: CGImage
        let isGray: Bool
        switch format {
        case .jpegEncoded, .JPEG2000:
            let passthrough: PDFImageFormat = format == .jpegEncoded ? .jpeg : .jpeg2000
            // Unmasked JPEG and JPEG 2000 leave byte for byte.
            guard let plane = alpha.flatMap({ plane($0, width: width, height: height) }),
                  let decoded = encodedImage(bytes),
                  let png = composite(decoded, alpha: plane) else {
                return exported(passthrough, bytes, maskApplied: false)
            }
            return exported(.png, png, maskApplied: true)
        case .raw:
            switch rawImage(
                bytes,
                dictionary: dictionary,
                resources: resources,
                width: width,
                height: height,
                bitsPerComponent: bitsPerComponent,
                isMask: isMask,
                colorSpaceObject: colorSpaceObject,
                label: label
            ) {
            case .success(let image):
                base = image.image
                isGray = image.isGray
            case .failure(let failure):
                return .failure(failure)
            }
        @unknown default:
            return .failure(ExportFailure(reason: "unknown stream format"))
        }

        if let plane = alpha.flatMap({ plane($0, width: width, height: height) }) {
            guard let png = composite(base, alpha: plane) else {
                return .failure(ExportFailure(reason: "PNG encoding failed"))
            }
            return exported(.png, png, maskApplied: true)
        }

        // Normalize CMYK, indexed and 16-bit samples into an 8-bit PNG-friendly bitmap.
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: isGray ? CGColorSpaceCreateDeviceGray() : CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: isGray ? CGImageAlphaInfo.none.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            return .failure(ExportFailure(reason: "cannot allocate a \(width)x\(height) bitmap"))
        }
        context.draw(base, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let normalized = context.makeImage(), let png = PDFPageRenderer.png(normalized) else {
            return .failure(ExportFailure(reason: "PNG encoding failed"))
        }
        return exported(.png, png, maskApplied: false)
    }

    private static func alpha(
        _ dictionary: CGPDFDictionaryRef
    ) -> Alpha? {
        var stream: CGPDFStreamRef?
        if CGPDFDictionaryGetStream(dictionary, "SMask", &stream), let stream {
            return .soft(stream)
        }
        if CGPDFDictionaryGetStream(dictionary, "Mask", &stream), let stream {
            return .stencil(stream)
        }
        return PDFObjects.object(dictionary, "Mask") != nil ? .colorKey : nil
    }

    /// Samples of a raw (filter-decoded) image stream as a CGImage.
    private static func rawImage(
        _ bytes: Data,
        dictionary: CGPDFDictionaryRef,
        resources: CGPDFDictionaryRef,
        width: Int,
        height: Int,
        bitsPerComponent: Int,
        isMask: Bool,
        colorSpaceObject: CGPDFObjectRef?,
        label: String
    ) -> Result<(image: CGImage, isGray: Bool), ExportFailure> {
        let resolved: ResolvedColorSpace
        if isMask {
            resolved = ResolvedColorSpace(space: CGColorSpaceCreateDeviceGray(), components: 1, label: label, isGray: true)
        } else if let colorSpaceObject {
            switch resolve(colorSpaceObject, resources: resources, depth: 0) {
            case .success(let space): resolved = space
            case .failure(let failure): return .failure(failure)
            }
        } else {
            return .failure(ExportFailure(reason: "raw image without ColorSpace"))
        }

        guard [1, 2, 4, 8, 16].contains(bitsPerComponent) else {
            return .failure(ExportFailure(reason: "unsupported BitsPerComponent \(bitsPerComponent)"))
        }
        let bitsPerPixel = bitsPerComponent * resolved.components
        let bytesPerRow = (width * bitsPerPixel + 7) / 8
        guard bytes.count >= bytesPerRow * height else {
            return .failure(ExportFailure(
                reason: "decoded \(bytes.count) of \(bytesPerRow * height) bytes; filter not decodable here (\(filters(dictionary)))"
            ))
        }

        let decode = PDFObjects.numbers(dictionary, "Decode")
        let bitmapInfo: CGBitmapInfo = bitsPerComponent == 16 ? .byteOrder16Big : []
        guard let provider = CGDataProvider(data: bytes as CFData),
              let image = decode.withUnsafeBufferPointer({ buffer in
                  CGImage(
                      width: width,
                      height: height,
                      bitsPerComponent: bitsPerComponent,
                      bitsPerPixel: bitsPerPixel,
                      bytesPerRow: bytesPerRow,
                      space: resolved.space,
                      bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo.rawValue | CGImageAlphaInfo.none.rawValue),
                      provider: provider,
                      decode: buffer.isEmpty ? nil : buffer.baseAddress,
                      shouldInterpolate: false,
                      intent: .defaultIntent
                  )
              }) else {
            return .failure(ExportFailure(reason: "CoreGraphics cannot build a \(bitsPerComponent)-bit \(resolved.label) image"))
        }
        return .success((image, resolved.isGray))
    }

    private static func encodedImage(
        _ data: Data
    ) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// The mask as one 8-bit alpha value per pixel of a width x height image,
    /// scaled when the mask has its own resolution.
    private static func plane(
        _ alpha: Alpha,
        width: Int,
        height: Int
    ) -> [UInt8]? {
        let stream: CGPDFStreamRef
        let stencil: Bool
        switch alpha {
        case .soft(let soft):
            stream = soft
            stencil = false
        case .stencil(let mask):
            stream = mask
            stencil = true
        case .colorKey:
            return nil
        }
        guard let dictionary = CGPDFStreamGetDictionary(stream),
              let maskWidth = PDFObjects.integer(dictionary, "Width"), maskWidth > 0,
              let maskHeight = PDFObjects.integer(dictionary, "Height"), maskHeight > 0 else {
            return nil
        }
        var format = CGPDFDataFormat.raw
        guard let bytes = CGPDFStreamCopyData(stream, &format) as Data? else { return nil }

        let image: CGImage
        switch format {
        case .jpegEncoded, .JPEG2000:
            guard let decoded = encodedImage(bytes) else { return nil }
            image = decoded
        case .raw:
            let isStencil = PDFObjects.boolean(dictionary, "ImageMask") ?? stencil
            let bitsPerComponent = isStencil ? 1 : (PDFObjects.integer(dictionary, "BitsPerComponent") ?? 8)
            guard case .success(let raw) = rawImage(
                bytes,
                dictionary: dictionary,
                resources: dictionary,
                width: maskWidth,
                height: maskHeight,
                bitsPerComponent: bitsPerComponent,
                isMask: true,
                colorSpaceObject: nil,
                label: "mask"
            ) else {
                return nil
            }
            image = raw.image
        @unknown default:
            return nil
        }

        var samples = [UInt8](repeating: 0, count: width * height)
        let drawn = samples.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else {
                return false
            }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        // A stencil paints where its (decoded) sample is 0, i.e. black.
        return stencil ? samples.map { 255 - $0 } : samples
    }

    /// `image` over the alpha plane, as a non-premultiplied RGBA PNG.
    private static func composite(
        _ image: CGImage,
        alpha: [UInt8]
    ) -> Data? {
        let width = image.width
        let height = image.height
        guard alpha.count == width * height else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else {
                return false
            }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        for index in 0..<(width * height) {
            pixels[index * 4 + 3] = alpha[index]
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let rgba = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            return nil
        }
        return PDFPageRenderer.png(rgba)
    }

    private static func resolve(
        _ object: CGPDFObjectRef,
        resources: CGPDFDictionaryRef,
        depth: Int
    ) -> Result<ResolvedColorSpace, ExportFailure> {
        guard depth < 4 else {
            return .failure(ExportFailure(reason: "color space nested too deeply"))
        }
        if let name = PDFObjects.name(object) {
            switch name {
            case "DeviceGray", "G", "CalGray":
                return .success(.init(space: CGColorSpaceCreateDeviceGray(), components: 1, label: name, isGray: true))
            case "DeviceRGB", "RGB", "CalRGB":
                return .success(.init(space: CGColorSpaceCreateDeviceRGB(), components: 3, label: name, isGray: false))
            case "DeviceCMYK", "CMYK":
                return .success(.init(space: CGColorSpaceCreateDeviceCMYK(), components: 4, label: name, isGray: false))
            default:
                // A named entry in the resources' ColorSpace dictionary.
                guard let named = PDFObjects.dictionary(resources, "ColorSpace"),
                      let entry = PDFObjects.object(named, name) else {
                    return .failure(ExportFailure(reason: "unknown color space \(name)"))
                }
                return resolve(entry, resources: resources, depth: depth + 1)
            }
        }

        var array: CGPDFArrayRef?
        guard CGPDFObjectGetValue(object, .array, &array), let array,
              let family = PDFObjects.name(array, 0) else {
            return .failure(ExportFailure(reason: "unreadable color space"))
        }
        switch family {
        case "CalGray":
            return .success(.init(space: CGColorSpaceCreateDeviceGray(), components: 1, label: family, isGray: true))
        case "CalRGB":
            return .success(.init(space: CGColorSpaceCreateDeviceRGB(), components: 3, label: family, isGray: false))
        case "ICCBased":
            var profile: CGPDFStreamRef?
            guard CGPDFArrayGetStream(array, 1, &profile), let profile,
                  let profileDictionary = CGPDFStreamGetDictionary(profile),
                  let components = PDFObjects.integer(profileDictionary, "N") else {
                return .failure(ExportFailure(reason: "unreadable ICCBased profile"))
            }
            var format = CGPDFDataFormat.raw
            let space = (CGPDFStreamCopyData(profile, &format)).flatMap { CGColorSpace(iccData: $0) }
                ?? fallbackSpace(components: components)
            guard let space, space.numberOfComponents == components else {
                return .failure(ExportFailure(reason: "unsupported ICCBased profile with \(components) components"))
            }
            return .success(.init(space: space, components: components, label: "ICCBased(\(components))", isGray: components == 1))
        case "Indexed", "I":
            var baseObject: CGPDFObjectRef?
            var highest: CGPDFInteger = 0
            guard CGPDFArrayGetObject(array, 1, &baseObject), let baseObject,
                  CGPDFArrayGetInteger(array, 2, &highest), (0...255).contains(highest) else {
                return .failure(ExportFailure(reason: "unreadable Indexed color space"))
            }
            let base: ResolvedColorSpace
            switch resolve(baseObject, resources: resources, depth: depth + 1) {
            case .success(let resolved): base = resolved
            case .failure(let failure): return .failure(failure)
            }
            guard let table = lookup(array, index: 3) else {
                return .failure(ExportFailure(reason: "unreadable Indexed lookup table"))
            }
            let needed = (highest + 1) * base.components
            guard table.count >= needed,
                  let space = table.withUnsafeBytes({ bytes in
                      bytes.bindMemory(to: UInt8.self).baseAddress.flatMap {
                          CGColorSpace(indexedBaseSpace: base.space, last: highest, colorTable: $0)
                      }
                  }) else {
                return .failure(ExportFailure(reason: "Indexed lookup table too short"))
            }
            return .success(.init(space: space, components: 1, label: "Indexed(\(base.label))", isGray: false))
        default:
            return .failure(ExportFailure(reason: "unsupported color space \(family)"))
        }
    }

    private static func fallbackSpace(
        components: Int
    ) -> CGColorSpace? {
        switch components {
        case 1: CGColorSpaceCreateDeviceGray()
        case 3: CGColorSpaceCreateDeviceRGB()
        case 4: CGColorSpaceCreateDeviceCMYK()
        default: nil
        }
    }

    private static func lookup(
        _ array: CGPDFArrayRef,
        index: Int
    ) -> Data? {
        var string: CGPDFStringRef?
        if CGPDFArrayGetString(array, index, &string), let string,
           let pointer = CGPDFStringGetBytePtr(string) {
            return Data(bytes: pointer, count: CGPDFStringGetLength(string))
        }
        var stream: CGPDFStreamRef?
        if CGPDFArrayGetStream(array, index, &stream), let stream {
            var format = CGPDFDataFormat.raw
            return CGPDFStreamCopyData(stream, &format) as Data?
        }
        return nil
    }

    private static func describe(
        _ object: CGPDFObjectRef
    ) -> String? {
        if let name = PDFObjects.name(object) {
            return name
        }
        var array: CGPDFArrayRef?
        guard CGPDFObjectGetValue(object, .array, &array), let array else { return nil }
        return PDFObjects.name(array, 0)
    }

    private static func filters(
        _ dictionary: CGPDFDictionaryRef
    ) -> String {
        guard let object = PDFObjects.object(dictionary, "Filter") else {
            return "no filter"
        }
        if let name = PDFObjects.name(object) {
            return name
        }
        var array: CGPDFArrayRef?
        guard CGPDFObjectGetValue(object, .array, &array), let array else {
            return "unknown filter"
        }
        return (0..<CGPDFArrayGetCount(array)).compactMap { PDFObjects.name(array, $0) }.joined(separator: ", ")
    }
}

/// Small typed accessors over CoreGraphics' PDF object API.
enum PDFObjects {
    static func entries(
        _ dictionary: CGPDFDictionaryRef
    ) -> [(String, CGPDFObjectRef)] {
        var entries: [(String, CGPDFObjectRef)] = []
        CGPDFDictionaryApplyBlock(dictionary, { key, object, _ in
            entries.append((String(cString: key), object))
            return true
        }, nil)
        // Resource dictionaries are unordered; sort for stable output.
        return entries.sorted { $0.0 < $1.0 }
    }

    static func object(
        _ dictionary: CGPDFDictionaryRef,
        _ key: String
    ) -> CGPDFObjectRef? {
        var object: CGPDFObjectRef?
        return CGPDFDictionaryGetObject(dictionary, key, &object) ? object : nil
    }

    static func dictionary(
        _ dictionary: CGPDFDictionaryRef,
        _ key: String
    ) -> CGPDFDictionaryRef? {
        var value: CGPDFDictionaryRef?
        return CGPDFDictionaryGetDictionary(dictionary, key, &value) ? value : nil
    }

    static func name(
        _ dictionary: CGPDFDictionaryRef,
        _ key: String
    ) -> String? {
        var value: UnsafePointer<CChar>?
        guard CGPDFDictionaryGetName(dictionary, key, &value), let value else { return nil }
        return String(cString: value)
    }

    static func name(
        _ object: CGPDFObjectRef
    ) -> String? {
        var value: UnsafePointer<CChar>?
        guard CGPDFObjectGetValue(object, .name, &value), let value else { return nil }
        return String(cString: value)
    }

    static func name(
        _ array: CGPDFArrayRef,
        _ index: Int
    ) -> String? {
        var value: UnsafePointer<CChar>?
        guard CGPDFArrayGetName(array, index, &value), let value else { return nil }
        return String(cString: value)
    }

    static func integer(
        _ dictionary: CGPDFDictionaryRef,
        _ key: String
    ) -> Int? {
        var value: CGPDFInteger = 0
        return CGPDFDictionaryGetInteger(dictionary, key, &value) ? value : nil
    }

    static func boolean(
        _ dictionary: CGPDFDictionaryRef,
        _ key: String
    ) -> Bool? {
        var value: CGPDFBoolean = 0
        return CGPDFDictionaryGetBoolean(dictionary, key, &value) ? value != 0 : nil
    }

    static func numbers(
        _ dictionary: CGPDFDictionaryRef,
        _ key: String
    ) -> [CGFloat] {
        var array: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dictionary, key, &array), let array else { return [] }
        return (0..<CGPDFArrayGetCount(array)).compactMap { index in
            var value: CGPDFReal = 0
            return CGPDFArrayGetNumber(array, index, &value) ? value : nil
        }
    }
}
