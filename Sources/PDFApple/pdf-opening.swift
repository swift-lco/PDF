import Foundation
import PDFKit

/// The page count and the native text of the first pages: enough to tell what
/// a document is, without building a snapshot of all of it.
public struct PDFOpening: Sendable, Hashable {
    public let pageCount: Int
    /// One string per page read, empty for a page without a text layer.
    public let pages: [String]

    public init(
        _ data: Data,
        pages count: Int = 2
    ) throws {
        guard let document = PDFKit.PDFDocument(data: data) else {
            throw PDFReadError.invalid_document
        }
        pageCount = document.pageCount
        pages = (0..<min(max(0, count), document.pageCount)).map { document.page(at: $0)?.string ?? "" }
    }
}
