// make-video.swift — turns the demo's real screen captures into a short,
// captioned video (MP4) and a looping GIF, for people who are not
// programmers. Uses only what ships with macOS: no ffmpeg to install.
//
//   swift make-video.swift FRAMES_DIR OUT_DIR
//   swift make-video.swift FRAMES_DIR OUT_DIR --stills 6 12.5   (check frames)
//
// FRAMES_DIR holds the captures named in `scenes` below (taken from the
// test VM while driving Tidegate's menu). OUT_DIR gets tidegate-demo.mp4,
// tidegate-demo.gif and tidegate-demo-poster.png (the README's thumbnail).
//
// Every picture is a real capture. What is drawn here is only framing:
// motion, a ring on what to look at, and one diagram of the idea.
//
// WATCH OUT: captions are the whole story for a muted viewer. Keep each one
// short enough to read twice in the scene's time.

import AppKit
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - The story

/// How a scene places its picture.
enum Layout {
    case title                  // the logo and words, centred
    case side                   // a menu left, words right
    case full                   // a wide picture (the screen), words below
    case diagram                // the gate, drawn: what "away" means
    case end                    // the logo, the proof as a badge, the link
}

struct Scene {
    var image: String? = nil
    let layout: Layout
    var kicker = ""             // the small label above the heading
    let heading: String
    let words: String
    let seconds: Double
    var tint = blue             // the glow behind the picture
    /// The part of the capture to show, in its pixels (top-left origin).
    /// For a menu: exactly its panel, so its rounded corners come out clean.
    var crop: CGRect? = nil
    /// What to look at, as fractions 0...1 of the shown picture: ringed.
    var focus: CGRect? = nil
}

let blue = NSColor(calibratedRed: 0.27, green: 0.55, blue: 1.0, alpha: 1)
let green = NSColor(calibratedRed: 0.25, green: 0.80, blue: 0.45, alpha: 1)
let red = NSColor(calibratedRed: 1.0, green: 0.32, blue: 0.30, alpha: 1)
let orange = NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.20, alpha: 1)

/// A menu panel in its capture, found from where brightness jumps at its
/// outline. The menu is 333 px wide in every capture; only its height varies.
func panel(top: CGFloat, bottom: CGFloat) -> CGRect {
    CGRect(x: 13, y: top, width: 333, height: bottom - top)
}

let scenes: [Scene] = [
    Scene(layout: .title,
          heading: "Tidegate",
          words: "Your Mac's internet, open only when you need it.",
          seconds: 4.5, tint: green),
    Scene(image: "01-menu-off.jpg", layout: .side, kicker: "THE SWITCH",
          heading: "A switch in your menu bar",
          words: "Tidegate sits at the top of your screen. Off means normal internet.",
          seconds: 5, crop: panel(top: 5, bottom: 220),
          focus: CGRect(x: 0.75, y: 0.13, width: 0.21, height: 0.27)),
    Scene(image: "03-menu-protecting.jpg", layout: .side, kicker: "TURN IT ON",
          heading: "One click",
          words: "Websites and calls work as before. The first week it only watches and learns.",
          seconds: 5.5, tint: green, crop: panel(top: 6, bottom: 279),
          focus: CGRect(x: 0.04, y: 0.05, width: 0.92, height: 0.32)),
    // Cropped: the left holds the desktop's weather widget (it names a
    // city) and the bottom the Dock.
    Scene(image: "04-browsing-helper-appears.jpg", layout: .full, kicker: "EVERYDAY USE",
          heading: "You keep browsing as normal",
          words: "Nothing feels different. But look at the top right corner…",
          seconds: 5.5, crop: CGRect(x: 247, y: 0, width: 1209, height: 681),
          focus: CGRect(x: 0.80, y: 0.03, width: 0.195, height: 0.19)),
    Scene(image: "04-browsing-helper-appears.jpg", layout: .full, kicker: "MEANWHILE",
          heading: "A hidden program just moved in",
          words: "A harmless stand-in for malware. Every 15 seconds it tries to reach its server.",
          seconds: 6, tint: red, crop: CGRect(x: 932, y: 0, width: 524, height: 156),
          focus: CGRect(x: 0.55, y: 0.17, width: 0.44, height: 0.40)),
    Scene(layout: .diagram, kicker: "YOU STEP AWAY",
          heading: "When you leave, the gate closes",
          words: "Apps you use keep syncing. Programs you never opened get nothing.",
          seconds: 8.5, tint: orange),
    Scene(image: "06-menu-stopped.jpg", layout: .side, kicker: "YOU COME BACK",
          heading: "It shows what it stopped",
          words: "The hidden program kept trying. Tidegate stopped it, and names it: unknown maker, blocked.",
          seconds: 7, tint: red, crop: panel(top: 8, bottom: 310),
          focus: CGRect(x: 0.04, y: 0.44, width: 0.92, height: 0.16)),
    // Cropped below "Please check": the chart under it is too small to read
    // at video size.
    Scene(image: "07-report.jpg", layout: .full, kicker: "EVERY DAY",
          heading: "A report in plain words",
          words: "What tried to go online, what was stopped, and what is worth a look.",
          seconds: 7, tint: orange, crop: CGRect(x: 0, y: 0, width: 746, height: 410),
          focus: CGRect(x: 0.03, y: 0.52, width: 0.935, height: 0.375)),
    Scene(image: "08-menu-off-again.jpg", layout: .side, kicker: "ANY TIME",
          heading: "Turn it off with one click",
          words: "Back to completely normal internet.",
          seconds: 4.5, crop: panel(top: 4, bottom: 210),
          focus: CGRect(x: 0.75, y: 0.13, width: 0.21, height: 0.27)),
    Scene(layout: .end, kicker: "50 of 50 checks passed",
          heading: "Tested on a real copy of macOS",
          words: "github.com/fengxiao101/tidegate",
          seconds: 5.5, tint: green),
]

