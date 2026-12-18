// make-video.swift — turns the demo's real screen captures into a short,
// captioned video (MP4) and a looping GIF, for people who are not
// programmers. Uses only what ships with macOS: no ffmpeg to install.
//
//   swift make-video.swift FRAMES_DIR OUT_DIR
//
// FRAMES_DIR holds the captures named in `scenes` below (taken from the
// test VM while driving Tidegate's menu). OUT_DIR gets tidegate-demo.mp4
// and tidegate-demo.gif.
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
    case title                  // words only
    case side                   // a tall picture (a menu) left, words right
    case full(crop: CGRect?)    // a wide picture (the screen), words below;
                                // crop: the part to show, as fractions 0...1
}

struct Scene {
    let image: String?
    let layout: Layout
    let heading: String
    let words: String
    let seconds: Double
}

let scenes: [Scene] = [
    Scene(image: nil, layout: .title,
          heading: "Tidegate",
          words: "Your Mac's internet, open only when you need it.",
          seconds: 4),
    Scene(image: "01-menu-off.jpg", layout: .side,
          heading: "A switch in your menu bar",
          words: "Tidegate sits at the top of your screen. Off means normal internet.",
          seconds: 5),
    Scene(image: "03-menu-protecting.jpg", layout: .side,
          heading: "Turn it on",
          words: "One click. Websites and calls work as before. The first week it only watches and learns.",
          seconds: 5),
    // Cropped: the left holds the desktop's weather widget (it names a
    // city) and the bottom the Dock.
    Scene(image: "04-browsing-helper-appears.jpg",
          layout: .full(crop: CGRect(x: 0.17, y: 0.0, width: 0.83, height: 0.83)),
          heading: "You keep browsing as normal",
          words: "Nothing feels different. But look at the top right corner…",
          seconds: 5),
    Scene(image: "04-browsing-helper-appears.jpg",
          layout: .full(crop: CGRect(x: 0.64, y: 0.0, width: 0.36, height: 0.19)),
          heading: "A hidden program just moved in",
          words: "This one is a harmless stand-in for malware. Every 15 seconds it tries to reach its server.",
          seconds: 6),
    Scene(image: nil, layout: .title,
          heading: "You step away from your Mac",
          words: "Tidegate notices. Programs you never opened now get nothing. Apps you use keep syncing.",
          seconds: 5),
    Scene(image: "06-menu-stopped.jpg", layout: .side,
          heading: "You come back. It shows what it stopped.",
          words: "While you were away, the hidden program kept trying. Tidegate stopped it, and names it: unknown maker, blocked.",
          seconds: 7),
    // Cropped below "Please check": the chart under it is too small to read
    // at video size.
    Scene(image: "07-report.jpg", layout: .full(crop: CGRect(x: 0, y: 0, width: 1, height: 0.545)),
          heading: "A daily report in plain words",
          words: "What tried to go online, what was stopped, and what is worth a look.",
          seconds: 7),
    Scene(image: "08-menu-off-again.jpg", layout: .side,
          heading: "Turn it off any time",
          words: "Back to completely normal internet, with one click.",
          seconds: 4),
    Scene(image: nil, layout: .title,
          heading: "Tested on a real copy of macOS",
          words: "50 of 50 checks passed.   github.com/fengxiao101/tidegate",
          seconds: 5),
]

/// The GIF: just the core moment, looping. Indexes into `scenes`.
let gifScenes = [4, 5, 6]

// MARK: - Drawing

let videoSize = CGSize(width: 1280, height: 720)
let background = NSColor(calibratedRed: 0.06, green: 0.09, blue: 0.13, alpha: 1)
let accent = NSColor(calibratedRed: 0.40, green: 0.78, blue: 0.62, alpha: 1)
let fadeSeconds = 0.5   // crossfade between scenes: long enough to feel calm

func loadImage(_ name: String, from folder: URL) -> CGImage {
    let url = folder.appendingPathComponent(name)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        fatalError("missing capture: \(url.path)")
    }
    return image
}

