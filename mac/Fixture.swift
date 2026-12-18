import CoreGraphics
import CoreText
import Foundation

/// A fictitious file browser. The benchmark always generates its pixels in memory:
/// there is no input file, foreground app or capture permission on this path.
struct LabCase {
    let id: String
    let target: String
    /// Half-open rectangle in the source JPEG, origin at its top left. nil = absent.
    let box: CGRect?

    var simulatedPoint: (Int, Int) {
        guard let box else { return (0, 0) }
        return (Int((box.midX * 1000 / CGFloat(LabBoard.width)).rounded()),
                Int((box.midY * 1000 / CGFloat(LabBoard.height)).rounded()))
    }
}

enum LabBoard {
    static let width = 2880, height = 1800
    private static let scale: CGFloat = 2
    private static let sidebar = ["Overview", "Library", "Starred", "Archive"]
    private static let files = ["Aurora", "Birch", "Cobalt", "Delta", "Ember", "Fjord"]
    private static let toolbar = CGRect(x: 1196, y: 110, width: 140, height: 44)
    private static let next = CGRect(x: 1250, y: 796, width: 86, height: 36)
    private static func nav(_ i: Int) -> CGRect {
        CGRect(x: 100, y: 192 + CGFloat(i) * 56, width: 196, height: 42)
    }
    private static func open(_ i: Int) -> CGRect {
        CGRect(x: 1142, y: 259 + CGFloat(i) * 86, width: 86, height: 34)
    }
    private static func more(_ i: Int) -> CGRect {
        CGRect(x: 1298, y: 262 + CGFloat(i) * 86, width: 28, height: 28)
    }
    static let cases: [LabCase] = {
        func target(_ id: String, _ text: String, _ rect: CGRect) -> LabCase {
            LabCase(id: id, target: text, box: rect.applying(CGAffineTransform(scaleX: scale, y: scale)))
        }
        return [
            target("toolbar", "工具栏右上角写着 New folder 的按钮", toolbar),
            target("sidebar", "左侧边栏中的 Starred 项", nav(2)),
            target("row", "Cobalt 所在行右侧的 Open 按钮", open(2)),
            target("small", "Ember 行最右侧的三个点更多按钮", more(4)),
            target("footer", "列表下方右下角的 Next 翻页按钮", next),
            LabCase(id: "missing", target: "右上角写着 Export PDF 的按钮", box: nil)
        ]
    }()

    static func image() throws -> CGImage {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw Problem("capture") }
        ctx.scaleBy(x: scale, y: scale)
        let h = CGFloat(height) / scale
        func color(_ rgb: Int) -> CGColor {
            CGColor(red: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
        func fill(_ r: CGRect, _ rgb: Int, radius: CGFloat = 0) {
            let flipped = CGRect(x: r.minX, y: h - r.maxY, width: r.width, height: r.height)
            ctx.setFillColor(color(rgb))
            if radius == 0 { ctx.fill(flipped) }
            else {
                ctx.addPath(CGPath(roundedRect: flipped, cornerWidth: radius, cornerHeight: radius, transform: nil))
                ctx.fillPath()
            }
        }
        func text(_ value: String, _ x: CGFloat, _ baseline: CGFloat, _ size: CGFloat,
                  _ rgb: Int, bold: Bool = false, center: Bool = false) {
            let face = bold ? "HelveticaNeue-Bold" : "HelveticaNeue"
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(face as CFString, size, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color(rgb)]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: value, attributes: attrs) as CFAttributedString)
            let dx = center ? CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) / 2 : 0
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: x - dx, y: h - baseline)
            CTLineDraw(line, ctx)
        }
        let ink = 0x1B283B, muted = 0x68788D, blue = 0x2854D1
        fill(CGRect(x: 0, y: 0, width: 1440, height: h), 0xDBE3F0)
        fill(CGRect(x: 66, y: 42, width: 1308, height: 818), 0xFFFFFF, radius: 18)
        fill(CGRect(x: 67, y: 43, width: 251, height: 816), 0xF4F7FB, radius: 17)
        for (i, c) in [0xE5796C, 0xECBB58, 0x59BC84].enumerated() {
            fill(CGRect(x: 94 + CGFloat(i) * 21, y: 65, width: 12, height: 12), c, radius: 6)
        }
        text("Fieldnotes", 112, 143, 26, ink, bold: true)
        for (i, name) in sidebar.enumerated() {
            let r = nav(i)
            if i == 1 { fill(r, 0xDFE9FF, radius: 9) }
            text(name, r.minX + 18, r.midY + 6, 17, i == 1 ? blue : muted, bold: i == 1)
        }
        text("Library", 360, 145, 34, ink, bold: true)
        fill(toolbar, blue, radius: 10)
        text("New folder", toolbar.midX, toolbar.midY + 6, 16, 0xFFFFFF, bold: true, center: true)
        text("NAME", 368, 211, 12, muted, bold: true)
        text("TYPE", 760, 211, 12, muted, bold: true)
        text("ITEMS", 925, 211, 12, muted, bold: true)
        for (i, name) in files.enumerated() {
            let button = open(i), dots = more(i), y = button.midY
            fill(CGRect(x: 360, y: y - 43, width: 976, height: 1), 0xE8EDF5)
            fill(CGRect(x: 370, y: y - 11, width: 28, height: 22), 0x92B4F0, radius: 4)
            text(name, 420, y + 6, 18, ink, bold: true)
            text("Folder", 760, y + 5, 16, muted)
            text(String([32, 18, 45, 12, 25, 51][i]), 925, y + 5, 16, muted)
            fill(button, 0xE9EFFF, radius: 8)
            text("Open", button.midX, y + 5, 15, blue, bold: true, center: true)
            fill(dots, 0xF2F5F9, radius: 6)
            for offset in [CGFloat(-6), CGFloat(0), CGFloat(6)] {
                fill(CGRect(x: dots.midX + offset - 1.8, y: y - 1.8, width: 3.6, height: 3.6), ink, radius: 1.8)
            }
        }
        text("Page 1 of 3", 368, 820, 15, muted)
        fill(next, 0xE9EFFF, radius: 8)
        text("Next", next.midX, next.midY + 5, 15, blue, bold: true, center: true)
        guard let image = ctx.makeImage() else { throw Problem("capture") }
        return image
    }
}
