import AppKit
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

/// A vector picture (SVG, PDF or PDF-compatible Illustrator file), held as a one-page PDF
/// so it can be redrawn sharply at any scale.
public final class VectorDocument: @unchecked Sendable {
    public enum Kind: Sendable { case svg, pdf }

    /// What to put behind transparent artwork so that it stays visible.
    public enum Backdrop: Sendable {
        case light, dark

        public var color: CGColor {
            switch self {
            case .light: return CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
            case .dark: return CGColor(srgbRed: 0.2, green: 0.2, blue: 0.22, alpha: 1)
            }
        }
    }

    public let kind: Kind
    /// Natural size: CSS pixels for SVG, points for PDF. This is what "100 %" means.
    public let size: CGSize
    public private(set) var backdrop: Backdrop = .light

    private let page: CGPDFPage
    private let document: CGPDFDocument   // keeps the page alive
    private let box: CGRect
    private let rotation: Int
    private let lock = NSLock()

    /// Largest bitmap `render` will produce.
    static let maxPixels = 400_000_000

    /// - Parameter size: natural size, when it differs from the PDF page (SVG).
    init?(document: CGPDFDocument, kind: Kind, size: CGSize? = nil) {
        if document.isEncrypted, !document.isUnlocked, !document.unlockWithPassword("") { return nil }
        guard let page = document.page(at: 1) else { return nil }
        let box = page.getBoxRect(.cropBox)
        guard box.width > 0, box.height > 0 else { return nil }
        self.document = document
        self.page = page
        self.box = box
        self.kind = kind
        rotation = ((Int(page.rotationAngle) % 360) + 360) % 360
        let upright = rotation % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
        self.size = size ?? upright
        if kind == .svg { backdrop = preferredBackdrop() }
    }

    // MARK: - Loading

    public static func isVectorType(_ type: UTType) -> Bool {
        type.conforms(to: .svg) || type.conforms(to: .pdf) || type.identifier == "com.adobe.illustrator.ai-image"
    }

    public static func load(_ url: URL) async throws -> VectorDocument {
        let type = UTType(filenameExtension: url.pathExtension)
        guard type?.conforms(to: .svg) == true else {
            guard let document = CGPDFDocument(url as CFURL),
                  let vector = VectorDocument(document: document, kind: .pdf) else {
                throw ImageLoadError.unreadable(url)
            }
            return vector
        }
        guard let raw = try? Data(contentsOf: url), let svg = SVGFile.uncompressed(raw),
              let size = SVGFile.size(of: svg) else {
            throw ImageLoadError.unreadable(url)
        }
        let pdf: Data?
        if let rendered = try? await SVGRenderer.shared.pdf(from: svg, size: size) {
            pdf = rendered
        } else {
            pdf = SVGFile.fallbackPDF(from: svg, size: size)
        }
        guard let pdf, let provider = CGDataProvider(data: pdf as CFData), let document = CGPDFDocument(provider),
              let vector = VectorDocument(document: document, kind: .svg, size: size) else {
            throw ImageLoadError.unreadable(url)
        }
        return vector
    }

    // MARK: - Drawing

