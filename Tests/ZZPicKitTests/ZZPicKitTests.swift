import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import ZZPicKit

// MARK: - Helpers

/// A width×height image whose left half is red and right half is blue.
private func makeSplitImage(width: Int = 40, height: Int = 20) -> CGImage {
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
    ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
    ctx.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
    return ctx.makeImage()!
}

private func write(_ image: CGImage, to url: URL, type: UTType, orientation: UInt32 = 1) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
    let props: [CFString: Any] = [kCGImagePropertyOrientation: orientation,
                                  kCGImageDestinationLossyCompressionQuality: 1.0]
    CGImageDestinationAddImage(dest, image, props as CFDictionary)
    precondition(CGImageDestinationFinalize(dest))
}

/// Upright RGBA pixel (0…255) at x, y (origin top-left).
private func pixel(_ image: CGImage, _ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
    let w = image.width, h = image.height
    var data = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    let i = (y * w + x) * 4
    return (Int(data[i]), Int(data[i + 1]), Int(data[i + 2]))
}

private func isRed(_ p: (r: Int, g: Int, b: Int)) -> Bool { p.r > 180 && p.b < 80 }
private func isBlue(_ p: (r: Int, g: Int, b: Int)) -> Bool { p.b > 180 && p.r < 80 }

private func tempDir() -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("zzpic-tests-\(UUID().uuidString)")
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func orientation(of url: URL) -> UInt32 {
    let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
    let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as! [CFString: Any]
    return (props[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1
}

// MARK: - Orientation

@Test func orientationRotatesClockwise() {
    #expect(ExifOrientation.rotated(1, clockwise: true) == 6)
    #expect(ExifOrientation.rotated(6, clockwise: true) == 3)
    #expect(ExifOrientation.rotated(3, clockwise: true) == 8)
    #expect(ExifOrientation.rotated(8, clockwise: true) == 1)
    #expect(ExifOrientation.rotated(1, clockwise: false) == 8)
}

@Test func orientationRoundTrips() {
    for o in UInt32(1)...8 {
        let cw = ExifOrientation.rotated(o, clockwise: true)
        #expect(ExifOrientation.rotated(cw, clockwise: false) == o)
        var x = o
        for _ in 0..<4 { x = ExifOrientation.rotated(x, clockwise: true) }
        #expect(x == o)
    }
}

// MARK: - Editing

@Test func losslessJPEGRotationOnlyChangesOrientation() throws {
    let dir = tempDir()
    let src = dir.appendingPathComponent("a.jpg")
    write(makeSplitImage(), to: src, type: .jpeg)
    let out = dir.appendingPathComponent("b.jpg")
    try ImageEditor.render(.rotate(clockwise: true), source: src, output: out, outputType: "public.jpeg")

    #expect(orientation(of: out) == 6)
    let loaded = try ImageLoader.decode(out)
    #expect(loaded.pixelSize == CGSize(width: 20, height: 40))
    // Left half (red) must now be on top.
    #expect(isRed(pixel(loaded.image!, 10, 5)))
    #expect(isBlue(pixel(loaded.image!, 10, 35)))
}

@Test func pngRotationReencodesPixels() throws {
    let dir = tempDir()
    let src = dir.appendingPathComponent("a.png")
    write(makeSplitImage(), to: src, type: .png)
    let out = dir.appendingPathComponent("b.png")
    try ImageEditor.render(.rotate(clockwise: false), source: src, output: out, outputType: "public.png")

    let loaded = try ImageLoader.decode(out)
    #expect(loaded.pixelSize == CGSize(width: 20, height: 40))
    // Counter-clockwise: left half (red) ends up at the bottom.
    #expect(isBlue(pixel(loaded.image!, 10, 5)))
    #expect(isRed(pixel(loaded.image!, 10, 35)))
}

@Test func cropUsesTopLeftNormalizedRect() throws {
    let dir = tempDir()
    let src = dir.appendingPathComponent("a.png")
    write(makeSplitImage(), to: src, type: .png)
    let out = dir.appendingPathComponent("b.png")
    try ImageEditor.render(.crop(CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)), source: src, output: out,
                           outputType: "public.png")
    let loaded = try ImageLoader.decode(out)
    #expect(loaded.pixelSize == CGSize(width: 20, height: 10))
    #expect(isBlue(pixel(loaded.image!, 2, 2)))
    #expect(isBlue(pixel(loaded.image!, 18, 8)))
}

@Test func cropRespectsExifOrientation() throws {
    let dir = tempDir()
    let src = dir.appendingPathComponent("a.jpg")
    // Stored 40×20 (red left), displayed rotated 90° CW: 20×40 with red on top.
    write(makeSplitImage(), to: src, type: .jpeg, orientation: 6)
    let out = dir.appendingPathComponent("b.jpg")
    // Keep the top half of the *displayed* image.
    try ImageEditor.render(.crop(CGRect(x: 0, y: 0, width: 1, height: 0.5)), source: src, output: out,
                           outputType: "public.jpeg")
    #expect(orientation(of: out) == 1)
    let loaded = try ImageLoader.decode(out)
    #expect(loaded.pixelSize == CGSize(width: 20, height: 20))
    #expect(isRed(pixel(loaded.image!, 10, 10)))
}

@Test func resizeProducesRequestedSize() throws {
    let dir = tempDir()
    let src = dir.appendingPathComponent("a.png")
    write(makeSplitImage(), to: src, type: .png)
    let out = dir.appendingPathComponent("b.png")
    try ImageEditor.render(.resize(width: 10, height: 5), source: src, output: out, outputType: "public.png")
    let loaded = try ImageLoader.decode(out)
    #expect(loaded.pixelSize == CGSize(width: 10, height: 5))
    #expect(isRed(pixel(loaded.image!, 1, 2)))
    #expect(isBlue(pixel(loaded.image!, 8, 2)))
}

// MARK: - Folder scanning & files

@Test func scannerSortsNaturallyAndSkipsNonImages() {
    let dir = tempDir()
    for name in ["img10.png", "img2.png", "img1.png", ".hidden.png"] {
        write(makeSplitImage(width: 4, height: 4), to: dir.appendingPathComponent(name), type: .png)
    }
    try! "hello".write(to: dir.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
    let names = FolderScanner.scan(folder: dir, sortedBy: .name).map(\.lastPathComponent)
    #expect(names == ["img1.png", "img2.png", "img10.png"])
}

@Test func uniqueCopyNamesDoNotCollide() throws {
    let dir = tempDir()
    let original = dir.appendingPathComponent("photo.jpg")
    try Data([1]).write(to: original)
    let first = FileOps.uniqueCopyURL(for: original)
    #expect(first.lastPathComponent == "photo copy.jpg")
    try Data([1]).write(to: first)
    #expect(FileOps.uniqueCopyURL(for: original).lastPathComponent == "photo copy 2.jpg")
    #expect(FileOps.uniqueCopyURL(for: original, pathExtension: "png").lastPathComponent == "photo copy.png")
}

@Test func replaceSwapsContents() throws {
    let dir = tempDir()
    let a = dir.appendingPathComponent("a.bin"), b = dir.appendingPathComponent("b.bin")
    try Data([1]).write(to: a)
    try Data([2]).write(to: b)
    try FileOps.replace(a, with: b)
    #expect(try Data(contentsOf: a) == Data([2]))
    #expect(!FileManager.default.fileExists(atPath: b.path))
}

// MARK: - Video

@Test func videoTypesAreRecognised() {
    #expect(FolderScanner.isPlayableVideoType(.quickTimeMovie))
    #expect(FolderScanner.isPlayableVideoType(.mpeg4Movie))
    #expect(!FolderScanner.isPlayableVideoType(.mp3))
    #expect(!FolderScanner.isPlayableVideoType(.mpeg4Audio))
    #expect(!FolderScanner.isPlayableVideoType(.jpeg))
    #expect(!FolderScanner.isReadableImageType(.quickTimeMovie))
}

@Test func durationIsFormatted() {
    func info(_ d: Double) -> VideoInfo {
        VideoInfo(url: URL(fileURLWithPath: "/x.mov"), pixelSize: .zero, duration: d, frameRate: 30,
                  codec: nil, hasAudio: false, fileSize: 0)
    }
    #expect(info(42).durationText == "0:42")
    #expect(info(725).durationText == "12:05")
    #expect(info(3723).durationText == "1:02:03")
    #expect(VideoInfo.codecName(0x6876_6331) == "HEVC") // 'hvc1'
}

// MARK: - Vector files

/// Writes a PDF whose left half is red and right half is blue.
private func writePDF(to url: URL, pages: Int = 1, rotate: Int = 0) {
    var box = CGRect(x: 0, y: 0, width: 200, height: 100)
    let ctx = CGContext(url as CFURL, mediaBox: &box, nil)!
    for _ in 0..<pages {
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 100, y: 0, width: 100, height: 100))
        ctx.endPDFPage()
    }
    ctx.closePDF()
    if rotate != 0 {
        // Shifts the cross-reference offsets; Core Graphics rebuilds them when opening the file.
        var data = try! Data(contentsOf: url)
        let key = data.range(of: Data("/MediaBox [0 0 200 100]".utf8))!
        data.replaceSubrange(key, with: Data("/MediaBox[0 0 200 100]/Rotate \(rotate)".utf8))
        try! data.write(to: url)
    }
}

