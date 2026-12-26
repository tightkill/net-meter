#!/usr/bin/env swift
import AppKit
import Foundation

// 生成 NetMeter 的 App 图标：深蓝渐变底 + 白色下行箭头 / 橙色上行箭头 + 底部流量波形。
// 用法：swift Resources/generate_app_icon.swift Resources/AppIcon.iconset
// 然后用 iconutil -c icns Resources/AppIcon.iconset -o Resources/AppIcon.icns。

let outputDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset")

let variants: [(name: String, pixels: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

func drawIcon(pixels: Int) -> Data? {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixels,
        pixelsHigh: pixels,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    let size = CGFloat(pixels)
    rep.size = NSSize(width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = context
    context.imageInterpolation = .high

    // 透明画布
    NSColor.clear.setFill()
    NSRect(x: 0, y: 0, width: size, height: size).fill()

    // 设计坐标系：0…1024，y 向下；转换为 AppKit 的 y 向上坐标。
    let k = size / 1024
    func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
        NSPoint(x: x * k, y: size - y * k)
    }
    func polygon(_ points: [(CGFloat, CGFloat)]) -> NSBezierPath {
        let path = NSBezierPath()
        for (index, p) in points.enumerated() {
            let q = pt(p.0, p.1)
            if index == 0 { path.move(to: q) } else { path.line(to: q) }
        }
        path.close()
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        return path
    }
    func fillGradient(_ path: NSBezierPath, _ gradient: NSGradient, angle: CGFloat) {
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        gradient.draw(in: path.bounds, angle: angle)
        NSGraphicsContext.restoreGraphicsState()
    }
    // Catmull-Rom 转三次贝塞尔，让波形平滑
    func smoothPath(_ points: [(CGFloat, CGFloat)], tension: CGFloat = 0.5) -> NSBezierPath {
        let path = NSBezierPath()
        guard points.count > 1 else { return path }
        let p = points.map { pt($0.0, $0.1) }
        path.move(to: p[0])
        for i in 0..<(p.count - 1) {
            let p0 = i == 0 ? p[0] : p[i - 1]
            let p1 = p[i]
            let p2 = p[i + 1]
            let p3 = i + 2 < p.count ? p[i + 2] : p[p.count - 1]
            let c1 = NSPoint(x: p1.x + (p2.x - p0.x) * tension / 3, y: p1.y + (p2.y - p0.y) * tension / 3)
            let c2 = NSPoint(x: p2.x - (p3.x - p1.x) * tension / 3, y: p2.y - (p3.y - p1.y) * tension / 3)
            path.curve(to: p2, controlPoint1: c1, controlPoint2: c2)
        }
        return path
    }

    // macOS 图标留白与圆角
    let inset = size * 0.075
    let iconRect = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let radius = iconRect.width * 0.225
    let shape = NSBezierPath(roundedRect: iconRect, xRadius: radius, yRadius: radius)

    // 底部软阴影
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.30)
    shadow.shadowBlurRadius = size * 0.045
    shadow.shadowOffset = NSSize(width: 0, height: -size * 0.02)
    shadow.set()
    color(0x0A1B3D).setFill()
    shape.fill()
    NSGraphicsContext.restoreGraphicsState()

    // 渐变底 + 光感
    NSGraphicsContext.saveGraphicsState()
    shape.addClip()

    let bgGradient = NSGradient(colorsAndLocations:
        (color(0x0C1E52), 0.0),
        (color(0x17409E), 0.52),
        (color(0x2C7FE0), 1.0)
    )!
    bgGradient.draw(in: iconRect, angle: -55)

    // 左上提亮、右下压暗
    let sheen = NSGradient(colorsAndLocations:
        (NSColor.white.withAlphaComponent(0.22), 0.0),
        (NSColor.white.withAlphaComponent(0.0), 0.46),
        (color(0x061233).withAlphaComponent(0.0), 0.56),
        (color(0x061233).withAlphaComponent(0.30), 1.0)
    )!
    sheen.draw(in: NSBezierPath(rect: iconRect), angle: -55)

    // 符号背后的柔光，把双箭头从底色里托出来
    let glow = NSGradient(colorsAndLocations:
        (color(0x8FD4FF, 0.22), 0.0),
        (color(0x8FD4FF, 0.0), 1.0)
    )!
    glow.draw(
        fromCenter: pt(512, 480),
        radius: 0,
        toCenter: pt(512, 480),
        radius: 360 * k,
        options: []
    )

    // 底部流量波形（低不透明度，只作底纹）
    let wavePoints: [(CGFloat, CGFloat)] = [
        (140, 866), (198, 858), (256, 864), (312, 840),
        (368, 856), (424, 846), (480, 864), (536, 844),
        (592, 860), (648, 850), (704, 868), (760, 838),
        (816, 856), (864, 848), (884, 856),
    ]
    let wavePath = smoothPath(wavePoints)
    wavePath.lineWidth = max(1, 7 * k)
    wavePath.lineJoinStyle = .round
    wavePath.lineCapStyle = .round
    let waveArea = smoothPath(wavePoints)
    waveArea.line(to: pt(884, 902))
    waveArea.line(to: pt(140, 902))
    waveArea.close()
    let waveGradient = NSGradient(colorsAndLocations:
        (color(0x9BDBFF, 0.32), 0.0),
        (color(0x9BDBFF, 0.03), 1.0)
    )!
    fillGradient(waveArea, waveGradient, angle: -90)
    color(0xBFE7FF, 0.55).setStroke()
    wavePath.stroke()

    NSGraphicsContext.restoreGraphicsState()

    // 内描边高光
    NSGraphicsContext.saveGraphicsState()
    let stroke = NSBezierPath(
        roundedRect: iconRect.insetBy(dx: size * 0.006, dy: size * 0.006),
        xRadius: radius,
        yRadius: radius
    )
    stroke.lineWidth = max(1, size * 0.012)
    NSColor.white.withAlphaComponent(0.26).setStroke()
    stroke.stroke()
    NSGraphicsContext.restoreGraphicsState()

    // 双箭头：左下行（冷白），右上行（暖橙）
    let arrowStroke = 20 * k
    let downArrow = polygon([
        (304, 232), (412, 232), (412, 636),
        (486, 636), (358, 764), (230, 636),
        (304, 636),
    ])
    let upArrow = polygon([
        (666, 260), (794, 388), (720, 388),
        (720, 790), (612, 790), (612, 388),
        (538, 388),
    ])

    func drawArrow(_ path: NSBezierPath, base: NSColor, shadowColor: NSColor, gradient: NSGradient, angle: CGFloat) {
        NSGraphicsContext.saveGraphicsState()
        let arrowShadow = NSShadow()
        arrowShadow.shadowColor = shadowColor
        arrowShadow.shadowBlurRadius = size * 0.032
        arrowShadow.shadowOffset = NSSize(width: 0, height: -size * 0.016)
        arrowShadow.set()
        base.setFill()
        path.fill()
        base.setStroke()
        path.lineWidth = arrowStroke
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()
        fillGradient(path, gradient, angle: angle)
        // 渐变后补回圆角描边，避免裁剪边缘出现锯齿
        base.setStroke()
        path.lineWidth = arrowStroke
        path.stroke()
    }

    let downGradient = NSGradient(colorsAndLocations:
        (color(0xFFFFFF), 0.0),
        (color(0xC4E2FF), 1.0)
    )!
    drawArrow(
        downArrow,
        base: color(0xD8EBFF),
        shadowColor: color(0x051336, 0.45),
        gradient: downGradient,
        angle: -90
    )

    let upGradient = NSGradient(colorsAndLocations:
        (color(0xFFD97E), 0.0),
        (color(0xFF9440), 1.0)
    )!
    drawArrow(
        upArrow,
        base: color(0xFFA34C),
        shadowColor: color(0x051336, 0.45),
        gradient: upGradient,
        angle: -90
    )

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
for variant in variants {
    guard let data = drawIcon(pixels: variant.pixels) else {
        fputs("无法绘制 \(variant.name)\n", stderr)
        exit(1)
    }
    try data.write(to: outputDir.appendingPathComponent(variant.name))
}
print("Wrote \(variants.count) icons to \(outputDir.path)")
