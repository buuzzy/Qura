import AppKit

/// Geometry belongs to the scene. No display image or AX data is used for rendering.
struct Artwork: Equatable {
    struct Shape: Equatable {
        let id: String, kind: String, color: String
        let label: String?, fill: String?
        let width: Int, rotation: Int, coords: [Int]
        init(_ data: Packet) throws {
            guard let key = data["id"] as? String, key.range(of: #"\A[A-Za-z][A-Za-z0-9_-]{0,31}\z"#, options: .regularExpression) != nil,
                  let type = data["kind"] as? String,
                  Set(data.keys).isSubset(of: ["id", "kind", "color", "fill", "width", "rotation", "label", "points"]) else { throw Problem("bad_tool") }
            id = key; kind = type
            if kind == "remove" {
                guard data.count == 2 else { throw Problem("bad_tool") }
                color = "#000000"; label = nil; fill = nil; width = 1; rotation = 0; coords = []; return
            }
            guard let p = data["points"] as? [Any], p.count <= 256, p.count.isMultiple(of: 2),
                  let w = Spot.integer(data["width"] ?? (type == "label" ? 26 : 3)), (1...96).contains(w),
                  let angle = Spot.integer(data["rotation"] ?? 0), (-360...360).contains(angle) else { throw Problem("bad_tool") }
            let numbers = p.compactMap { Spot.integer($0) }
            guard numbers.count == p.count, numbers.allSatisfy({ (0...1000).contains($0) }) else { throw Problem("bad_tool") }
            switch type {
            case "line" where p.count >= 4, "polygon" where p.count >= 6, "curve" where p.count == 8,
                 "rect" where p.count == 4, "ellipse" where p.count == 4, "label" where p.count == 2: break
            default: throw Problem("bad_tool")
            }
            for field in ["color", "fill"] where data[field] != nil {
                guard let raw = data[field] as? String, raw.range(of: #"\A#[0-9A-Fa-f]{6}\z"#, options: .regularExpression) != nil else { throw Problem("bad_tool") }
            }
            if type == "label" {
                guard let value = data["label"] as? String, (1...80).contains(value.unicodeScalars.count),
                      value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { throw Problem("bad_tool") }
            } else if data["label"] != nil { throw Problem("bad_tool") }
            width = w; rotation = angle; coords = numbers; label = data["label"] as? String
            color = data["color"] as? String ?? "#2563EB"; fill = data["fill"] as? String
        }
        // Keep the original geometry and text local when only style changes.
        func updating(_ row: Packet) throws -> Shape {
            guard row["id"] as? String == id, row["kind"] as? String == "update", row.count > 2,
                  Set(row.keys).isSubset(of: ["id", "kind", "points", "color", "fill", "width", "rotation", "label"]) else { throw Problem("bad_tool") }
            var data: Packet = ["id": id, "kind": kind, "points": coords, "color": color, "width": width, "rotation": rotation]
            if let label { data["label"] = label }
            if let fill { data["fill"] = fill }
            for (field, value) in row where field != "id" && field != "kind" { data[field] = value }
            return try Shape(data)
        }
        // Bounding box of the control points before rotation, not rendered glyph bounds.
        var summary: Packet {
            let xs = stride(from: 0, to: coords.count, by: 2).map { coords[$0] }
            let ys = stride(from: 1, to: coords.count, by: 2).map { coords[$0] }
            let bounds = [xs.min() ?? 0, ys.min() ?? 0, xs.max() ?? 0, ys.max() ?? 0]
            var row: Packet = ["id": id, "kind": kind, "bounds": bounds, "color": color, "width": width, "rotation": rotation]
            if let fill { row["fill"] = fill }
            return row
        }
        private func ink(_ hex: String) -> NSColor {
            let n = Int(hex.dropFirst(), radix: 16) ?? 0
            return NSColor(srgbRed: CGFloat(n >> 16) / 255, green: CGFloat((n >> 8) & 255) / 255,
                           blue: CGFloat(n & 255) / 255, alpha: 1)
        }
        @MainActor func draw(_ size: CGSize) {
            let points = stride(from: 0, to: coords.count, by: 2).map {
                CGPoint(x: CGFloat(coords[$0]) * size.width / 1000, y: CGFloat(coords[$0 + 1]) * size.height / 1000)
            }
            guard let start = points.first else { return }
            let scale = min(size.width, size.height) / 1000
            let path = NSBezierPath()
            path.lineWidth = CGFloat(width) * scale; path.lineCapStyle = .round; path.lineJoinStyle = .round
            let bounds = points.reduce(CGRect(origin: start, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
            NSGraphicsContext.saveGraphicsState(); defer { NSGraphicsContext.restoreGraphicsState() }
            let transform = NSAffineTransform()
            transform.translateX(by: bounds.midX, yBy: bounds.midY); transform.rotate(byDegrees: CGFloat(rotation))
            transform.translateX(by: -bounds.midX, yBy: -bounds.midY); transform.concat()
            switch kind {
            case "label":
                (label ?? "").draw(at: start, withAttributes: [.foregroundColor: ink(color), .font: NSFont.systemFont(ofSize: path.lineWidth)])
                return
            case "ellipse": path.appendOval(in: bounds)
            case "rect": path.appendRect(bounds)
            case "curve": path.move(to: start); path.curve(to: points[3], controlPoint1: points[1], controlPoint2: points[2])
            default:
                path.move(to: start)
                for p in points.dropFirst() { path.line(to: p) }
                if kind == "polygon" { path.close() }
            }
            if let fill { ink(fill).setFill(); path.fill() }
            ink(color).setStroke(); path.stroke()
        }
    }
    private(set) var shapes: [Shape] = []
    func applying(_ rows: [Packet]) throws -> Artwork {
        guard (1...64).contains(rows.count) else { throw Problem("bad_tool") }
        var next = self, ids = Set<String>()
        for row in rows {
            guard let id = row["id"] as? String, ids.insert(id).inserted else { throw Problem("bad_tool") }
            let existing = next.shapes.firstIndex(where: { $0.id == id })
            if row["kind"] as? String == "update" {
                guard let index = existing else { throw Problem("assetVersion") }
                let updated = try next.shapes[index].updating(row)
                next.shapes[index] = updated
                continue
            }
            let shape = try Shape(row)
            if let index = existing {
                if shape.kind == "remove" { next.shapes.remove(at: index) } else { next.shapes[index] = shape }
            } else {
                guard shape.kind != "remove", next.shapes.count < 256 else { throw Problem("bad_tool") }
                next.shapes.append(shape)
            }
        }
        guard next != self else { throw Problem("assetVersion") }
        return next
    }
    func page(offset: Int) throws -> Packet {
        guard offset >= 0, offset < shapes.count else { throw Problem("assetVersion") }
        let rows = shapes.dropFirst(offset).prefix(64).map { $0.summary }
        return ["offset": offset, "total": shapes.count, "objects": rows]
    }
    @MainActor func png(size: CGSize) throws -> Data {
        let w = Int(size.width), h = Int(size.height)
        guard !shapes.isEmpty, w > 0, h > 0, w <= 8192, h <= 8192, w * h <= 16_000_000,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { throw Problem("assetExport") }
        NSGraphicsContext.saveGraphicsState(); defer { NSGraphicsContext.restoreGraphicsState() }
        let cg = context.cgContext
        cg.translateBy(x: 0, y: size.height); cg.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        cg.setFillColor(NSColor.white.cgColor); cg.fill(CGRect(origin: .zero, size: size))
        for shape in shapes { shape.draw(size) }
        guard let bytes = bitmap.representation(using: .png, properties: [:]),
              let decoded = NSBitmapImageRep(data: bytes), decoded.pixelsWide == w, decoded.pixelsHigh == h else { throw Problem("assetExport") }
        return bytes
    }
}

@MainActor final class ArtworkView: NSView {
    var scene = Artwork()
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        for shape in scene.shapes { shape.draw(bounds.size) }
    }
}
