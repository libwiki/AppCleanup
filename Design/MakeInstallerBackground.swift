import AppKit

let canvas = NSSize(width: 610, height: 320)
let ink = NSColor(srgbRed: 0.09, green: 0.15, blue: 0.17, alpha: 1)
let muted = NSColor(srgbRed: 0.25, green: 0.34, blue: 0.35, alpha: 1)
let teal = NSColor(srgbRed: 0.00, green: 0.43, blue: 0.39, alpha: 1)
let paper = NSColor(srgbRed: 0.95, green: 0.97, blue: 0.96, alpha: 1)
let border = NSColor(srgbRed: 0.85, green: 0.91, blue: 0.89, alpha: 1)

func rectangle(x: CGFloat, top: CGFloat, width: CGFloat, height: CGFloat) -> NSRect {
    NSRect(x: x, y: canvas.height - top - height, width: width, height: height)
}

func centeredText(_ text: String, top: CGFloat, size: CGFloat, weight: NSFont.Weight, color: NSColor) {
    let label = NSAttributedString(string: text, attributes: [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: color
    ])
    let dimensions = label.size()
    label.draw(at: NSPoint(x: (canvas.width - dimensions.width) / 2, y: canvas.height - top - dimensions.height))
}

func drawBackground(scale: Int) -> NSBitmapImageRep {
    let image = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(canvas.width) * scale, pixelsHigh: Int(canvas.height) * scale,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
    let transform = NSAffineTransform()
    transform.scale(by: CGFloat(scale))
    transform.concat()

    paper.setFill()
    NSBezierPath(rect: NSRect(origin: .zero, size: canvas)).fill()
    centeredText("拖动安装", top: 30, size: 29, weight: .bold, color: ink)
    centeredText("把左侧的「应用清理台」拖到右侧 Applications 文件夹。", top: 75,
                 size: 15, weight: .medium, color: muted)

    for center in [CGFloat(155), CGFloat(455)] {
        let plate = NSBezierPath(roundedRect: rectangle(x: center - 82, top: 118, width: 164, height: 126),
                                 xRadius: 18, yRadius: 18)
        NSColor.white.setFill()
        plate.fill()
        border.setStroke()
        plate.stroke()
    }

    let arrow = NSBezierPath()
    let y = canvas.height - 169
    arrow.move(to: NSPoint(x: 254, y: y))
    arrow.line(to: NSPoint(x: 356, y: y))
    arrow.move(to: NSPoint(x: 339, y: y + 16))
    arrow.line(to: NSPoint(x: 356, y: y))
    arrow.line(to: NSPoint(x: 339, y: y - 16))
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.lineWidth = 5
    teal.setStroke()
    arrow.stroke()

    centeredText("复制完成后，从「应用程序」打开。", top: 276, size: 13, weight: .regular, color: muted)
    NSGraphicsContext.restoreGraphicsState()
    image.size = canvas
    return image
}

let output = URL(fileURLWithPath: CommandLine.arguments[1])
let representations = [drawBackground(scale: 1), drawBackground(scale: 2)]
try NSBitmapImageRep.tiffRepresentationOfImageReps(in: representations)!.write(to: output, options: .atomic)