/// The GIF: just the core moment, looping. Indexes into `scenes`.
let gifScenes = [4, 5, 6]

// MARK: - Timing

let videoSize = CGSize(width: 1280, height: 720)
let fadeSeconds = 0.6   // crossfade between scenes: long enough to feel calm

/// 0 before `start`, 1 after `end`, eased in between.
func phase(_ time: Double, _ start: Double, _ end: Double) -> CGFloat {
    let x = min(max((time - start) / (end - start), 0), 1)
    return CGFloat(x * x * (3 - 2 * x))
}

// MARK: - Drawing helpers

/// Everything is laid out in 1280×720 units and scaled to the output, so
/// the GIF is the same picture, smaller.
struct Canvas {
    let context: CGContext
    let scale: CGFloat
    func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
        CGRect(x: x * scale, y: y * scale, width: w * scale, height: h * scale)
    }
}

func font(_ size: CGFloat, _ weight: NSFont.Weight, rounded: Bool = false) -> NSFont {
    let plain = NSFont.systemFont(ofSize: size, weight: weight)
    guard rounded, let descriptor = plain.fontDescriptor.withDesign(.rounded) else { return plain }
    return NSFont(descriptor: descriptor, size: size) ?? plain
}

func text(_ string: String, _ font: NSFont, _ color: NSColor, centered: Bool,
          kern: CGFloat = 0) -> NSAttributedString {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = centered ? .center : .left
    paragraph.lineSpacing = font.pointSize * 0.18
    return NSAttributedString(string: string, attributes: [
        .font: font, .foregroundColor: color, .paragraphStyle: paragraph, .kern: kern,
    ])
}

/// One line of a caption: when it fades in, and the space under it.
struct Line {
    let text: NSAttributedString
    let appearAt: Double
    let gapAfter: CGFloat
}

/// Lines stacked and centred vertically in `box`, each fading and rising in
/// at its own time, so the eye reads them in order.
func drawStack(_ lines: [Line], in box: CGRect, time: Double, on canvas: Canvas) {
    let sizes = lines.map {
        $0.text.boundingRect(with: CGSize(width: box.width, height: .greatestFiniteMagnitude),
                             options: [.usesLineFragmentOrigin]).size
    }
    let total = zip(sizes, lines).reduce(0) { $0 + $1.0.height + $1.1.gapAfter * canvas.scale }
    var top = box.midY - total / 2
    for (size, line) in zip(sizes, lines) {
        let shown = phase(time, line.appearAt, line.appearAt + 0.6)
        canvas.context.saveGState()
        canvas.context.setAlpha(shown)
        let rise = (1 - shown) * 14 * canvas.scale
        line.text.draw(with: CGRect(x: box.minX, y: top + rise, width: box.width, height: size.height),
                       options: [.usesLineFragmentOrigin])
        canvas.context.restoreGState()
        top += size.height + line.gapAfter * canvas.scale
    }
}

func drawCaption(_ scene: Scene, in box: CGRect, centered: Bool, size: CGFloat,
                 time: Double, on canvas: Canvas) {
    let s = canvas.scale * size
    var lines: [Line] = []
    if !scene.kicker.isEmpty {
        lines.append(Line(text: text(scene.kicker, font(15 * s, .semibold), scene.tint,
                                     centered: centered, kern: 2.2 * s),
                          appearAt: 0.15, gapAfter: 10))
    }
    lines.append(Line(text: text(scene.heading, font(44 * s, .bold, rounded: true), .white,
                                 centered: centered),
                      appearAt: 0.3, gapAfter: 12))
    lines.append(Line(text: text(scene.words, font(25 * s, .regular), NSColor(white: 0.78, alpha: 1),
                                 centered: centered),
                      appearAt: 0.55, gapAfter: 0))
    drawStack(lines, in: box, time: time, on: canvas)
}