@Test func svgSizeFollowsBrowserRules() {
    func size(_ attributes: String) -> CGSize? { SVGFile.size(of: Data("<svg \(attributes)/>".utf8)) }
    #expect(size("width='120' height='80px'") == CGSize(width: 120, height: 80))
    #expect(size("viewBox='0 0 24 12'") == CGSize(width: 24, height: 12))
    #expect(size("width='100%' height='100%' viewBox='0,0,30,40'") == CGSize(width: 30, height: 40))
    #expect(size("width='48' viewBox='0 0 24 12'") == CGSize(width: 48, height: 24))
    #expect(size("width='72pt' height='1in'") == CGSize(width: 96, height: 96))
    #expect(size("") == CGSize(width: 300, height: 150))
    #expect(SVGFile.size(of: Data("<html/>".utf8)) == nil)
}

@Test func onlySinglePagePDFsAreBrowsed() {
    let dir = tempDir()
    writePDF(to: dir.appendingPathComponent("figure.pdf"))
    writePDF(to: dir.appendingPathComponent("paper.pdf"), pages: 3)
    try! Data("<svg/>".utf8).write(to: dir.appendingPathComponent("icon.svg"))
    #expect(FolderScanner.scan(folder: dir, sortedBy: .name).map(\.lastPathComponent) == ["figure.pdf", "icon.svg"])
    #expect(FolderScanner.isMultipagePDF(dir.appendingPathComponent("paper.pdf")))
}

