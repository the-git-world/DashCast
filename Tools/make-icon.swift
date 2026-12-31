// Draws the app icon: the rider's orange arrow from the dash map on a dark background. Usage: swift Tools/make-icon.swift <out.png>
import AppKit
let n = 1024.0, space = CGColorSpace(name: CGColorSpace.sRGB)!
let c = CGContext(data: nil, width: 1024, height: 1024, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func rgb(_ r: Double, _ g: Double, _ b: Double) -> CGColor { CGColor(colorSpace: space, components: [r / 255, g / 255, b / 255, 1])! }
func fade(_ a: CGColor, _ b: CGColor) -> CGGradient { CGGradient(colorsSpace: space, colors: [a, b] as CFArray, locations: [0, 1])! }
c.drawLinearGradient(fade(rgb(44, 46, 52), rgb(12, 13, 16)), start: .init(x: 0, y: n), end: .init(x: 0, y: 0), options: [])
func shape(_ points: [(Double, Double)]) -> CGPath {
    let p = CGMutablePath(); p.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) }); p.closeSubpath()
    return p.union(p.copy(strokingWithWidth: 56, lineCap: .round, lineJoin: .round, miterLimit: 10))
}
let arrow = shape([(512, 806), (752, 250), (512, 356), (272, 250)])
c.saveGState(); c.addPath(arrow); c.clip()
c.drawLinearGradient(fade(rgb(255, 159, 44), rgb(255, 94, 18)), start: .init(x: 0, y: 834), end: .init(x: 0, y: 222), options: [])
c.setFillColor(CGColor(colorSpace: space, components: [0, 0, 0, 0.13])!); c.fill(CGRect(x: 512, y: 0, width: 512, height: 1024)) // the folded half
c.restoreGState()
try! NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