func gradient(_ colors: [NSColor]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
               colors: colors.map(\.cgColor) as CFArray, locations: [0, 1])!
}

/// A soft coloured light behind the picture: it sets the scene's mood
/// (green protected, red stopped) without any words.
func drawGlow(_ color: NSColor, at center: CGPoint, radius: CGFloat, strength: CGFloat,
              on canvas: Canvas) {
    let light = gradient([color.withAlphaComponent(0.30 * strength), color.withAlphaComponent(0)])
    canvas.context.drawRadialGradient(light, startCenter: center, startRadius: 0,
                                      endCenter: center, endRadius: radius, options: [])
}

func drawBackground(on canvas: Canvas, size: CGSize) {
    let night = gradient([NSColor(calibratedRed: 0.07, green: 0.10, blue: 0.16, alpha: 1),
                          NSColor(calibratedRed: 0.03, green: 0.05, blue: 0.09, alpha: 1)])
    canvas.context.drawLinearGradient(night, start: .zero, end: CGPoint(x: 0, y: size.height),
                                      options: [])
}

func drawSymbol(_ name: String, size: CGFloat, color: NSColor, center: CGPoint,
                alpha: CGFloat = 1, weight: NSFont.Weight = .regular) {
    let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)!
        .withSymbolConfiguration(configuration)!
    let rect = CGRect(x: center.x - image.size.width / 2, y: center.y - image.size.height / 2,
                      width: image.size.width, height: image.size.height)
    image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha,
               respectFlipped: true, hints: nil)
}

/// A white tick or cross on a coloured disc. Drawn as two symbols: in one
/// colour, "checkmark.circle.fill" comes out as a plain disc.
func drawMarked(_ mark: String, size: CGFloat, color: NSColor, center: CGPoint, alpha: CGFloat = 1) {
    drawSymbol("circle.fill", size: size, color: color, center: center, alpha: alpha)
    drawSymbol(mark, size: size * 0.45, color: .white, center: center, alpha: alpha, weight: .heavy)
}

/// The app's mark: its shield on a green disc, growing in.
func drawLogo(center: CGPoint, diameter: CGFloat, shown: CGFloat, on canvas: Canvas) {
    let d = diameter * (0.85 + 0.15 * shown)
    let disc = CGRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d)
    let context = canvas.context
    context.saveGState()
    context.setAlpha(shown)
    context.setShadow(offset: .zero, blur: 50 * canvas.scale, color: green.withAlphaComponent(0.7).cgColor)
    context.setFillColor(green.cgColor)
    context.fillEllipse(in: disc)
    context.restoreGState()

    context.saveGState()
    context.setAlpha(shown)
    context.addEllipse(in: disc)
    context.clip()
    let shine = gradient([NSColor(calibratedRed: 0.40, green: 0.90, blue: 0.55, alpha: 1),
                          NSColor(calibratedRed: 0.12, green: 0.60, blue: 0.32, alpha: 1)])
    context.drawLinearGradient(shine, start: CGPoint(x: disc.midX, y: disc.minY),
                               end: CGPoint(x: disc.midX, y: disc.maxY), options: [])
    // Two symbols, not "checkmark.shield.fill": in one colour its check vanishes.
    drawSymbol("shield.fill", size: d * 0.46, color: .white, center: center)
    drawSymbol("checkmark", size: d * 0.2, color: NSColor(calibratedRed: 0.13, green: 0.60, blue: 0.32, alpha: 1),
               center: CGPoint(x: center.x, y: center.y - d * 0.01), weight: .heavy)
    context.restoreGState()
}

/// A green pill with a tick: the proof, read at a glance.
func drawBadge(_ words: String, center: CGPoint, shown: CGFloat, on canvas: Canvas) {
    let s = canvas.scale
    let line = text(words, font(26 * s, .semibold), .white, centered: false)
    let width = line.size().width + 86 * s
    let pill = CGRect(x: center.x - width / 2, y: center.y - 30 * s, width: width, height: 60 * s)
    let context = canvas.context
    context.saveGState()
    context.setAlpha(shown)
    context.translateBy(x: center.x, y: center.y)
    context.scaleBy(x: 0.9 + 0.1 * shown, y: 0.9 + 0.1 * shown)
    context.translateBy(x: -center.x, y: -center.y)
    context.setShadow(offset: .zero, blur: 24 * s, color: green.withAlphaComponent(0.5).cgColor)
    context.setFillColor(green.withAlphaComponent(0.22).cgColor)
    context.addPath(CGPath(roundedRect: pill, cornerWidth: 30 * s, cornerHeight: 30 * s, transform: nil))
    context.fillPath()
    context.setShadow(offset: .zero, blur: 0, color: nil)
    context.setStrokeColor(green.cgColor)
    context.setLineWidth(2 * s)
    context.addPath(CGPath(roundedRect: pill, cornerWidth: 30 * s, cornerHeight: 30 * s, transform: nil))
    context.strokePath()
    drawMarked("checkmark", size: 26 * s, color: green, center: CGPoint(x: pill.minX + 36 * s, y: center.y))
    line.draw(at: CGPoint(x: pill.minX + 60 * s, y: center.y - line.size().height / 2))
    context.restoreGState()
}

