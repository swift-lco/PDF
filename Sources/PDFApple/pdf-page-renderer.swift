import CoreGraphics
import Foundation
import ImageIO
import Readers

public enum PDFRenderError: Error, Sendable, Equatable {
    case invalid_document
    case missing_page(Int)
    case invalid_page_geometry(Int)
    case invalid_resolution
    case rendering_failed(Int)
    case encoding_failed(Int)
}

/// One page rasterized onto an opaque white background and encoded as PNG.
public struct PDFRenderedPage: Sendable {
    public let pageIndex: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// Pixels per PDF point actually used, after the pixel bound.
    public let scale: Double
    public let png: Data
}

/// Rasterizes PDF pages in PDF page space (media box, unrotated). The same
/// rasterization feeds Vision recognition, so OCR geometry and renders agree.
public struct PDFPageRenderer: Sendable {
    /// Nominal resolution in dots per inch (72 = one pixel per PDF point).
    public let dpi: Double
    /// Upper bound for the longer pixel side; the scale drops to stay within it.
    public let maxPixels: Int

    public init(
        dpi: Double = 144,
        maxPixels: Int = 4096
    ) throws {
        guard dpi.isFinite, dpi > 0, maxPixels > 0 else {
            throw PDFRenderError.invalid_resolution
        }
        self.dpi = dpi
        self.maxPixels = maxPixels
    }

    public func render(
        _ url: URL,
        pages: [Int]? = nil
    ) throws -> [PDFRenderedPage] {
        try render(DataFileReader(url).read().data, pages: pages)
    }

    /// Renders the given zero-based page indices in order, or every page.
    public func render(
        _ data: Data,
        pages: [Int]? = nil
    ) throws -> [PDFRenderedPage] {
        let document = try Self.document(data)
        let indices = pages ?? Array(0..<document.numberOfPages)
        return try indices.map { index in
            let rendering = try rasterize(document, pageIndex: index)
            guard let png = Self.png(rendering.image) else {
                throw PDFRenderError.encoding_failed(index)
            }
            return PDFRenderedPage(
                pageIndex: index,
                pixelWidth: rendering.image.width,
                pixelHeight: rendering.image.height,
                scale: rendering.scale,
                png: png
            )
        }
    }

    public static func pageCount(
        _ data: Data
    ) throws -> Int {
        try document(data).numberOfPages
    }

    struct Rasterization {
        let image: CGImage
        let scale: Double
        /// Maps PDF page space onto image pixel space.
        let pageToImage: CGAffineTransform
    }

    static func document(
        _ data: Data
    ) throws -> CGPDFDocument {
        guard let provider = CGDataProvider(data: data as CFData),
              let document = CGPDFDocument(provider) else {
            throw PDFRenderError.invalid_document
        }
        return document
    }

    func rasterize(
        _ document: CGPDFDocument,
        pageIndex index: Int
    ) throws -> Rasterization {
        guard index >= 0, let page = document.page(at: index + 1) else {
            throw PDFRenderError.missing_page(index)
        }
        let mediaBox = page.getBoxRect(.mediaBox)
        guard mediaBox.width.isFinite, mediaBox.height.isFinite,
              mediaBox.width > 0, mediaBox.height > 0 else {
            throw PDFRenderError.invalid_page_geometry(index)
        }

        let scale = min(
            CGFloat(dpi / 72),
            CGFloat(maxPixels) / max(mediaBox.width, mediaBox.height)
        )
        let width = max(1, Int((mediaBox.width * scale).rounded(.up)))
        let height = max(1, Int((mediaBox.height * scale).rounded(.up)))
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw PDFRenderError.rendering_failed(index)
        }

        let canvas = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(canvas)
        // getDrawingTransform only shrinks: a larger rect centres the page at 72 dpi.
        // So fit the page at its own size, then scale.
        let pageToImage = page.getDrawingTransform(
            .mediaBox,
            rect: CGRect(x: 0, y: 0, width: canvas.width / scale, height: canvas.height / scale),
            rotate: 0,
            preserveAspectRatio: true
        ).concatenating(CGAffineTransform(scaleX: scale, y: scale))
        context.saveGState()
        context.concatenate(pageToImage)
        context.drawPDFPage(page)
        context.restoreGState()
        guard let image = context.makeImage() else {
            throw PDFRenderError.rendering_failed(index)
        }
        return Rasterization(image: image, scale: Double(scale), pageToImage: pageToImage)
    }

    static func png(
        _ image: CGImage
    ) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output as CFMutableData,
            "public.png" as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return output as Data
    }
}
