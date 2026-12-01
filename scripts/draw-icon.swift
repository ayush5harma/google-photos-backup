// Draws the app icon and writes every checked-in copy of it:
//
//   swift scripts/draw-icon.swift            (from the repository root)
//
//   docs/app-icon.png, docs/app-icon-dark.png          1024 px masters
//   Android/.../drawable/app_icon.png (+ -night)       the same tiles, for the in-app header
//   Android/.../drawable/launcher_mark.png             the mark alone, for the adaptive icon
//   Windows/.../Assets/app-icon.ico, app-icon-dark.ico 16 to 256 px, each size drawn, not scaled
//
// The mark is a camera aperture folded from paper: six blades around a
// hexagonal opening, each blade two facets, the one tucked under its
// neighbour in shade. The colours run once round the wheel from mint to
// orchid. The tile is black in both appearances; the dark one is a little
// deeper and its colours are held back so the Dock does not glare at night.
//
// docs/ICON.md describes the design and what to check after changing it.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let space = CGColorSpace(name: CGColorSpace.sRGB)!
let canvas: CGFloat = 1024

func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}
func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map(\.1) as CFArray, locations: stops.map(\.0))!
}
func stroked(_ path: CGPath, _ width: CGFloat) -> CGPath {
    path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
}
/// A convex outline with its corners rounded to radius `r`.
func roundConvex(_ path: CGPath, _ r: CGFloat) -> CGPath {
    let eroded = path.subtracting(stroked(path, 2 * r))
    return eroded.union(stroked(eroded, 2 * r))
}
func poly(_ points: [CGPoint]) -> CGPath {
    let path = CGMutablePath()
    path.addLines(between: points)
    path.closeSubpath()
    return path
}

struct Facet { var path: CGPath; var from: UInt32; var to: UInt32 }
typealias Blade = [Facet]

// (lit from, lit to, shade from, shade to) per blade, clockwise from the top.
let palette: [(UInt32, UInt32, UInt32, UInt32)] = [
    (0xB6FFE4, 0x74F0C8, 0x34C9A0, 0x129C7C), // mint
    (0x9CF3F7, 0x52DCEA, 0x1FB2CC, 0x0C86A6), // turquoise
    (0x9FD4FF, 0x5CAEFF, 0x2F86F0, 0x1560C8), // sky
    (0xA9B4FF, 0x7586FF, 0x4A58E8, 0x2D36BC), // blue
    (0xCDB8FF, 0xA88BFF, 0x7C5AEE, 0x5936C4), // lavender
    (0xF0C2FF, 0xDC96FA, 0xB45FE0, 0x8A3BB8), // orchid
]

func dimmed(_ hex: UInt32) -> UInt32 {
    [16, 8, 0].reduce(0) { acc, shift in acc | UInt32((CGFloat((hex >> shift) & 0xFF) * 0.88).rounded()) << shift }
}

/// The six blades on a 1024 canvas, the mark centred and reaching radius 452.
func mark(dark: Bool) -> [Blade] {
    let c = p(512, 512)
    let outerRadius: CGFloat = 452, opening: CGFloat = 150
    func polar(_ radius: CGFloat, _ turns: CGFloat) -> CGPoint {
        let a = (0.25 - turns) * 2 * .pi // clockwise from the top
        return p(c.x + radius * cos(a), c.y + radius * sin(a))
    }
    let inner = (0..<6).map { polar(opening, CGFloat($0) / 6) }
    // Each side of the opening, carried on until it meets the outer circle:
    // that line is the edge one blade shows above the next.
    let rim = (0..<6).map { k -> CGPoint in
        let a = inner[k], b = inner[(k + 1) % 6]
        let d = p(b.x - a.x, b.y - a.y), f = p(a.x - c.x, a.y - c.y)
        let qa = d.x * d.x + d.y * d.y, qb = 2 * (f.x * d.x + f.y * d.y), qc = f.x * f.x + f.y * f.y - outerRadius * outerRadius
        let t = (-qb + (qb * qb - 4 * qa * qc).squareRoot()) / (2 * qa)
        return p(a.x + d.x * t, a.y + d.y * t)
    }
    let silhouette = roundConvex(poly(rim), 26).subtracting(poly(inner))
    return (0..<6).map { k in
        let i0 = inner[k], i1 = inner[(k + 1) % 6], p1 = rim[k], p0 = rim[(k + 5) % 6]
        let (lf, lt, sf, st) = palette[k]
        func tone(_ hex: UInt32) -> UInt32 { dark ? dimmed(hex) : hex }
        return [
            Facet(path: poly([i0, i1, p0]).intersection(silhouette), from: tone(sf), to: tone(st)),
            Facet(path: poly([i1, p1, p0]).intersection(silhouette), from: tone(lf), to: tone(lt)),
        ]
    }
}