/// A rounded ring around what to look at: it fades in after the picture
/// has settled, then breathes so the eye finds it without a word.
func drawRing(around rect: CGRect, color: NSColor, time: Double, on canvas: Canvas) {
    let shown = phase(time, 1.2, 1.8)
    guard shown > 0 else { return }
    let breathe = time > 1.8 ? 0.75 + 0.25 * CGFloat(cos((time - 1.8) * 3.2)) : 1
    let grow = (1 - shown) * 18 * canvas.scale
    let ring = rect.insetBy(dx: -7 * canvas.scale - grow, dy: -7 * canvas.scale - grow)
    let context = canvas.context
    context.saveGState()
    context.setAlpha(shown * breathe)
    context.setShadow(offset: .zero, blur: 18 * canvas.scale, color: color.cgColor)
    context.setStrokeColor(color.cgColor)
    context.setLineWidth(3.5 * canvas.scale)
    context.addPath(CGPath(roundedRect: ring, cornerWidth: 12 * canvas.scale,
                           cornerHeight: 12 * canvas.scale, transform: nil))
    context.strokePath()
    context.restoreGState()
}

/// The capture, slid up into place, in a rounded frame with a shadow, with
/// a slow push-in toward what it is about. Returns where the picture went.
@discardableResult
func drawPicture(_ image: CGImage, scene: Scene, in box: CGRect, corner: CGFloat, time: Double,
                 on canvas: Canvas) -> CGRect {
    let context = canvas.context
    let shown = phase(time, 0, 0.7)
    let fit = min(box.width / CGFloat(image.width), box.height / CGFloat(image.height))
    var frame = CGRect(x: box.midX - CGFloat(image.width) * fit / 2,
                       y: box.midY - CGFloat(image.height) * fit / 2,
                       width: CGFloat(image.width) * fit, height: CGFloat(image.height) * fit)
    frame.origin.y += (1 - shown) * 28 * canvas.scale
    let shape = CGPath(roundedRect: frame, cornerWidth: corner, cornerHeight: corner, transform: nil)

    context.saveGState()
    context.setAlpha(shown)
    context.setShadow(offset: CGSize(width: 0, height: 18 * canvas.scale), blur: 50 * canvas.scale,
                      color: NSColor.black.withAlphaComponent(0.65).cgColor)
    context.addPath(shape)
    context.setFillColor(NSColor.black.cgColor)
    context.fillPath()
    context.restoreGState()

    // The push-in: 4% over the scene, toward the ringed part.
    let zoom = 1 + 0.04 * CGFloat(time / scene.seconds)
    let focus = scene.focus ?? CGRect(x: 0.5, y: 0.5, width: 0, height: 0)
    let anchor = CGPoint(x: frame.minX + focus.midX * frame.width,
                         y: frame.minY + focus.midY * frame.height)
    let drawn = CGRect(x: anchor.x - (anchor.x - frame.minX) * zoom,
                       y: anchor.y - (anchor.y - frame.minY) * zoom,
                       width: frame.width * zoom, height: frame.height * zoom)
    context.saveGState()
    context.setAlpha(shown)
    context.addPath(shape)
    context.clip()
    // Flipped context: draw the image upside down so it lands upright.
    context.translateBy(x: 0, y: drawn.maxY + drawn.minY)
    context.scaleBy(x: 1, y: -1)
    context.interpolationQuality = .high
    context.draw(image, in: drawn)
    context.restoreGState()

    if let focus = scene.focus {
        let target = CGRect(x: drawn.minX + focus.minX * drawn.width,
                            y: drawn.minY + focus.minY * drawn.height,
                            width: focus.width * drawn.width, height: focus.height * drawn.height)
        let ringColor = scene.tint == blue ? NSColor.white : scene.tint
        drawRing(around: target.intersection(frame), color: ringColor, time: time, on: canvas)
    }
    return frame
}

// MARK: - The diagram

