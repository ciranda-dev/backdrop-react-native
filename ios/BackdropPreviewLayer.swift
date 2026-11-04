// A self view of processed frames: what the effect sends is what the person sees. A host shows this
// layer in place of its AVCaptureVideoPreviewLayer while an effect is on, and hands it each frame
// BackdropEffect.process returned. Mirrored for a front camera as the system's preview is.
import AVFoundation
import CoreMedia
import QuartzCore

public final class BackdropPreviewLayer: AVSampleBufferDisplayLayer {
  public var mirrored = false {
    didSet {
      if mirrored == oldValue { return }
      let flip = mirrored
      DispatchQueue.main.async {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.setAffineTransform(flip ? CGAffineTransform(scaleX: -1, y: 1) : .identity)
        CATransaction.commit()
      }
    }
  }

  public override init() {
    super.init()
    videoGravity = .resizeAspectFill
  }

  public override init(layer: Any) {
    super.init(layer: layer)
  }

  public required init?(coder: NSCoder) {
    super.init(coder: coder)
  }

  // Shows one frame at once (from any thread: it is enqueued on the main thread)
  public func show(_ buffer: CVPixelBuffer) {
    var format: CMVideoFormatDescription?
    CMVideoFormatDescriptionCreateForImageBuffer(
      allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
    guard let description = format else { return }
    var timing = CMSampleTimingInfo(
      duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
      decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    CMSampleBufferCreateReadyWithImageBuffer(
      allocator: nil, imageBuffer: buffer, formatDescription: description, sampleTiming: &timing,
      sampleBufferOut: &sample)
    guard let frame = sample else { return }
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(frame, createIfNecessary: true),
      CFArrayGetCount(attachments) > 0
    {
      let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
      CFDictionarySetValue(
        dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
    DispatchQueue.main.async {
      if self.status == .failed { self.flush() }
      self.enqueue(frame)
    }
  }

  // Nothing shown (the effect stopped, the camera closed)
  public func clear() {
    DispatchQueue.main.async { self.flushAndRemoveImage() }
  }
}