@Test func pdfRendersAndCropsAsVector() async throws {
    let dir = tempDir()
    let url = dir.appendingPathComponent("a.pdf")
    writePDF(to: url)
    let vector = try await VectorDocument.load(url)
    #expect(vector.size == CGSize(width: 200, height: 100))
    // Zoom far into a region across the edge: it must still be razor sharp.
    let zoomed = vector.render(region: CGRect(x: 99, y: 50, width: 2, height: 1), width: 400, height: 200, opaque: true)!
    #expect(isRed(pixel(zoomed, 198, 100)))
    #expect(isBlue(pixel(zoomed, 201, 100)))

    let out = dir.appendingPathComponent("b.pdf")
    try ImageEditor.render(.crop(CGRect(x: 0.5, y: 0, width: 0.5, height: 1)), vector: vector, output: out)
    let cropped = try await VectorDocument.load(out)
    #expect(cropped.size == CGSize(width: 100, height: 100))
    #expect(isBlue(pixel(cropped.bitmap(longestSide: 50)!, 2, 25)))
}

@Test(arguments: [90, 180, 270]) func pdfPageRotationIsHonoured(angle: Int) async throws {
    let url = tempDir().appendingPathComponent("r.pdf")
    writePDF(to: url, rotate: angle)
    let vector = try await VectorDocument.load(url)
    let image = vector.bitmap(longestSide: 200)!
    #expect(vector.size == (angle == 180 ? CGSize(width: 200, height: 100) : CGSize(width: 100, height: 200)))
    // The red (left) half goes to the top, the right and the bottom respectively.
    let red = [90: (50, 20), 180: (180, 50), 270: (50, 180)][angle]!
    #expect(isRed(pixel(image, red.0, red.1)))
}

@Test func svgIsRenderedAndExported() async throws {
    let dir = tempDir()
    let url = dir.appendingPathComponent("a.svg")
    let svg = "<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 20 10'><style>.r{fill:#f00}</style>"
        + "<rect class='r' width='10' height='10'/><rect x='15' width='5' height='10' fill='#00f'/></svg>"
    try Data(svg.utf8).write(to: url)
    let vector = try await VectorDocument.load(url)
    #expect(vector.size == CGSize(width: 20, height: 10))
    #expect(vector.backdrop == .light)

    let out = dir.appendingPathComponent("b.png")
    try ImageEditor.render(.resize(width: 800, height: 400), vector: vector, output: out)
    let png = try ImageLoader.decode(out)
    #expect(png.pixelSize == CGSize(width: 800, height: 400))
    #expect(isRed(pixel(png.image!, 200, 200)))
    #expect(isBlue(pixel(png.image!, 700, 200)))
    #expect(pixel(png.image!, 500, 200) == (0, 0, 0))   // transparent gap
}

@Test func whiteArtworkGetsDarkBackdrop() async throws {
    let url = tempDir().appendingPathComponent("w.svg")
    try Data("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 24 24'><circle cx='12' cy='12' r='8' fill='#fff'/></svg>".utf8).write(to: url)
    #expect(try await VectorDocument.load(url).backdrop == .dark)
}

@Test func svgzIsDecompressed() throws {
    let svg = Data("<svg width='7' height='9'/>".utf8)
    let deflated = try (svg as NSData).compressed(using: .zlib) as Data
    let header: [UInt8] = [0x1F, 0x8B, 8, 0x08, 0, 0, 0, 0, 0, 3] + Array("a.svg".utf8) + [0]
    let gz = Data(header) + deflated + Data(count: 8)
    #expect(SVGFile.uncompressed(gz) == svg)
    #expect(SVGFile.uncompressed(svg) == svg)
}

@Test func malformedSVGIsRejectedByWebKit() async throws {
    let good = Data("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 9 9'><rect width='9' height='9'/></svg>".utf8)
    let bad = Data("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 9 9'><rect width='9'".utf8)
    let size = CGSize(width: 9, height: 9)
    #expect(try await !SVGRenderer.shared.pdf(from: good, size: size).isEmpty)
    await #expect(throws: (any Error).self) { try await SVGRenderer.shared.pdf(from: bad, size: size) }
}