/// Your Mac, the gate, the internet. While you are there, traffic flows.
/// Then you leave: the gate shuts, apps you use still get through, and the
/// hidden program is stopped at it. Drawn, because it is an idea, not a screen.
func drawDiagram(time: Double, on canvas: Canvas) {
    let s = canvas.scale
    let context = canvas.context
    let lineY = 250 * s
    let macX = 300 * s, gateX = 640 * s, netX = 980 * s
    let roadStart = 385 * s, roadEnd = 895 * s
    let gone = phase(time, 1.8, 2.8)           // 0 you are here, 1 you have left
    let closed = gone > 0.5

    context.saveGState()
    context.setAlpha(phase(time, 0, 0.7))

    context.setStrokeColor(NSColor(white: 1, alpha: 0.18).cgColor)
    context.setLineWidth(3 * s)
    context.setLineDash(phase: 0, lengths: [10 * s, 9 * s])
    context.move(to: CGPoint(x: roadStart, y: lineY))
    context.addLine(to: CGPoint(x: roadEnd, y: lineY))
    context.strokePath()
    context.setLineDash(phase: 0, lengths: [])

    func label(_ string: String, x: CGFloat, y: CGFloat, color: NSColor) {
        text(string, font(19 * s, .medium), color, centered: true)
            .draw(with: CGRect(x: x - 160 * s, y: y, width: 320 * s, height: 30 * s),
                  options: [.usesLineFragmentOrigin])
    }
    let quiet = NSColor(white: 0.8, alpha: 1)
    drawSymbol("laptopcomputer", size: 92 * s, color: .white, center: CGPoint(x: macX, y: lineY))
    label("Your Mac", x: macX, y: lineY + 62 * s, color: quiet)
    drawSymbol("globe", size: 92 * s, color: .white, center: CGPoint(x: netX, y: lineY))
    label("The internet", x: netX, y: lineY + 62 * s, color: quiet)

    let youX = macX - 118 * s - gone * 60 * s
    drawSymbol("figure.walk", size: 58 * s, color: blue, center: CGPoint(x: youX, y: lineY + 4 * s),
               alpha: 1 - gone)
    label("You", x: youX, y: lineY + 50 * s, color: blue.withAlphaComponent(1 - gone))

    // The gate: a post, and a bar that drops across the road as you leave.
    let gateColor = closed ? red : green
    let post = CGRect(x: gateX - 7 * s, y: lineY - 95 * s, width: 14 * s, height: 190 * s)
    context.setFillColor(NSColor(white: 1, alpha: 0.85).cgColor)
    context.addPath(CGPath(roundedRect: post, cornerWidth: 7 * s, cornerHeight: 7 * s, transform: nil))
    context.fillPath()
    let bar = CGRect(x: gateX - 26 * s, y: lineY - 95 * s + gone * 52 * s, width: 52 * s, height: 86 * s)
    context.saveGState()
    context.setShadow(offset: .zero, blur: 22 * s, color: gateColor.withAlphaComponent(0.8).cgColor)
    context.setFillColor(gateColor.cgColor)
    context.addPath(CGPath(roundedRect: bar, cornerWidth: 10 * s, cornerHeight: 10 * s, transform: nil))
    context.fillPath()
    context.restoreGState()
    drawSymbol(closed ? "lock.fill" : "lock.open.fill", size: 26 * s, color: .white,
               center: CGPoint(x: gateX, y: bar.midY))
    label(closed ? "Closed while you're away" : "Open while you're here",
          x: gateX, y: lineY + 108 * s, color: gateColor)

    // Traffic. Blue: apps you use, through the gate. Red: the hidden
    // program, stopped at the bar with a cross.
    let speed = 300 * Double(s)                // points a second
    func dot(_ x: CGFloat, _ color: NSColor, alpha: CGFloat) {
        context.saveGState()
        context.setAlpha(alpha)
        context.setShadow(offset: .zero, blur: 12 * s, color: color.cgColor)
        context.setFillColor(color.cgColor)
        context.fillEllipse(in: CGRect(x: x - 10 * s, y: lineY - 10 * s, width: 20 * s, height: 20 * s))
        context.restoreGState()
    }
    // Often while you are here, then only now and then.
    let blueStarts = Array(stride(from: -1.2, to: 2.0, by: 0.42)) + Array(stride(from: 3.3, to: 9.0, by: 1.9))
    for start in blueStarts where time >= start {
        let x = Double(roadStart) + (time - start) * speed
        guard x < Double(roadEnd) else { continue }
        dot(CGFloat(x), blue, alpha: 1)
        // While shut, each one let through gets a tick, as each stopped
        // one gets a cross.
        let pastGate = x - Double(gateX)
        if closed, pastGate > -40 * Double(s), pastGate < 150 * Double(s) {
            let fade = 1 - phase(pastGate, 60 * Double(s), 150 * Double(s))
            drawMarked("checkmark", size: 30 * s, color: green,
                       center: CGPoint(x: gateX + 44 * s, y: lineY - 34 * s), alpha: fade)
        }
    }
    let stopX = Double(gateX - 38 * s)
    let reach = (stopX - Double(roadStart)) / speed
    for (index, start) in stride(from: 2.9, to: 9.0, by: 1.6).enumerated() where time >= start {
        let age = time - start
        if age < reach {
            let x = CGFloat(Double(roadStart) + age * speed)
            dot(x, red, alpha: 1)
            if index == 0 {
                text("hidden-helper", font(15 * s, .semibold), red, centered: true)
                    .draw(with: CGRect(x: x - 80 * s, y: lineY - 44 * s, width: 160 * s, height: 22 * s),
                          options: [.usesLineFragmentOrigin])
            }
        } else if age < reach + 0.9 {
            let fade = 1 - phase(age, reach + 0.4, reach + 0.9)
            dot(CGFloat(stopX), red, alpha: fade)
            drawMarked("xmark", size: 30 * s, color: red,
                       center: CGPoint(x: CGFloat(stopX), y: lineY - 34 * s), alpha: fade)
        }
    }

    // The key, once the gate has shut.
    let key = phase(time, 3.2, 3.8)
    if key > 0 {
        context.saveGState()
        context.setAlpha(key)
        let keyY = lineY + 150 * s
        let items = [(blue, "apps you use: let through", 300 * s),
                     (red, "programs you never opened: stopped", 660 * s)]
        for (color, words, x) in items {
            context.setFillColor(color.cgColor)
            context.fillEllipse(in: CGRect(x: x, y: keyY + 6 * s, width: 13 * s, height: 13 * s))
            text(words, font(17 * s, .regular), NSColor(white: 0.75, alpha: 1), centered: false)
                .draw(with: CGRect(x: x + 22 * s, y: keyY, width: 340 * s, height: 26 * s),
                      options: [.usesLineFragmentOrigin])
        }
        context.restoreGState()
    }
    context.restoreGState()
}