    /// Draws the whole picture stretched over `rect` (origin at the bottom-left).
    public func draw(in context: CGContext, rect: CGRect) {
        let upright = rotation % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
        lock.lock()
        defer { lock.unlock() }
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.minY)
        context.scaleBy(x: rect.width / upright.width, y: rect.height / upright.height)
        switch rotation {
        case 90: context.concatenate(CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: -box.minY, ty: box.maxX))
        case 180: context.concatenate(CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: box.maxX, ty: box.maxY))
        case 270: context.concatenate(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: box.maxY, ty: -box.minX))
        default: context.translateBy(x: -box.minX, y: -box.minY)
        }
        context.clip(to: box)
        context.drawPDFPage(page)
        context.restoreGState()
    }

    /// Renders `region` (in natural units, origin bottom-left) into a bitmap of the given size.
    /// The region may extend outside the picture; that part is left transparent.
    public func render(region: CGRect, width: Int, height: Int, opaque: Bool) -> CGImage? {
        guard width > 0, height > 0, width.multipliedReportingOverflow(by: height).partialValue <= Self.maxPixels,
              region.width > 0, region.height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.scaleBy(x: CGFloat(width) / region.width, y: CGFloat(height) / region.height)
        context.translateBy(x: -region.minX, y: -region.minY)
        let full = CGRect(origin: .zero, size: size)
        if opaque {
            context.setFillColor(backdrop.color)
            context.fill(full)
        }
        draw(in: context, rect: full)
        return context.makeImage()
    }

    /// The whole picture, `longestSide` pixels on its longest side.
    public func bitmap(longestSide: Int, opaque: Bool = false) -> CGImage? {
        let scale = CGFloat(longestSide) / max(size.width, size.height)
        return render(region: CGRect(origin: .zero, size: size),
                      width: max(1, Int((size.width * scale).rounded())),
                      height: max(1, Int((size.height * scale).rounded())), opaque: opaque)
    }

    /// A clean one-page PDF of the picture, optionally cropped
    /// (normalized rectangle, origin top-left). Stays fully vector.
    public func pdfData(cropping rect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> Data? {
        let data = NSMutableData()
        var media = CGRect(x: 0, y: 0, width: size.width * rect.width, height: size.height * rect.height)
        guard media.width > 0, media.height > 0, let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &media, nil) else { return nil }
        context.beginPDFPage(nil)
        draw(in: context, rect: CGRect(x: -rect.minX * size.width, y: -(1 - rect.maxY) * size.height,
                                       width: size.width, height: size.height))
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    /// "210 × 297 mm" for PDF pages, "600 × 400" (pixels) for SVG.
    public var sizeText: String {
        switch kind {
        case .svg: return "\(Int(size.width.rounded())) × \(Int(size.height.rounded()))"
        case .pdf:
            let mm = { (points: CGFloat) in Int((points / 72 * 25.4).rounded()) }
            return "\(mm(size.width)) × \(mm(size.height)) mm"
        }
    }

    // MARK: - Backdrop

    /// White artwork (typical of icons) needs a dark backdrop, everything else gets white.
    private func preferredBackdrop() -> Backdrop {
        guard let image = bitmap(longestSide: 64), let data = image.dataProvider?.data as Data? else { return .light }
        var alphaSum = 0.0, lightSum = 0.0, transparent = 0
        for y in 0..<image.height {
            for x in 0..<image.width {
                let i = y * image.bytesPerRow + x * 4
                let alpha = Double(data[i + 3]) / 255
                if alpha < 0.05 { transparent += 1 }
                alphaSum += alpha
                // Components are premultiplied, so this is already weighted by alpha.
                lightSum += (0.2126 * Double(data[i]) + 0.7152 * Double(data[i + 1]) + 0.0722 * Double(data[i + 2])) / 255
            }
        }
        guard alphaSum > 0, transparent > image.width * image.height / 50 else { return .light }
        return lightSum / alphaSum > 0.85 ? .dark : .light
    }
}

/// Decides, cheaply and with a cache, whether a PDF-like file counts as a picture.
enum PDFProbe {
    private static let lock = NSLock()
    private static var cache: [String: (date: Date?, pages: Int)] = [:]

    /// Number of pages, 0 if the file can't be read (or is locked).
    static func pageCount(of url: URL) -> Int {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .ubiquitousItemDownloadingStatusKey])
        // Don't force iCloud to download every PDF of the folder just to look at it.
        if values?.ubiquitousItemDownloadingStatus == .notDownloaded { return 0 }
        let key = url.fileKey, date = values?.contentModificationDate
        if let hit = lock.withLock({ cache[key] }), hit.date == date { return hit.pages }
        var pages = 0
        if let document = CGPDFDocument(url as CFURL), document.isUnlocked || document.unlockWithPassword("") {
            pages = document.numberOfPages
        }
        lock.withLock { cache[key] = (date, pages) }
        return pages
    }
}
