import Accelerate
import AVFoundation
import Foundation

/// All mutations are confined to a serial worker, including async callbacks.
/// The Dart caller owns the scratch directory and removes it when done.
final class LyricClipEncoder {
  enum Failure: Error {
    case invalid, audio, video, cancelled, busy
  }

  private let queue = DispatchQueue(label: "omnimusic.clip", qos: .userInitiated)
  private var job: Job?

  typealias Completion = (Result<String?, Error>) -> Void

  func handle(_ method: String, arguments: [String: Any]? = nil, pixels: Data? = nil,
              completion: @escaping Completion) {
    queue.async {
      let reply: Completion = { result in DispatchQueue.main.async { completion(result) } }
      do {
        switch method {
        case "clipStart":
          guard self.job == nil else { throw Failure.busy }
          self.job = try Job(arguments ?? [:])
        case "clipFrame":
          guard let job = self.job, let data = pixels else { throw Failure.invalid }
          try job.append(data)
        case "clipFinish":
          guard let job = self.job else { throw Failure.invalid }
          try job.finish(queue: self.queue) { result in
            if self.job === job { self.job = nil }
            reply(result)
          }
          return
        case "clipCancel":
          self.job?.cancel()
          self.job = nil
        default: throw Failure.invalid
        }
        reply(.success(nil))
      } catch {
        reply(.failure(error))
      }
    }
  }

  private final class Job {
    let width: Int, height: Int, fps: Int, expected: Int
    let start: CMTime, duration: CMTime
    let output: URL, silent: URL, audio: AVURLAsset
    let writer: AVAssetWriter, video: AVAssetWriterInput
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    var exporter: AVAssetExportSession?
    var count = 0
    var cancelled = false, finishing = false

    init(_ args: [String: Any]) throws {
      guard let path = args["path"] as? String, path.hasPrefix("/"),
            let out = args["out"] as? String, out.hasPrefix("/"), path != out,
            let w = args["width"] as? Int, let h = args["height"] as? Int,
            (16...1080).contains(w), (16...1920).contains(h), w % 2 == 0, h % 2 == 0,
            let rate = args["fps"] as? Int, (1...30).contains(rate),
            let from = args["start"] as? Int, let to = args["end"] as? Int,
            from >= 0, to > from, to - from <= 30000 else { throw Failure.invalid }
      width = w
      height = h
      fps = rate
      expected = ((to - from) * rate + 999) / 1000
      start = CMTime(value: Int64(from), timescale: 1000)
      duration = CMTime(value: Int64(to - from), timescale: 1000)
      output = URL(fileURLWithPath: out)
      silent = output.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".mov")
      audio = AVURLAsset(url: URL(fileURLWithPath: path), options: [
        AVURLAssetPreferPreciseDurationAndTimingKey: true,
        AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
      ])
      guard audio.tracks(withMediaType: .audio).first != nil, audio.duration.isNumeric,
            audio.duration > start else { throw Failure.audio }
      writer = try AVAssetWriter(outputURL: silent, fileType: .mov)
      video = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
        AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 8_000_000,
                                         AVVideoExpectedSourceFrameRateKey: rate]
      ])
      adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
      ])
      guard writer.canAdd(video) else { throw Failure.video }
      writer.add(video)
      guard writer.startWriting() else { throw Failure.video }
      writer.startSession(atSourceTime: .zero)
    }

    func append(_ bytes: Data) throws {
      guard !finishing, count < expected, bytes.count == width * height * 4 else { throw Failure.invalid }
      let deadline = DispatchTime.now() + .seconds(5)
      while !video.isReadyForMoreMediaData {
        guard writer.status == .writing, DispatchTime.now() < deadline else { throw Failure.video }
        Thread.sleep(forTimeInterval: 0.003)
      }
      var pixel: CVPixelBuffer?
      guard let pool = adaptor.pixelBufferPool,
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == kCVReturnSuccess,
            let buffer = pixel else { throw Failure.video }
      try bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        guard let address = raw.baseAddress,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw Failure.video }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: address),
                                   height: vImagePixelCount(height), width: vImagePixelCount(width),
                                   rowBytes: width * 4)
        var target = vImage_Buffer(data: CVPixelBufferGetBaseAddress(buffer),
                                   height: source.height, width: source.width,
                                   rowBytes: CVPixelBufferGetBytesPerRow(buffer))
        guard vImagePermuteChannels_ARGB8888(&source, &target, [2, 1, 0, 3], 0) == kvImageNoError else {
          throw Failure.video
        }
      }
      let time = CMTime(value: Int64(count), timescale: CMTimeScale(fps))
      guard adaptor.append(buffer, withPresentationTime: time) else { throw Failure.video }
      count += 1
    }

    func finish(queue: DispatchQueue, completion: @escaping Completion) throws {
      guard !finishing, count == expected else { throw Failure.invalid }
      finishing = true
      writer.endSession(atSourceTime: duration)
      video.markAsFinished()
      writer.finishWriting {
        queue.async {
          guard !self.cancelled else { completion(.failure(Failure.cancelled)); return }
          do {
            guard self.writer.status == .completed else { throw Failure.video }
            let export = try self.compose()
            self.exporter = export
            export.exportAsynchronously {
              queue.async {
                if self.cancelled { completion(.failure(Failure.cancelled)) }
                else if export.status == .completed { completion(.success(self.output.path)) }
                else { completion(.failure(Failure.video)) }
              }
            }
          } catch { completion(.failure(error)) }
        }
      }
    }

    private func compose() throws -> AVAssetExportSession {
      let picture = AVURLAsset(url: silent)
      let mix = AVMutableComposition()
      guard let image = picture.tracks(withMediaType: .video).first,
            let sound = audio.tracks(withMediaType: .audio).first,
            let videoTrack = mix.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
            let audioTrack = mix.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
      else { throw Failure.audio }
      let length = CMTimeMinimum(duration, picture.duration)
      let playable = CMTimeMinimum(length, CMTimeSubtract(audio.duration, start))
      guard playable > .zero else { throw Failure.audio }
      try videoTrack.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: image, at: .zero)
      try audioTrack.insertTimeRange(CMTimeRange(start: start, duration: playable), of: sound, at: .zero)
      guard let export = AVAssetExportSession(asset: mix, presetName: AVAssetExportPresetHighestQuality),
            export.supportedFileTypes.contains(.mp4) else { throw Failure.video }
      let ramp = CMTimeMinimum(CMTime(value: 100, timescale: 1000), CMTimeMultiplyByFloat64(playable, multiplier: 0.25))
      let params = AVMutableAudioMixInputParameters(track: audioTrack)
      params.setVolumeRamp(fromStartVolume: 0, toEndVolume: 1, timeRange: CMTimeRange(start: .zero, duration: ramp))
      params.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0,
                           timeRange: CMTimeRange(start: CMTimeSubtract(playable, ramp), duration: ramp))
      let levels = AVMutableAudioMix()
      levels.inputParameters = [params]
      export.audioMix = levels
      export.outputURL = output
      export.outputFileType = .mp4
      export.shouldOptimizeForNetworkUse = true
      return export
    }

    func cancel() {
      cancelled = true
      exporter?.cancelExport()
      if writer.status == .writing { writer.cancelWriting() }
    }
  }
}