// MARK: - A frame

/// One frame of a scene, `time` seconds into it. `overall` (0...1) is how
/// far through the whole video: it fills the bar along the bottom.
func draw(_ scene: Scene, picture: CGImage?, time: Double, overall: Double, in context: CGContext,
          size: CGSize) {
    let canvas = Canvas(context: context, scale: size.width / videoSize.width)
    let s = canvas.scale
    drawBackground(on: canvas, size: size)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    defer { NSGraphicsContext.restoreGraphicsState() }
    let glow = phase(time, 0, 1.0)

    switch scene.layout {
    case .title:
        drawGlow(scene.tint, at: CGPoint(x: size.width / 2, y: 250 * s), radius: 420 * s, strength: glow,
                 on: canvas)
        drawLogo(center: CGPoint(x: size.width / 2, y: 230 * s), diameter: 130 * s,
                 shown: phase(time, 0.1, 0.9), on: canvas)
        let lines = [
            Line(text: text(scene.heading, font(58 * s, .bold, rounded: true), .white, centered: true),
                 appearAt: 0.5, gapAfter: 14),
            Line(text: text(scene.words, font(27 * s, .regular), NSColor(white: 0.78, alpha: 1),
                            centered: true),
                 appearAt: 0.8, gapAfter: 0),
        ]
        drawStack(lines, in: canvas.rect(140, 330, 1000, 230), time: time, on: canvas)
    case .end:
        drawGlow(scene.tint, at: CGPoint(x: size.width / 2, y: 230 * s), radius: 420 * s, strength: glow,
                 on: canvas)
        drawLogo(center: CGPoint(x: size.width / 2, y: 190 * s), diameter: 104 * s,
                 shown: phase(time, 0.1, 0.9), on: canvas)
        drawStack([Line(text: text(scene.heading, font(48 * s, .bold, rounded: true), .white, centered: true),
                        appearAt: 0.4, gapAfter: 0)],
                  in: canvas.rect(140, 280, 1000, 80), time: time, on: canvas)
        drawBadge(scene.kicker, center: CGPoint(x: size.width / 2, y: 410 * s),
                  shown: phase(time, 0.9, 1.5), on: canvas)
        drawStack([Line(text: text(scene.words, font(24 * s, .medium), blue, centered: true),
                        appearAt: 1.4, gapAfter: 0)],
                  in: canvas.rect(140, 470, 1000, 60), time: time, on: canvas)
    case .side:
        drawGlow(scene.tint, at: CGPoint(x: 330 * s, y: 360 * s), radius: 430 * s, strength: glow,
                 on: canvas)
        if let picture {
            drawPicture(picture, scene: scene, in: canvas.rect(80, 70, 500, 580), corner: 22 * s,
                        time: time, on: canvas)
        }
        drawCaption(scene, in: canvas.rect(650, 0, 570, 720), centered: false, size: 1, time: time,
                    on: canvas)
    case .full:
        drawGlow(scene.tint, at: CGPoint(x: size.width / 2, y: 260 * s), radius: 620 * s, strength: glow,
                 on: canvas)
        var bottom = 520 * s
        if let picture {
            bottom = drawPicture(picture, scene: scene, in: canvas.rect(70, 36, 1140, 470), corner: 16 * s,
                                 time: time, on: canvas).maxY
        }
        drawCaption(scene, in: CGRect(x: 90 * s, y: bottom + 8 * s, width: 1100 * s,
                                      height: size.height - bottom - 30 * s),
                    centered: true, size: 0.82, time: time, on: canvas)
    case .diagram:
        drawGlow(scene.tint, at: CGPoint(x: size.width / 2, y: 260 * s), radius: 560 * s,
                 strength: glow * 0.7, on: canvas)
        drawDiagram(time: time, on: canvas)
        drawCaption(scene, in: canvas.rect(90, 470, 1100, 230), centered: true, size: 0.82, time: time,
                    on: canvas)
    }

    // How far along: a thin bar, so a viewer knows it is short.
    context.setFillColor(NSColor(white: 1, alpha: 0.08).cgColor)
    context.fill(CGRect(x: 0, y: size.height - 5 * s, width: size.width, height: 5 * s))
    context.setFillColor(green.cgColor)
    context.fill(CGRect(x: 0, y: size.height - 5 * s, width: size.width * CGFloat(overall), height: 5 * s))
}

