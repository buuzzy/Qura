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
    static func integer(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              ["i", "s", "l", "q", "I", "S", "L", "Q"].contains(String(cString: n.objCType))
        else { return nil }
        return Int(n.stringValue)
    }
    static func boolean(_ value: Any?) -> Bool? {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }
    init?(row: Packet) {
        guard row["code"] == nil, let x = Self.integer(row["x"]), let y = Self.integer(row["y"]) else { return nil }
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

    // Entering or leaving a full-screen Space can change the usable rectangle
    // without changing the physical capture geometry. Keep comparing the full
    // DisplayMap (including visible) for individual pointer reviews.
    func sameGeometry(as other: Self) -> Bool {
        id == other.id && quartz == other.quartz && cocoa == other.cocoa && scale == other.scale
    }

    // Quartz and AppKit have opposite vertical axes even on a cropped viewport.
    func cocoaRect(_ area: CGRect) -> CGRect {
        CGRect(x: cocoa.minX + area.minX - quartz.minX, y: cocoa.maxY - (area.maxY - quartz.minY),
               width: area.width, height: area.height)
    }
    func quartzRect(_ rect: CGRect) -> CGRect {
        CGRect(x: quartz.minX + rect.minX - cocoa.minX, y: quartz.minY + cocoa.maxY - rect.maxY,
               width: rect.width, height: rect.height)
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
    let viewport: CGRect

    init(image: CGImage, display: DisplayMap, taken: TimeInterval, viewport: CGRect? = nil) {
        self.image = image; self.display = display; self.taken = taken
        self.viewport = viewport ?? display.quartz
    }
    // Crop inward in pixel space. A fractional edge must never include a
    // neighbouring pixel outside the selected rectangle in a transmitted JPEG.
    static func cropRect(area: CGRect, screen: CGRect, width: Int, height: Int) throws -> CGRect {
        guard !area.isEmpty, !screen.isEmpty, screen.contains(area), width > 0, height > 0
        else { throw Problem("display") }
        let sx = CGFloat(width) / screen.width, sy = CGFloat(height) / screen.height
        let x = ceil((area.minX - screen.minX) * sx), y = ceil((area.minY - screen.minY) * sy)
        let w = floor((area.maxX - screen.minX) * sx) - x, h = floor((area.maxY - screen.minY) * sy) - y
        guard w > 0, h > 0 else { throw Problem("display") }
        return CGRect(x: x, y: y, width: w, height: h)
    }
    func cropped(to area: CGRect) throws -> Still {
        let pixels = try Self.cropRect(area: area, screen: viewport, width: image.width, height: image.height)
        guard let crop = image.cropping(to: pixels) else { throw Problem("capture") }
        return Still(image: crop, display: display, taken: taken, viewport: area)
    }
    /// This is called outside the main actor. Limit the unencoded byte count so
    /// even noisy frames fit the provider's Base64 message size limit.
    func jpeg(detail: Bool) async throws -> String {
        if detail || (image.width <= 1280 && image.height <= 720) {
            return try await Self.jpeg(image, detail: detail)
        }
        // A post-action check uses native pixels locally. Only its normal
        // live-size version goes to the realtime service, never the detail JPEG.
        try Task.checkCancellation()
        let scale = min(1280 / CGFloat(image.width), 720 / CGFloat(image.height))
        let w = max(1, Int(CGFloat(image.width) * scale)), h = max(1, Int(CGFloat(image.height) * scale))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Problem("capture") }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h)))
        guard let scaled = ctx.makeImage() else { throw Problem("capture") }
        return try await Self.jpeg(scaled, detail: false)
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
        guard viewport.width > 0, viewport.height > 0 else { return nil }
        let p = spot.pixels(width: image.width, height: image.height)
        let rx = ceil(48 * CGFloat(image.width) / viewport.width)
        let ry = ceil(48 * CGFloat(image.height) / viewport.height)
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
        difference(from: newer, at: spot) == 0
    }
    private func difference(from newer: Still, at spot: Spot) -> Int? {
        guard display == newer.display, viewport == newer.viewport,
              image.width == newer.image.width, image.height == newer.image.height,
              let reference = patch(around: spot), let current = newer.patch(around: spot),
              reference.count == current.count else { return nil }
        if reference == current { return 0 }
        // Use exact equality before an action, but require a measurable color
        // change afterwards. A blinking pixel alone should not advance a task.
        var count = 0
        for i in stride(from: 0, to: reference.count, by: 4) {
            let delta = abs(Int(reference[i]) - Int(current[i]))
                + abs(Int(reference[i + 1]) - Int(current[i + 1]))
                + abs(Int(reference[i + 2]) - Int(current[i + 2]))
            if delta >= 48 { count += 1 }
        }
        return max(1, count)
    }
    func observation(after newer: Still, spots: [Spot]) -> String {
        let deltas = spots.compactMap { difference(from: newer, at: $0) }
        guard !spots.isEmpty, deltas.count == spots.count, newer.taken > taken else { return "unknown" }
        return deltas.contains(where: { $0 >= 64 }) ? "changed" : "unchanged"
    }
}