/// Apple's continuous-corner rounded rectangle.
func squircle(_ rect: CGRect, radius r: CGFloat) -> CGPath {
    let corner: [(CGPoint, CGPoint, CGPoint)] = [
        (p(1.08849, 0), p(0.86840, 0), p(0.66993, 0.06480)),
        (p(0.37282, 0.16906), p(0.16906, 0.37282), p(0.06480, 0.66993)),
        (p(0, 0.86840), p(0, 1.08849), p(0, 1.52866)),
    ]
    let frames: [(CGPoint, CGVector, CGVector)] = [
        (p(rect.maxX, rect.maxY), CGVector(dx: -1, dy: 0), CGVector(dx: 0, dy: -1)),
        (p(rect.maxX, rect.minY), CGVector(dx: 0, dy: 1), CGVector(dx: -1, dy: 0)),
        (p(rect.minX, rect.minY), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: 1)),
        (p(rect.minX, rect.maxY), CGVector(dx: 0, dy: -1), CGVector(dx: 1, dy: 0)),
    ]
    let path = CGMutablePath()
    for (index, (origin, back, down)) in frames.enumerated() {
        func map(_ q: CGPoint) -> CGPoint { p(origin.x + (back.dx * q.x + down.dx * q.y) * r, origin.y + (back.dy * q.x + down.dy * q.y) * r) }
        let start = map(p(1.52866, 0))
        if index == 0 { path.move(to: start) } else { path.addLine(to: start) }
        for (c1, c2, end) in corner { path.addCurve(to: map(end), control1: map(c1), control2: map(c2)) }
    }
    path.closeSubpath()
    return path
}

enum Style {
    /// The macOS tile: 824 of 1024 with a transparent margin and a drop shadow.
    case tile
    /// The tile out to the edge of the canvas, for Windows, where icons carry no margin.
    case fullTile
    /// The mark alone on a clear canvas, inside the part of an Android
    /// adaptive icon that no launcher mask cuts (the middle 61%).
    case markOnly
}