func makeContext(_ size: CGSize) -> CGContext {
    CGContext(data: nil, width: Int(size.width), height: Int(size.height),
              bitsPerComponent: 8, bytesPerRow: 0,
              space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
}

/// Renders a scene's frame into a fresh bitmap.
func render(_ scene: Scene, picture: CGImage?, time: Double, overall: Double, size: CGSize) -> CGImage {
    let context = makeContext(size)
    // CoreGraphics counts y from the bottom; flip so layout reads top-down.
    context.translateBy(x: 0, y: size.height)
    context.scaleBy(x: 1, y: -1)
    draw(scene, picture: picture, time: time, overall: overall, in: context, size: size)
    return context.makeImage()!
}

func blend(_ first: CGImage, _ second: CGImage, amount: CGFloat, size: CGSize) -> CGImage {
    let context = makeContext(size)
    let rect = CGRect(origin: .zero, size: size)
    context.draw(first, in: rect)
    context.setAlpha(amount)
    context.draw(second, in: rect)
    return context.makeImage()!
}

/// Every frame of `chosen` scenes in order, crossfaded, at `fps`.
func frames(of chosen: [Scene], pictures: [String: CGImage], fps: Double, size: CGSize,
            each: (CGImage) -> Void) {
    func picture(of scene: Scene) -> CGImage? {
        guard let name = scene.image, let image = pictures[name] else { return nil }
        guard let crop = scene.crop else { return image }
        return image.cropping(to: crop) ?? image
    }
    let total = chosen.reduce(0) { $0 + $1.seconds }
    var elapsed = 0.0
    for (index, scene) in chosen.enumerated() {
        let shown = picture(of: scene)
        let count = Int(scene.seconds * fps)
        let next = index + 1 < chosen.count ? chosen[index + 1] : nil
        let nextPicture = next.flatMap(picture(of:))
        let fadeFrames = Int(fadeSeconds * fps)
        for frame in 0..<count {
            let time = Double(frame) / fps
            let overall = (elapsed + time) / total
            var image = render(scene, picture: shown, time: time, overall: overall, size: size)
            let intoFade = frame - (count - fadeFrames)
            if let next, intoFade >= 0 {
                let incoming = render(next, picture: nextPicture, time: 0, overall: overall, size: size)
                image = blend(image, incoming, amount: phase(Double(intoFade), 0, Double(fadeFrames)),
                              size: size)
            }
            each(image)
        }
        elapsed += scene.seconds
    }
}

// MARK: - Output

func writeVideo(_ chosen: [Scene], pictures: [String: CGImage], to url: URL) throws {
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: videoSize.width, AVVideoHeightKey: videoSize.height,
        // 1.15 Mbit/s, High profile: about 8.5 MB a minute. GitHub plays a
        // video dropped into a README only up to 10 MB; text stays sharp.
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: 1_150_000,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        ],
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB,
        kCVPixelBufferWidthKey as String: videoSize.width,
        kCVPixelBufferHeightKey as String: videoSize.height,
    ])
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    let fps = 30.0
    var index: Int64 = 0
    frames(of: chosen, pictures: pictures, fps: fps, size: videoSize) { image in
        while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
        guard let buffer else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                width: Int(videoSize.width), height: Int(videoSize.height),
                                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
        context.draw(image, in: CGRect(origin: .zero, size: videoSize))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        adaptor.append(buffer, withPresentationTime: CMTime(value: index, timescale: CMTimeScale(fps)))
        index += 1
    }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    if writer.status != .completed { throw writer.error ?? NSError(domain: "video", code: 1) }
}

