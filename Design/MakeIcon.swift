import AppKit
import Foundation

let target = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)

func draw(_ size: Int) throws -> Data {
    let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
        let s = CGFloat(size) / 1024
        let inset = 91 * s
        let background = NSBezierPath(roundedRect: CGRect(x: inset, y: inset, width: 842 * s, height: 842 * s),
                                      xRadius: 191 * s, yRadius: 191 * s)
        let top = NSColor(srgbRed: 0.03, green: 0.56, blue: 0.49, alpha: 1)
        let bottom = NSColor(srgbRed: 0.01, green: 0.32, blue: 0.30, alpha: 1)
        NSGradient(starting: bottom, ending: top)?.draw(in: background, angle: 110)
        let tray = NSBezierPath()
        let points: [(CGFloat, CGFloat)] = [(264, 482), (338, 669), (686, 669), (760, 482),
                                           (760, 369), (735, 344), (289, 344), (264, 369)]
        tray.move(to: CGPoint(x: points[0].0 * s, y: points[0].1 * s))
        for (x, y) in points.dropFirst() { tray.line(to: CGPoint(x: x * s, y: y * s)) }
        tray.close()
        tray.move(to: CGPoint(x: 264 * s, y: 482 * s))
        for (x, y) in [(425.0, 482.0), (465.0, 438.0), (559.0, 438.0), (599.0, 482.0), (760.0, 482.0)] {
            tray.line(to: CGPoint(x: x * s, y: y * s))
        }
        tray.lineWidth = 31 * s
        tray.lineJoinStyle = .round
        tray.lineCapStyle = .round
        NSColor.white.setStroke()
        tray.stroke()
        return true
    }
    let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
    return rep.representation(using: .png, properties: [:])!
}

for dimension in [16, 32, 128, 256, 512] {
    try draw(dimension).write(to: target.appendingPathComponent("icon_\(dimension)x\(dimension).png"))
    try draw(dimension * 2).write(to: target.appendingPathComponent("icon_\(dimension)x\(dimension)@2x.png"))
}
