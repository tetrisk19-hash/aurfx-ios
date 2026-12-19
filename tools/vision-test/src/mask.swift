// Runs Apple's built-in subject AI (the iOS/macOS "lift subject from background", VNGenerateForegroundInstanceMaskRequest)
// on every PNG in a folder and writes one 8-bit mask per frame (PGM) plus how many subjects it found.
// usage: swift mask.swift <frames dir> <masks dir>
import Foundation
import Vision
import CoreImage
import ImageIO

let args = CommandLine.arguments
let inDir = URL(fileURLWithPath: args[1]), outDir = URL(fileURLWithPath: args[2])
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let files = try FileManager.default.contentsOfDirectory(atPath: inDir.path).filter { $0.hasSuffix(".png") }.sorted()
var log = ""
for f in files {
    guard let src = CGImageSourceCreateWithURL(inDir.appendingPathComponent(f) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { continue }
    let w = img.width, h = img.height
    var bytes = [UInt8](repeating: 0, count: w * h)
    var count = 0
    let req = VNGenerateForegroundInstanceMaskRequest()
    let handler = VNImageRequestHandler(cgImage: img, options: [:])
    do {
        try handler.perform([req])
        if let r = req.results?.first {
            count = r.allInstances.count
            let pb = try r.generateScaledMaskForImage(forInstances: r.allInstances, from: handler)
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            let pw = CVPixelBufferGetWidth(pb), ph = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
            let base = CVPixelBufferGetBaseAddress(pb)!
            let fmt = CVPixelBufferGetPixelFormatType(pb)
            for y in 0..<min(h, ph) {
                for x in 0..<min(w, pw) {
                    var v: Float = 0
                    if fmt == kCVPixelFormatType_OneComponent32Float { v = base.advanced(by: y * row + x * 4).assumingMemoryBound(to: Float.self).pointee }
                    else { v = Float(base.advanced(by: y * row + x).assumingMemoryBound(to: UInt8.self).pointee) / 255 }
                    bytes[y * w + x] = UInt8(max(0, min(255, v * 255)))
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        }
    } catch { log += "\(f) error \(error)\n" }
    var data = Data("P5\n\(w) \(h)\n255\n".utf8)
    data.append(contentsOf: bytes)
    try data.write(to: outDir.appendingPathComponent(f.replacingOccurrences(of: ".png", with: ".pgm")))
    log += "\(f) \(count)\n"
}
try log.write(to: outDir.appendingPathComponent("count.txt"), atomically: true, encoding: .utf8)
print("masks:", files.count)