func render(size: Int, dark: Bool, style: Style) -> CGImage {
    let s = CGFloat(size)
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    // Below 48 px the facet highlights are thinner than a pixel and only blur the mark.
    let small = size < 48
    let tile: CGRect
    switch style {
    case .tile: tile = CGRect(x: s * 100 / 1024, y: s * 100 / 1024, width: s * 824 / 1024, height: s * 824 / 1024)
    case .fullTile: tile = CGRect(x: 0, y: 0, width: s, height: s).insetBy(dx: s * 0.02, dy: s * 0.02)
    case .markOnly: tile = CGRect(x: 0, y: 0, width: s, height: s).insetBy(dx: s * 0.195, dy: s * 0.195)
    }
    let tilePath = squircle(tile, radius: tile.width * 0.225)
    if style != .markOnly {
        if style == .tile {
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -s * 10 / 1024), blur: s * 22 / 1024, color: rgb(0, 0.32))
            ctx.addPath(tilePath)
            ctx.setFillColor(rgb(0))
            ctx.fillPath()
            ctx.restoreGState()
        }
        ctx.saveGState()
        ctx.addPath(tilePath)
        ctx.clip()
        ctx.drawLinearGradient(gradient([(0, rgb(dark ? 0x141416 : 0x1C1C1F)), (1, rgb(0))]), start: p(0, tile.maxY), end: p(0, tile.maxY - tile.height * 0.7), options: [.drawsAfterEndLocation])
        ctx.restoreGState()
    }

    ctx.saveGState()
    if style != .markOnly {
        ctx.addPath(tilePath)
        ctx.clip()
    }
    ctx.translateBy(x: tile.minX, y: tile.minY)
    ctx.scaleBy(x: tile.width / canvas, y: tile.height / canvas)
    let px = canvas / tile.width
    for blade in mark(dark: dark) {
        // Each blade casts onto the one before it, which is what folds the wheel.
        let outline = blade.dropFirst().reduce(blade[0].path) { $0.union($1.path) }
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -tile.width * 8 / 824), blur: tile.width * 22 / 824, color: rgb(0, 0.55))
        ctx.addPath(outline)
        ctx.setFillColor(rgb(0))
        ctx.fillPath()
        ctx.restoreGState()
        for facet in blade {
            let box = facet.path.boundingBoxOfPath
            ctx.saveGState()
            ctx.addPath(facet.path)
            ctx.clip()
            ctx.drawLinearGradient(gradient([(0, rgb(facet.from)), (1, rgb(facet.to))]), start: p(box.minX, box.maxY), end: p(box.maxX, box.minY), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            if !small {
                ctx.addPath(facet.path)
                ctx.setLineWidth(4 * max(px, 1))
                ctx.replacePathWithStrokedPath()
                ctx.clip()
                ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, 0.6)), (0.5, rgb(0xFFFFFF, 0.08)), (1, rgb(0xFFFFFF, 0.2))]), start: p(0, box.maxY), end: p(0, box.minY), options: [])
            }
            ctx.restoreGState()
        }
    }
    ctx.restoreGState()

    if style != .markOnly {
        ctx.saveGState()
        ctx.addPath(tilePath)
        ctx.clip()
        ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, 0.08)), (1, rgb(0xFFFFFF, 0))]), start: p(0, tile.maxY), end: p(0, tile.midY + tile.height * 0.12), options: [])
        ctx.restoreGState()
        ctx.saveGState()
        ctx.addPath(tilePath)
        ctx.setLineWidth(max(tile.width * 6 / 824, 1))
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        ctx.drawLinearGradient(gradient([(0, rgb(0xFFFFFF, small ? 0.3 : 0.4)), (0.5, rgb(0xFFFFFF, 0.1)), (1, rgb(0xFFFFFF, 0.22))]), start: p(0, tile.maxY), end: p(0, tile.minY), options: [])
        ctx.restoreGState()
    }
    return ctx.makeImage()!
}

func png(_ image: CGImage) -> Data {
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { fatalError("could not encode a PNG") }
    return data as Data
}

/// An ICO whose entries are PNGs, which Windows has read at every size since Vista.
func ico(dark: Bool) -> Data {
    let entries = [16, 24, 32, 48, 64, 128, 256].map { ($0, png(render(size: $0, dark: dark, style: .fullTile))) }
    func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)] }
    func le32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8((value >> ($0 * 8)) & 0xFF) } }
    var header = le16(0) + le16(1) + le16(entries.count)
    var offset = 6 + 16 * entries.count
    for (size, data) in entries {
        // Width and height are one byte each; 0 stands for 256.
        header += [UInt8(size % 256), UInt8(size % 256), 0, 0] + le16(1) + le16(32) + le32(data.count) + le32(offset)
        offset += data.count
    }
    return entries.reduce(Data(header)) { $0 + $1.1 }
}

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
guard FileManager.default.fileExists(atPath: root.appendingPathComponent("docs/ICON.md").path) else {
    fputs("draw-icon: run from the repository root\n", stderr)
    exit(1)
}
func write(_ data: Data, _ path: String) {
    do {
        try data.write(to: root.appendingPathComponent(path))
        print("wrote \(path) (\(data.count) bytes)")
    } catch {
        fputs("draw-icon: \(path): \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

let light = png(render(size: 1024, dark: false, style: .tile))
let night = png(render(size: 1024, dark: true, style: .tile))
write(light, "docs/app-icon.png")
write(night, "docs/app-icon-dark.png")
// The in-app header draws these at 48 dp; 512 px covers every density.
write(png(render(size: 512, dark: false, style: .tile)), "Android/app/src/main/res/drawable/app_icon.png")
write(png(render(size: 512, dark: true, style: .tile)), "Android/app/src/main/res/drawable-night/app_icon.png")
// 108 dp at xxxhdpi.
write(png(render(size: 432, dark: false, style: .markOnly)), "Android/app/src/main/res/drawable/launcher_mark.png")
write(ico(dark: false), "Windows/GooglePhotosBackup.App/Assets/app-icon.ico")
write(ico(dark: true), "Windows/GooglePhotosBackup.App/Assets/app-icon-dark.ico")
