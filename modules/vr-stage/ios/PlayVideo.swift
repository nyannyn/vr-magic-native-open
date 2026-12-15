import AVFoundation
import CoreGraphics
import CoreVideo

/// A flat (one eye) H.264 video of a play, made from the marked spectator pictures.
/// All calls must come from the same serial queue.
final class PlayVideo {
  let url: URL
  private var writer: AVAssetWriter?
  private var input: AVAssetWriterInput?
  private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
  private var size: CGSize = .zero
  private var t0: CFTimeInterval = -1
  private var lastT: CFTimeInterval = -1
  private(set) var frames = 0
  private(set) var failed: String?

  init(url: URL) {
    self.url = url
  }

  /// the video size is set by the first picture: its width scaled to `width`, both sides even
  private func open(for image: CGImage, width: CGFloat) -> Bool {
    let k = min(1, width / CGFloat(max(1, image.width)))
    let w = Int((CGFloat(image.width) * k / 2).rounded()) * 2
    let h = Int((CGFloat(image.height) * k / 2).rounded()) * 2
    guard w >= 16, h >= 16 else { return false }
    try? FileManager.default.removeItem(at: url)
    do {
      let wr = try AVAssetWriter(outputURL: url, fileType: .mp4)
      let settings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: w,
        AVVideoHeightKey: h,
        AVVideoCompressionPropertiesKey: [
          AVVideoAverageBitRateKey: 1_200_000,
          AVVideoMaxKeyFrameIntervalKey: 20,
        ],
      ]
      let inp = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
      inp.expectsMediaDataInRealTime = true
      let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: inp, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: w,
        kCVPixelBufferHeightKey as String: h,
      ])
      guard wr.canAdd(inp) else { failed = "cannot add video input"; return false }
      wr.add(inp)
      guard wr.startWriting() else { failed = wr.error?.localizedDescription ?? "startWriting failed"; return false }
      wr.startSession(atSourceTime: .zero)
      writer = wr
      input = inp
      adaptor = ad
      size = CGSize(width: w, height: h)
      return true
    } catch {
      failed = error.localizedDescription
      return false
    }
  }

  /// add one picture taken at `t` (seconds, any clock that only goes forward)
  func append(_ image: CGImage, at t: CFTimeInterval, width: CGFloat) {
    if failed != nil { return }
    if writer == nil && !open(for: image, width: width) { return }
    guard let wr = writer, wr.status == .writing, let inp = input, let ad = adaptor else { return }
    guard inp.isReadyForMoreMediaData else { return }
    if t0 < 0 { t0 = t }
    let rel = t - t0
    if rel <= lastT { return }
    guard let pool = ad.pixelBufferPool else { return }
    var pb: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let buf = pb else { return }
    CVPixelBufferLockBaseAddress(buf, [])
    let ctx = CGContext(
      data: CVPixelBufferGetBaseAddress(buf),
      width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
      bytesPerRow: CVPixelBufferGetBytesPerRow(buf), space: CGColorSpaceCreateDeviceRGB(),
      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    if let c = ctx {
      c.setFillColor(CGColor(gray: 0, alpha: 1))
      c.fill(CGRect(origin: .zero, size: size))
      // keep the picture's shape if it changes size mid play (two eyes / one eye)
      let iw = CGFloat(image.width), ih = CGFloat(image.height)
      let k = min(size.width / iw, size.height / ih)
      let dw = iw * k, dh = ih * k
      c.interpolationQuality = .medium
      c.draw(image, in: CGRect(x: (size.width - dw) / 2, y: (size.height - dh) / 2, width: dw, height: dh))
    }
    CVPixelBufferUnlockBaseAddress(buf, [])
    if ctx != nil && ad.append(buf, withPresentationTime: CMTime(seconds: rel, preferredTimescale: 600)) {
      lastT = rel
      frames += 1
    }
  }

  /// close the file; `done(true)` when there is a video worth keeping
  func finish(_ done: @escaping (Bool) -> Void) {
    guard let wr = writer, wr.status == .writing, let inp = input else { done(false); return }
    inp.markAsFinished()
    let n = frames
    wr.finishWriting { [weak self] in
      if wr.status != .completed { self?.failed = wr.error?.localizedDescription ?? "finishWriting failed" }
      done(wr.status == .completed && n > 0)
    }
  }
}