func cropped(_ image: CGImage, to fraction: CGRect?) -> CGImage {
    guard let fraction else { return image }
    let width = CGFloat(image.width), height = CGFloat(image.height)
    let rect = CGRect(x: fraction.minX * width, y: fraction.minY * height,
                      width: fraction.width * width, height: fraction.height * height)
    return image.cropping(to: rect.integral) ?? image
}

/// Fit `size` inside `box`, keeping its shape, centred.
func fitted(_ size: CGSize, in box: CGRect) -> CGRect {
    let scale = min(box.width / size.width, box.height / size.height)
    let fit = CGSize(width: size.width * scale, height: size.height * scale)
    return CGRect(x: box.midX - fit.width / 2, y: box.midY - fit.height / 2,
                  width: fit.width, height: fit.height)
}

func drawText(_ heading: String, _ words: String, in box: CGRect, size scale: CGFloat,
              centered: Bool) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = centered ? .center : .left
    paragraph.lineSpacing = 4
    let text = NSMutableAttributedString(
        string: heading + "\n",
        attributes: [.font: NSFont.systemFont(ofSize: 40 * scale, weight: .bold),
                     .foregroundColor: NSColor.white, .paragraphStyle: paragraph])
    text.append(NSAttributedString(
        string: words,
        attributes: [.font: NSFont.systemFont(ofSize: 26 * scale, weight: .regular),
                     .foregroundColor: NSColor(white: 0.82, alpha: 1), .paragraphStyle: paragraph]))
    let needed = text.boundingRect(with: CGSize(width: box.width, height: .greatestFiniteMagnitude),
                                   options: [.usesLineFragmentOrigin])
    // Vertically centred in its box.
    let top = box.midY - needed.height / 2
    text.draw(with: CGRect(x: box.minX, y: top, width: box.width, height: needed.height),
              options: [.usesLineFragmentOrigin])
}

/// One frame of a scene. `progress` 0...1 drives a slow zoom, so stills
/// feel alive without moving enough to distract from the words.
func draw(_ scene: Scene, picture: CGImage?, progress: Double, in context: CGContext, size: CGSize) {
    let scale = size.width / videoSize.width
    let canvas = CGRect(origin: .zero, size: size)
    context.setFillColor(background.cgColor)
    context.fill(canvas)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
    defer { NSGraphicsContext.restoreGraphicsState() }

    let zoom = 1 + 0.035 * progress
    func place(_ image: CGImage, in box: CGRect) {
        var frame = fitted(CGSize(width: image.width, height: image.height), in: box)
        frame = frame.insetBy(dx: -frame.width * (zoom - 1) / 2, dy: -frame.height * (zoom - 1) / 2)
        context.saveGState()
        context.addPath(CGPath(roundedRect: box, cornerWidth: 14 * scale, cornerHeight: 14 * scale,
                               transform: nil))
        context.clip()
        // Flipped context: draw the image upside down so it lands upright.
        context.translateBy(x: 0, y: frame.maxY + frame.minY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: frame)
        context.restoreGState()
    }

    switch scene.layout {
    case .title:
        drawText(scene.heading, scene.words, in: canvas.insetBy(dx: 120 * scale, dy: 0),
                 size: scale * 1.2, centered: true)
    case .side:
        let pictureBox = CGRect(x: 60 * scale, y: 40 * scale, width: 470 * scale, height: 640 * scale)
        if let picture {
            let frame = fitted(CGSize(width: picture.width, height: picture.height), in: pictureBox)
            place(picture, in: frame)
        }
        drawText(scene.heading, scene.words,
                 in: CGRect(x: 590 * scale, y: 0, width: 630 * scale, height: size.height),
                 size: scale, centered: false)
    case .full:
        let pictureBox = CGRect(x: 60 * scale, y: 30 * scale, width: 1160 * scale, height: 520 * scale)
        var pictureBottom = pictureBox.maxY
        if let picture {
            let frame = fitted(CGSize(width: picture.width, height: picture.height), in: pictureBox)
            place(picture, in: frame)
            pictureBottom = frame.maxY
        }
        // The words sit just under the picture, however wide it is.
        drawText(scene.heading, scene.words,
                 in: CGRect(x: 80 * scale, y: pictureBottom + 15 * scale,
                            width: 1120 * scale, height: size.height - pictureBottom - 40 * scale),
                 size: scale * 0.85, centered: true)
    }
    // A thin accent line under everything: the only decoration.
    context.setFillColor(accent.cgColor)
    context.fill(CGRect(x: 0, y: size.height - 6 * scale, width: size.width, height: 6 * scale))
}

