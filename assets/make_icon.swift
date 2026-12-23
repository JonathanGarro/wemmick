// draws wemmick's app icon: a cream waveform over a soft shadow on the purple gradient it shares with
// screenbook and daybook. make_app.py uses assets/icon.png, edge to edge art that macos 26 masks to its
// own shape. run from the repo folder:
//   swift assets/make_icon.swift assets/icon.png
// the website's copies, which its css rounds:
//   swift assets/make_icon.swift --size 512 docs/icon.png
//   swift assets/make_icon.swift --size 64 docs/favicon.png
// with its corners already rounded and transparent, for places that don't round it themselves:
//   swift assets/make_icon.swift --rounded --size 512 icon-rounded.png

import AppKit
import CoreGraphics

// config

let canvas = 1024
let top = (r: 124, g: 110, b: 242)
let bottom = (r: 46, g: 36, b: 122)
let paper = (r: 250, g: 246, b: 238)
// the bars, left to right. make_default_icon in make_app.py has the same ones
let heights = [150, 320, 520, 370, 640, 450, 250, 410, 190]
let bar = 54
let gap = 37
// the same corner as the website's css
let cornerShare: CGFloat = 0.225

var args = Array(CommandLine.arguments.dropFirst())
let rounded = args.contains("--rounded")
args.removeAll { $0 == "--rounded" }
var size = canvas
if let i = args.firstIndex(of: "--size"), i + 1 < args.count, let n = Int(args[i + 1]), n > 0 {
    size = n
    args.removeSubrange(i...(i + 1))
}
let out = args.first ?? "assets/icon.png"

func rgb(_ c: (r: Int, g: Int, b: Int)) -> CGColor {
    CGColor(srgbRed: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1)
}

// drawing

func context(_ side: Int) -> CGContext {
    // the full bleed icon is opaque, so its png has no alpha channel
    let alpha: CGImageAlphaInfo = rounded ? .premultipliedLast : .noneSkipLast
    let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: alpha.rawValue)!
    ctx.interpolationQuality = .high
    return ctx
}

func drawIcon(_ ctx: CGContext) {
    let side = CGFloat(canvas)
    if rounded {
        let radius = side * cornerShare
        ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: side, height: side),
                           cornerWidth: radius, cornerHeight: radius, transform: nil))
        ctx.clip()
    }
    // flip to top down coordinates
    ctx.translateBy(x: 0, y: side)
    ctx.scaleBy(x: 1, y: -1)

    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                              colors: [rgb(top), rgb(bottom)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: side), options: [])

    // the bars cast one shadow together
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 40, color: CGColor(gray: 0, alpha: 0.30))
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.setFillColor(rgb(paper))
    let left = (canvas - (heights.count * bar + (heights.count - 1) * gap)) / 2
    for (i, h) in heights.enumerated() {
        // a pixel wider and taller than the numbers, as pillow draws them
        let rect = CGRect(x: left + i * (bar + gap), y: canvas / 2 - h / 2, width: bar + 1, height: h + 1)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: rect.width / 2, cornerHeight: rect.width / 2, transform: nil))
    }
    ctx.fillPath()
    ctx.endTransparencyLayer()
}

// main

// always drawn at full size and scaled down after, since shadows don't scale with the context
let full = context(canvas)
drawIcon(full)
var image = full.makeImage()!
if size != canvas {
    let small = context(size)
    small.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
    image = small.makeImage()!
}
try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("Wrote \(out)")