func writeGIF(_ chosen: [Scene], pictures: [String: CGImage], to url: URL) {
    let size = CGSize(width: 800, height: 450)   // small enough for a README
    let fps = 10.0                               // smooth enough for the diagram's dots
    var images: [CGImage] = []
    frames(of: chosen, pictures: pictures, fps: fps, size: size) { images.append($0) }
    guard let destination = CGImageDestinationCreateWithURL(
        url as CFURL, UTType.gif.identifier as CFString, images.count, nil) else { return }
    CGImageDestinationSetProperties(destination, [
        kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0],
    ] as CFDictionary)
    for image in images {
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1 / fps],
        ] as CFDictionary)
    }
    CGImageDestinationFinalize(destination)
}

/// The video's frames at `times` (seconds into it).
func stills(_ chosen: [Scene], pictures: [String: CGImage], at times: [Double]) -> [Double: CGImage] {
    let fps = 30.0
    let wanted = Dictionary(times.map { (Int($0 * fps), $0) }, uniquingKeysWith: { first, _ in first })
    var found: [Double: CGImage] = [:]
    var index = 0
    frames(of: chosen, pictures: pictures, fps: fps, size: videoSize) { image in
        if let time = wanted[index] { found[time] = image }
        index += 1
    }
    return found
}

func save(_ image: CGImage, as type: NSBitmapImageRep.FileType, to url: URL) throws {
    try NSBitmapImageRep(cgImage: image).representation(using: type, properties: [:])!.write(to: url)
}

/// The README's thumbnail: a frame of the video with a play button, so it
/// reads as "click to watch".
func poster(from frame: CGImage) -> CGImage {
    let context = makeContext(videoSize)
    context.draw(frame, in: CGRect(origin: .zero, size: videoSize))
    context.translateBy(x: 0, y: videoSize.height)
    context.scaleBy(x: 1, y: -1)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    defer { NSGraphicsContext.restoreGraphicsState() }
    let words = text("Watch the 1-minute demo", font(24, .semibold), .white, centered: false)
    let pill = CGRect(x: 650, y: 580, width: words.size().width + 96, height: 64)
    context.setShadow(offset: CGSize(width: 0, height: 8), blur: 24, color: NSColor.black.withAlphaComponent(0.5).cgColor)
    context.setFillColor(green.cgColor)
    context.addPath(CGPath(roundedRect: pill, cornerWidth: 32, cornerHeight: 32, transform: nil))
    context.fillPath()
    context.setShadow(offset: .zero, blur: 0, color: nil)
    drawSymbol("play.fill", size: 24, color: .white, center: CGPoint(x: pill.minX + 40, y: pill.midY))
    words.draw(at: CGPoint(x: pill.minX + 66, y: pill.midY - words.size().height / 2))
    return context.makeImage()!
}

/// Seconds into the video for the poster: "You come back", ring showing.
let posterTime = 39.0

func loadImage(_ name: String, from folder: URL) -> CGImage {
    let url = folder.appendingPathComponent(name)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        fatalError("missing capture: \(url.path)")
    }
    return image
}

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    print("usage: swift make-video.swift FRAMES_DIR OUT_DIR [--stills SECONDS...]")
    exit(2)
}
let framesFolder = URL(fileURLWithPath: arguments[1])
let outFolder = URL(fileURLWithPath: arguments[2])
try FileManager.default.createDirectory(at: outFolder, withIntermediateDirectories: true)
let names = Set(scenes.compactMap(\.image))
let pictures = Dictionary(uniqueKeysWithValues: names.map { ($0, loadImage($0, from: framesFolder)) })

if let flag = arguments.firstIndex(of: "--stills") {
    let times = arguments[(flag + 1)...].compactMap(Double.init)
    for (time, image) in stills(scenes, pictures: pictures, at: times) {
        try save(image, as: .jpeg, to: outFolder.appendingPathComponent(String(format: "still-%05.1f.jpg", time)))
    }
    print("wrote stills to \(outFolder.path)")
} else {
    try writeVideo(scenes, pictures: pictures, to: outFolder.appendingPathComponent("tidegate-demo.mp4"))
    writeGIF(gifScenes.map { scenes[$0] }, pictures: pictures,
             to: outFolder.appendingPathComponent("tidegate-demo.gif"))
    let frame = stills(scenes, pictures: pictures, at: [posterTime])[posterTime]!
    try save(poster(from: frame), as: .png, to: outFolder.appendingPathComponent("tidegate-demo-poster.png"))
    print("wrote tidegate-demo.mp4, .gif and -poster.png to \(outFolder.path)")
}
