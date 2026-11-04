// Renders the four bundled pictures (assets/backgrounds) from code, so each is Ciranda's own and
// reproducible: gradients, soft discs and a fine grain from a seeded generator, no photograph, no
// person, no place, no text. Run: swift scripts/render-backgrounds.swift <out dir>, then
// scripts/make-backgrounds.sh turns the PNGs into WebP (cwebp, no metadata) and thumbnails.
import CoreGraphics
import Foundation
import ImageIO

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
let width = 1280
let height = 720
let space = CGColorSpace(name: CGColorSpace.sRGB)!

// xorshift32: the same grain every run
struct Grain {
  var state: UInt32
  mutating func next() -> Double {
    state ^= state << 13
    state ^= state >> 17
    state ^= state << 5
    return Double(state) / Double(UInt32.max)
  }
}

func rgb(_ r: Double, _ g: Double, _ b: Double, _ a: Double = 1) -> CGColor {
  CGColor(colorSpace: space, components: [r, g, b, a])!
}

func canvas() -> CGContext {
  CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
}

// y measured from the top, as the eye reads a picture (CoreGraphics' origin is at the bottom)
func vertical(_ c: CGContext, _ stops: [(Double, CGColor)]) {
  let gradient = CGGradient(colorsSpace: space, colors: stops.map { $0.1 } as CFArray, locations: stops.map { CGFloat($0.0) })!
  c.drawLinearGradient(gradient, start: CGPoint(x: 0, y: height), end: CGPoint(x: 0, y: 0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
}

func glow(_ c: CGContext, x: Double, y: Double, radius: Double, _ color: CGColor, _ alpha: Double) {
  let clear = color.copy(alpha: 0)!
  let gradient = CGGradient(colorsSpace: space, colors: [color.copy(alpha: alpha)!, clear] as CFArray, locations: [0, 1])!
  let center = CGPoint(x: x, y: Double(height) - y)
  c.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
}

func grain(_ c: CGContext, seed: UInt32, amount: Double) {
  var g = Grain(state: seed)
  for _ in 0..<(width * height / 9) {
    let x = g.next() * Double(width)
    let y = g.next() * Double(height)
    let light = g.next() > 0.5
    c.setFillColor(light ? rgb(1, 1, 1, amount) : rgb(0, 0, 0, amount))
    c.fill(CGRect(x: x, y: y, width: 1.5, height: 1.5))
  }
}

func save(_ c: CGContext, _ name: String) {
  let url = URL(fileURLWithPath: out).appendingPathComponent(name + ".png")
  let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
  CGImageDestinationAddImage(dest, c.makeImage()!, nil)
  if !CGImageDestinationFinalize(dest) { fatalError("couldn't write \(name)") }
  print(url.path)
}

// Mist: a pale grey-lavender field, a faint softer band low in the frame (fog over water at dawn)
do {
  let c = canvas()
  vertical(c, [(0, rgb(0.80, 0.79, 0.86)), (0.55, rgb(0.86, 0.85, 0.89)), (1, rgb(0.74, 0.74, 0.80))])
  glow(c, x: 640, y: 520, radius: 900, rgb(0.95, 0.94, 0.96), 0.55)
  glow(c, x: 300, y: 560, radius: 420, rgb(0.92, 0.90, 0.95), 0.35)
  glow(c, x: 1000, y: 540, radius: 460, rgb(0.93, 0.92, 0.96), 0.35)
  grain(c, seed: 0x6d697374, amount: 0.025)
  save(c, "mist")
}

// Linen: a warm off-white plastered wall, soft light from the start edge, texture barely there
do {
  let c = canvas()
  let gradient = CGGradient(colorsSpace: space, colors: [rgb(0.96, 0.93, 0.87), rgb(0.88, 0.84, 0.77), rgb(0.80, 0.76, 0.69)] as CFArray, locations: [0, 0.55, 1])!
  c.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 360), end: CGPoint(x: 1280, y: 360), options: [])
  var g = Grain(state: 0x6c696e65)
  for _ in 0..<900 {
    let x = g.next() * Double(width), y = g.next() * Double(height)
    let r = 20 + g.next() * 70
    glow(c, x: x, y: y, radius: r, g.next() > 0.5 ? rgb(1, 0.98, 0.94) : rgb(0.70, 0.65, 0.58), 0.05)
  }
  grain(c, seed: 0x6c696e66, amount: 0.03)
  save(c, "linen")
}

// Lamp light: a dim room out of focus: warm amber glow at one side, deep umber elsewhere, bokeh
do {
  let c = canvas()
  vertical(c, [(0, rgb(0.16, 0.10, 0.07)), (1, rgb(0.10, 0.06, 0.05))])
  glow(c, x: 240, y: 300, radius: 640, rgb(0.95, 0.62, 0.28), 0.65)
  glow(c, x: 200, y: 260, radius: 220, rgb(1.0, 0.80, 0.50), 0.45)
  var g = Grain(state: 0x6c616d70)
  for _ in 0..<26 {
    let x = 80 + g.next() * 1150, y = 60 + g.next() * 600
    let r = 18 + g.next() * 46
    let warm = rgb(1.0, 0.70 + g.next() * 0.2, 0.35 + g.next() * 0.2)
    glow(c, x: x, y: y, radius: r, warm, 0.10 + g.next() * 0.16)
  }
  grain(c, seed: 0x6c616d71, amount: 0.02)
  save(c, "lamp")
}

// Dusk: deep blue-violet, lighter toward the top, a soft glow as a window at dusk
do {
  let c = canvas()
  vertical(c, [(0, rgb(0.32, 0.30, 0.52)), (0.5, rgb(0.17, 0.15, 0.33)), (1, rgb(0.09, 0.08, 0.19))])
  glow(c, x: 980, y: 210, radius: 520, rgb(0.66, 0.52, 0.80), 0.35)
  glow(c, x: 980, y: 210, radius: 180, rgb(0.86, 0.70, 0.86), 0.25)
  grain(c, seed: 0x6475736b, amount: 0.02)
  save(c, "dusk")
}
