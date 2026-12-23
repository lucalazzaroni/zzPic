import AppKit
import Foundation
import WebKit

/// Helpers that work on the SVG file itself.
enum SVGFile {
    /// Plain SVG data, also for gzip-compressed `.svgz` files.
    static func uncompressed(_ data: Data) -> Data? {
        let bytes = [UInt8](data.prefix(10))
        guard bytes.count == 10, bytes[0] == 0x1F, bytes[1] == 0x8B else { return data }
        // Skip the gzip header; what follows is a raw deflate stream.
        let flags = bytes[3]
        var offset = data.startIndex + 10
        if flags & 0x04 != 0 {
            guard offset + 2 <= data.endIndex else { return nil }
            offset += 2 + Int(data[offset]) + Int(data[offset + 1]) << 8
        }
        for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 {   // file name, comment
            guard offset < data.endIndex, let end = data[offset...].firstIndex(of: 0) else { return nil }
            offset = end + 1
        }
        if flags & 0x02 != 0 { offset += 2 }
        guard offset < data.endIndex else { return nil }
        return try? (Data(data[offset...]) as NSData).decompressed(using: .zlib) as Data
    }

    /// Natural size in CSS pixels, following the same rules as browsers.
    static func size(of svg: Data) -> CGSize? {
        final class RootReader: NSObject, XMLParserDelegate {
            var attributes: [String: String]?
            func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                        qualifiedName: String?, attributes: [String: String] = [:]) {
                if name == "svg" || name.hasSuffix(":svg") { self.attributes = attributes }
                parser.abortParsing()   // only the root element matters
            }
        }
        let reader = RootReader()
        let parser = XMLParser(data: svg)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        parser.parse()
        guard let attributes = reader.attributes else { return nil }

        let width = attributes["width"].flatMap(length), height = attributes["height"].flatMap(length)
        let box = (attributes["viewBox"] ?? "").split { $0 == " " || $0 == "," || $0.isNewline || $0 == "\t" }
            .compactMap { Double($0) }
        let ratio = box.count == 4 && box[2] > 0 && box[3] > 0 ? box[2] / box[3] : nil
        switch (width, height, ratio) {
        case let (w?, h?, _): return CGSize(width: w, height: h)
        case let (w?, nil, r?): return CGSize(width: w, height: w / r)
        case let (nil, h?, r?): return CGSize(width: h * r, height: h)
        case (nil, nil, _?): return CGSize(width: box[2], height: box[3])
        default: return CGSize(width: width ?? 300, height: height ?? 150)
        }
    }

    /// CSS length in pixels; nil for percentages and anything that isn't a positive length.
    static func length(_ text: String) -> Double? {
        let text = text.trimmingCharacters(in: .whitespaces).lowercased()
        let units: [(String, Double)] = [("px", 1), ("pt", 96 / 72), ("pc", 16), ("mm", 96 / 25.4), ("cm", 96 / 2.54),
                                         ("in", 96), ("rem", 16), ("em", 16), ("ex", 8), ("q", 96 / 101.6)]
        for (unit, factor) in units where text.hasSuffix(unit) {
            guard let value = Double(text.dropLast(unit.count).trimmingCharacters(in: .whitespaces)) else { return nil }
            return value > 0 ? value * factor : nil
        }
        return Double(text).flatMap { $0 > 0 && $0.isFinite ? $0 : nil }
    }

    /// Simpler built-in renderer, used only if WebKit is unavailable or too slow.
    static func fallbackPDF(from svg: Data, size: CGSize) -> Data? {
        guard let image = NSImage(data: svg) else { return nil }
        let data = NSMutableData()
        var media = CGRect(origin: .zero, size: size)
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &media, nil) else { return nil }
        context.beginPDFPage(nil)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: media)
        NSGraphicsContext.restoreGraphicsState()
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }
}

/// Converts SVG to a vector PDF with WebKit, the only system renderer that supports
/// markers, styled text spans, HTML inside `foreignObject`, and so on.
///
/// The file is shown through an `<img>` element: by design that mode runs no scripts and
/// loads nothing from the network. A strict content policy backs that up.
@MainActor
final class SVGRenderer: NSObject, WKNavigationDelegate {
    static let shared = SVGRenderer()

    enum Failure: Error { case failed }

    /// Longest side of the page SVGs are laid out on: large enough for tiny icons,
    /// within the limits of PDF pages for huge drawings.
    private static let layoutSide: CGFloat = 2000

    private var webView: WKWebView?
    private var queue: Task<Void, Never>?
    private var continuation: CheckedContinuation<Data, Error>?
    private var job = 0
    private var pageSize: CGSize = .zero

    func pdf(from svg: Data, size: CGSize) async throws -> Data {
        // One conversion at a time: they share the web view.
        let previous = queue
        let task = Task { () throws -> Data in
            await previous?.value
            return try await self.convert(svg, size: size)
        }
        queue = Task { _ = try? await task.value }
        return try await task.value
    }

    private func convert(_ svg: Data, size: CGSize) async throws -> Data {
        let scale = Self.layoutSide / max(size.width, size.height)
        pageSize = CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
        let html = """
        <!doctype html><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
        <style>html,body{margin:0;background:transparent}img{display:block;width:\(Int(pageSize.width))px;height:\(Int(pageSize.height))px}</style>
        <img src="data:image/svg+xml;base64,\(svg.base64EncodedString())">
        """
        job += 1
        let current = job
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self, self.job == current else { return }
            self.webView = nil
            self.finish(.failure(Failure.failed))
        }
        defer { timeout.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let view = webView ?? makeWebView()
            view.frame = CGRect(origin: .zero, size: pageSize)
            view.loadHTMLString(html, baseURL: nil)
        }
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        webView = view
        return view
    }

    private func finish(_ result: Result<Data, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let current = job
        let configuration = WKPDFConfiguration()
        configuration.rect = CGRect(origin: .zero, size: pageSize)
        configuration.allowTransparentBackground = true
        // A malformed file still "loads", as a broken-image icon. (Scripts are off for the
        // content; this query comes from the app.)
        webView.evaluateJavaScript("document.images[0].naturalWidth > 0") { [weak self] valid, _ in
            guard let self, self.job == current else { return }
            guard valid as? Bool == true else { return self.finish(.failure(Failure.failed)) }
            webView.createPDF(configuration: configuration) { [weak self] result in
                guard let self, self.job == current else { return }
                self.finish(result)
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        self.webView = nil
        finish(.failure(Failure.failed))
    }
}