/// Renders a scene's frame into a fresh bitmap.
func render(_ scene: Scene, picture: CGImage?, progress: Double, size: CGSize) -> CGImage {
    let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                            bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
    // CoreGraphics counts y from the bottom; flip so layout reads top-down.
    context.translateBy(x: 0, y: size.height)
    context.scaleBy(x: 1, y: -1)
    draw(scene, picture: picture, progress: progress, in: context, size: size)
    return context.makeImage()!
}

func blend(_ first: CGImage, _ second: CGImage, amount: Double, size: CGSize) -> CGImage {
    let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                            bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue)!
    let rect = CGRect(origin: .zero, size: size)
    context.draw(first, in: rect)
    context.setAlpha(amount)
    context.draw(second, in: rect)
    return context.makeImage()!
}

/// Every frame of `chosen` scenes in order, crossfaded, at `fps`.
func frames(of chosen: [Scene], pictures: [String: CGImage], fps: Double, size: CGSize,
            each: (CGImage) -> Void) {
    for (index, scene) in chosen.enumerated() {
        let picture = scene.image.flatMap { name -> CGImage? in
            guard let image = pictures[name] else { return nil }
            if case .full(let crop) = scene.layout { return cropped(image, to: crop) }
            return image
        }
        let count = Int(scene.seconds * fps)
        let next = index + 1 < chosen.count ? chosen[index + 1] : nil
        let nextPicture = next?.image.flatMap { name -> CGImage? in
            guard let image = pictures[name], let next else { return nil }
            if case .full(let crop) = next.layout { return cropped(image, to: crop) }
            return image
        }
        let fadeFrames = Int(fadeSeconds * fps)
        for frame in 0..<count {
            let progress = Double(frame) / Double(count)
            var image = render(scene, picture: picture, progress: progress, size: size)
            let intoFade = frame - (count - fadeFrames)
            if let next, intoFade >= 0 {
                let incoming = render(next, picture: nextPicture, progress: 0, size: size)
                image = blend(image, incoming, amount: Double(intoFade) / Double(fadeFrames), size: size)
            }
            each(image)
        }
    }
}

// MARK: - Output

func writeVideo(_ chosen: [Scene], pictures: [String: CGImage], to url: URL) throws {
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: videoSize.width, AVVideoHeightKey: videoSize.height,
        // 1.2 Mbit/s: stills and text compress well, so this stays sharp at
        // about 9 MB a minute, small enough to attach or upload anywhere.
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 1_200_000],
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
    let fps = 8.0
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

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    print("usage: swift make-video.swift FRAMES_DIR OUT_DIR")
    exit(2)
}
let framesFolder = URL(fileURLWithPath: arguments[1])
let outFolder = URL(fileURLWithPath: arguments[2])
try FileManager.default.createDirectory(at: outFolder, withIntermediateDirectories: true)
let names = Set(scenes.compactMap(\.image))
let pictures = Dictionary(uniqueKeysWithValues: names.map { ($0, loadImage($0, from: framesFolder)) })

try writeVideo(scenes, pictures: pictures, to: outFolder.appendingPathComponent("tidegate-demo.mp4"))
writeGIF(gifScenes.map { scenes[$0] }, pictures: pictures,
         to: outFolder.appendingPathComponent("tidegate-demo.gif"))
print("wrote tidegate-demo.mp4 and tidegate-demo.gif to \(outFolder.path)")
