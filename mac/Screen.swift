import AppKit
import CoreGraphics
import CoreVideo
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

/// The three spaces have different units. No physical pixels are posted to Quartz.
struct Spot: Equatable {
    let x: Int
    let y: Int
    init?(_ x: Int, _ y: Int) {
        guard (0...1000).contains(x), (0...1000).contains(y), x != 0 || y != 0 else { return nil }
        self.x = x; self.y = y
    }
    // JSONSerialization bridges true and 1.0 to NSNumber, both of which can
    // pass as? Int. Coordinates on the process boundary must be JSON integers.
    init?(row: Packet) {
        func coordinate(_ key: String) -> Int? {
            guard let n = row[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  ["i", "s", "l", "q", "I", "S", "L", "Q"].contains(String(cString: n.objCType))
            else { return nil }
            return Int(n.stringValue)
        }
        guard row["code"] == nil, let x = coordinate("x"), let y = coordinate("y") else { return nil }
        self.init(x, y)
    }
    private func offset(_ width: CGFloat, _ height: CGFloat) -> CGPoint {
        CGPoint(x: min(width - 1, width * CGFloat(x) / 1000),
                y: min(height - 1, height * CGFloat(y) / 1000))
    }
    func pixels(width: Int, height: Int) -> CGPoint {
        let p = offset(CGFloat(width), CGFloat(height))
        return CGPoint(x: floor(p.x), y: floor(p.y))
    }
    func quartz(_ rect: CGRect) -> CGPoint {
        let p = offset(rect.width, rect.height)
        return CGPoint(x: rect.minX + p.x, y: rect.minY + p.y)
    }
    func cocoa(_ rect: CGRect) -> CGPoint {
        let p = offset(rect.width, rect.height)
        return CGPoint(x: rect.minX + p.x, y: rect.maxY - p.y)
    }
}

struct DisplayMap: Equatable {
    let id: CGDirectDisplayID
    let quartz: CGRect
    let cocoa: CGRect
    let visible: CGRect
    let scale: CGFloat

    @MainActor static func primary() throws -> Self {
        let id = CGMainDisplayID()
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let screen = NSScreen.screens.first(where: {
            ($0.deviceDescription[key] as? NSNumber)?.uint32Value == id
        }) else { throw Problem("display") }
        let bounds = CGDisplayBounds(id)
        guard !bounds.isEmpty, bounds.size == screen.frame.size else { throw Problem("display") }
        return Self(id: id, quartz: bounds, cocoa: screen.frame,
                    visible: screen.visibleFrame, scale: screen.backingScaleFactor)
    }

    func size(detail: Bool) -> (Int, Int) {
        let w = cocoa.width * scale, h = cocoa.height * scale
        let limit: CGFloat = detail ? min(3456 / max(w, h), sqrt(7_000_000 / (w * h)))
                                     : min(1280 / w, 720 / h)
        let s = min(limit, 1)
        // Flooring both axes preserves the area cap on 4K/5K and rotated screens.
        return (max(1, Int(w * s)), max(1, Int(h * s)))
    }
}

struct Still {
    let image: CGImage
    let display: DisplayMap
    let taken: TimeInterval

    /// This is called outside the main actor. Limit the unencoded byte count so
    /// even noisy frames fit the provider's Base64 message size limit.
    func jpeg(detail: Bool) async throws -> String {
        try await Self.jpeg(image, detail: detail)
    }
    static func jpeg(_ image: CGImage, detail: Bool) async throws -> String {
        try Task.checkCancellation()
        let qualities = detail ? [0.92, 0.82, 0.66, 0.50] : [0.70, 0.53, 0.38, 0.22, 0.11]
        let limit = detail ? 4_000_000 : 184_000
        for quality in qualities {
            try Task.checkCancellation()
            let bytes = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(bytes as CFMutableData,
                    UTType.jpeg.identifier as CFString, 1, nil) else { throw Problem("capture") }
            let options = [kCGImageDestinationLossyCompressionQuality as String: quality] as CFDictionary
            CGImageDestinationAddImage(dest, image, options)
            guard CGImageDestinationFinalize(dest) else { throw Problem("capture") }
            if bytes.length <= limit { return (bytes as Data).base64EncodedString() }
        }
        throw Problem("oversize")
    }

    /// Compare uncompressed pixels, not lossy JPEGs. A change inside a 96 pt
    /// square around the target is grounds to *refuse* a click, never to retarget.
    private func patch(around spot: Spot) -> [UInt8]? {
        guard display.quartz.width > 0, display.quartz.height > 0 else { return nil }
        let p = spot.pixels(width: image.width, height: image.height)
        let rx = ceil(48 * CGFloat(image.width) / display.quartz.width)
        let ry = ceil(48 * CGFloat(image.height) / display.quartz.height)
        let rect = CGRect(x: p.x - rx, y: p.y - ry, width: 2 * rx, height: 2 * ry)
            .intersection(CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))
        guard !rect.isEmpty, let crop = image.cropping(to: rect) else { return nil }
        let w = crop.width, h = crop.height
        guard w > 0, h > 0, w * h <= 1_000_000 else { return nil }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: 4 * w, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
            return true
        }
        return ok ? bytes : nil
    }
    func agrees(with newer: Still, at spot: Spot) -> Bool {
        guard display == newer.display, image.width == newer.image.width, image.height == newer.image.height,
              let reference = patch(around: spot), let current = newer.patch(around: spot) else { return false }
        return reference == current
    }
}

/// Retain one application exclusion filter per sharing session, not one frame.
/// A ground request and a pre-click check each take a fresh native screenshot.
@MainActor final class ScreenSource {
    let map: DisplayMap
    private let filter: SCContentFilter

    static func requestPermission() throws {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            throw Problem("screenPermission")
        }
    }
    init() async throws {
        let layout = try DisplayMap.primary()
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch { throw Problem("capture") }
        try Task.checkCancellation()
        let pid = ProcessInfo.processInfo.processIdentifier
        let me = content.applications.first(where: { $0.processID == pid })
            ?? content.windows.compactMap { $0.owningApplication }.first(where: { $0.processID == pid })
        // Fail closed rather than risk including our own panels in a screenshot.
        guard let display = content.displays.first(where: { $0.displayID == layout.id }),
              let me else { throw Problem("capture") }
        map = layout
        filter = SCContentFilter(display: display, excludingApplications: [me], exceptingWindows: [])
    }
    func capture(detail: Bool) async throws -> Still {
        try Task.checkCancellation()
        guard try DisplayMap.primary() == map else { throw Problem("display") }
        let options = SCStreamConfiguration()
        let (width, height) = map.size(detail: detail)
        options.width = width; options.height = height
        options.scalesToFit = true
        options.showsCursor = false
        options.capturesAudio = false
        options.pixelFormat = kCVPixelFormatType_32BGRA
        let t = now()
        let image: CGImage
        do { image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: options) }
        catch { throw Problem("capture") }
        try Task.checkCancellation()
        guard image.width == options.width, image.height == options.height,
              try DisplayMap.primary() == map else { throw Problem("display") }
        return Still(image: image, display: map, taken: t)
    }
}
