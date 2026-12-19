import AVFoundation
import Foundation

/// Run on a Mac without launching the player. Exercises the production Core
/// Audio reader and writer, including cancellation followed by another export.
@main enum ClipCheck {
  static func main() async throws {
    let encoder = LyricClipEncoder()
    let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    let scratch = root.appendingPathComponent("build/verify/roadmap-native", isDirectory: true)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    let output = scratch.appendingPathComponent("clip-\(UUID().uuidString).mp4")
    let width = 720, height = 1280, fps = 24
    let settings: [String: Any] = [
      "path": root.appendingPathComponent("assets/studio/dawn.mp3").path, "out": output.path,
      "width": width, "height": height, "fps": fps, "start": 1200, "end": 6300,
    ]
    @discardableResult func send(_ method: String, pixels: Data? = nil) async throws -> String? {
      try await withCheckedThrowingContinuation { reply in
        encoder.handle(method, arguments: settings, pixels: pixels) { reply.resume(with: $0) }
      }
    }
    try await send("clipStart")
    try await send("clipCancel")
    try await send("clipStart")
    do {
      try await send("clipFrame", pixels: Data([0, 1, 2]))
      fatalError("A short frame was accepted")
    } catch LyricClipEncoder.Failure.invalid {}
    let pixel: [UInt8] = [216, 43, 16, 255]
    let frame = Data(Array(repeating: pixel, count: width * height).joined())
    for _ in 0..<123 {
      try await send("clipFrame", pixels: frame)
    }
    let path = try await send("clipFinish")
    precondition(path == output.path)
    let asset = AVURLAsset(url: output)
    guard let video = asset.tracks(withMediaType: .video).first,
          let audio = asset.tracks(withMediaType: .audio).first else { fatalError("Missing stream") }
    precondition(video.naturalSize == CGSize(width: width, height: height))
    precondition(abs(asset.duration.seconds - 5.1) < 0.08 && abs(audio.timeRange.duration.seconds - 5.1) < 0.1)
    let image = try AVAssetImageGenerator(asset: asset).copyCGImage(at: CMTime(seconds: 1, preferredTimescale: 24), actualTime: nil)
    var rgba = [UInt8](repeating: 0, count: 4)
    rgba.withUnsafeMutableBytes { bytes in
      let canvas = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                             bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      canvas.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    }
    precondition(rgba[0] > 170 && rgba[1] < 85 && rgba[2] < 65)
    print("MP4 \(width)x\(height), \(video.nominalFrameRate) fps, \(asset.duration.seconds)s, audio \(audio.timeRange.duration.seconds)s, RGBA \(rgba)")
    // Do not print the device identifier or hardware name.
    let route = AudioOutput()
    print("Default output: \(route.current()?["kind"] ?? "none")")
  }
}