/// A live capture gets a ticket before it suspends. Reserving a post-action
/// frame invalidates even an older JPEG that finishes encoding after release.
struct FrameGate {
    private var revision = 0
    private var reserved = false
    var isReserved: Bool { reserved }
    private(set) var next: TimeInterval = 0
    func ticket(at time: TimeInterval) -> Int? {
        !reserved && time >= next ? revision : nil
    }
    mutating func commit(_ token: Int, at time: TimeInterval) -> Bool {
        guard ticket(at: time) == token else { return false }
        revision &+= 1
        next = time + 1
        return true
    }
    mutating func reserve() { revision &+= 1; reserved = true }
    mutating func release(feedbackAt time: TimeInterval? = nil) {
        if let time { next = max(next, time + 1) }
        reserved = false
    }
}

/// One immutable capture scope per session. No consumer can opt out of cropping.
@MainActor final class ScreenSource {
    let map: DisplayMap
    let page: PageScope?
    var stream = FrameGate()
    private let filter: SCContentFilter

    static func requestPermission() throws {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            throw Problem("screenPermission")
        }
    }
    init(page: PageScope? = nil) async throws {
        self.page = page
        try page?.validate()
        let layout = try DisplayMap.primary()
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch { throw Problem("capture") }
        try Task.checkCancellation()
        guard let display = content.displays.first(where: { $0.displayID == layout.id }) else { throw Problem("capture") }
        map = layout
        if let page {
            try page.validate()
            guard page.display == layout, let window = content.windows.first(where: {
                $0.windowID == page.surface.number && $0.owningApplication?.processID == page.surface.pid
            }) else { throw Problem("pageChanged") }
            // A display-based inclusion filter keeps Quartz coordinates, but
            // excludes other apps even if a window briefly crosses the region.
            filter = SCContentFilter(display: display, including: [window])
        } else {
            let pid = ProcessInfo.processInfo.processIdentifier
            let me = content.applications.first(where: { $0.processID == pid })
                ?? content.windows.compactMap { $0.owningApplication }.first(where: { $0.processID == pid })
            guard let me else { throw Problem("capture") }
            filter = SCContentFilter(display: display, excludingApplications: [me], exceptingWindows: [])
        }
    }
    func validate() throws {
        try Task.checkCancellation()
        try page?.validate()
        let current = try DisplayMap.primary()
        guard map.sameGeometry(as: current), page == nil || current == map else { throw Problem("display") }
    }
    func capture(detail: Bool) async throws -> Still {
        try validate()
        let options = SCStreamConfiguration()
        // Downsample the selected content, not the entire display, for live video.
        let (width, height) = map.size(detail: detail || page != nil)
        options.width = width; options.height = height
        options.scalesToFit = true
        options.showsCursor = false
        options.capturesAudio = false
        options.pixelFormat = kCVPixelFormatType_32BGRA
        let t = now()
        let image: CGImage
        do { image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: options) }
        catch { throw Problem("capture") }
        try validate()
        guard image.width == options.width, image.height == options.height else { throw Problem("display") }
        let screen = Still(image: image, display: try DisplayMap.primary(), taken: t)
        if let page { return try screen.cropped(to: page.area) }
        return screen
    }
}
