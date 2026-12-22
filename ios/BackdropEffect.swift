// The engine on Apple platforms: Vision's person segmentation (VNGeneratePersonSegmentationRequest,
// iOS 15 / macOS 12) gives the mask, Core Image on Metal draws the blur or the picture behind the
// person, into a pooled NV12 buffer of the size the host sends. Nothing is downloaded or reported:
// Vision and Core Image are the system's own, on the device; no model ships for Apple platforms.
//
// The host calls `process(_:maxWidth:maxHeight:)` on its camera queue for each frame it would send
// or show, before it packs or encodes it, and gets back:
// - .passthrough: the effect is off; the host's raw frame is its own to use
// - .processed(buffer): the frame with the effect drawn, NV12 (420v/420f as the source), at most
//   maxWidth × maxHeight, the source's shape kept, even sides
// - .refused: the effect is picked and this frame couldn't be drawn (starting, a failed request,
//   stopped): the host sends nothing for it. Never the raw frame (fail closed)
// A frame decided raw keeps its `generation`: `rawAllowed(since:)` tells the host, just before it
// sends one, whether an effect was picked since (then it must drop it).
//
// The engine measures itself (milliseconds per frame, never a picture): a 2 s check after a pick,
// steps down when it falls behind (no edge refinement, then every other frame segmented, then the
// fast quality and a rougher blur), and stops for good (until the next pick) when it can't hold
// 12 frames a second for 5 s, when Vision fails 5 times in a row, or when the system's thermal state
// stays serious or worse for 10 s.
import AVFoundation
import CoreImage
import CoreVideo
import Foundation
import ImageIO
import Metal
import Vision

public enum BackdropMode: String, CaseIterable {
  case off, light, strong, image
}

public enum BackdropResult {
  case passthrough
  case processed(CVPixelBuffer)
  case refused
}

public struct BackdropError: Error, LocalizedError {
  public let code: String
  public let message: String
  public var errorDescription: String? { message }
  init(_ code: String, _ message: String) {
    self.code = code
    self.message = message
  }
}

public final class BackdropEffect {
  public static let shared = BackdropEffect()

  // Vision's person segmentation is iOS 15+ / macOS 12+. It fails on the iOS simulator (every
  // request throws there, CPU compute device or not), so the simulator reports no support
  public static var isSupported: Bool {
    #if targetEnvironment(simulator)
      return false
    #else
      if #available(iOS 15.0, macOS 12.0, *) { return true }
      return false
    #endif
  }

  // The numbers the engine decides by, in milliseconds and seconds
  public static let budgetMs = 25.0 // p95 above it: one step down
  public static let calmMs = 12.0 // p95 under it for 30 s: one step back up
  public static let tooSlowMs = 1000.0 / 15 // the check's p95 above it: this device can't
  public static let slowMs = 1000.0 / 12 // the median above it for 5 s: stopped ('slow')
  public static let checkSeconds = 2.0
  public static let hotSeconds = 10.0

  // MARK: what is picked (under `lock`)

  private let lock = NSLock()
  private var mode: BackdropMode = .off
  private var pictureRef: String?
  private var picture: CIImage?
  private var _generation = 0
  private var state = "off"
  private var reason: String?
  private var verdictMs: Double?
  private var level = 0
  private var passed = Set<BackdropMode>() // modes whose check passed this session
  private var observers: [Int: ([String: Any]) -> Void] = [:]
  private var nextObserver = 0

  // MARK: the engine (on the host's camera queue)

  private lazy var context: CIContext = {
    if let device = MTLCreateSystemDefaultDevice() {
      return CIContext(
        mtlDevice: device,
        options: [.workingColorSpace: NSNull(), .cacheIntermediates: false, .name: "backdrop"])
    }
    return CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
  }()
  private var requests: [VNRequestQualityLevelHolder] = []
  private let sequence = VNSequenceRequestHandler()
  private var pool: CVPixelBufferPool?
  private var poolKey = (0, 0, OSType(0))
  private var backdrop: (key: String, image: CIImage)?
  private var lastMask: CVPixelBuffer?
  private var frameIndex = 0
  private var failures = 0
  private let measures = NSLock() // stats() reads these off the camera queue
  private var times: [(at: Double, ms: Double)] = []
  private var checkFrom: Double?
  private var levelAt = 0.0
  private var calmSince: Double?
  private var slowSince: Double?
  private var hotSince: Double?
  private var frames = 0
  private var refusedCount = 0
  private var lastMs: Double?
  private var lastError: String? // the engine's last failure, as a domain and a code (never a picture)

  private init() {}

  // MARK: picking

  public var currentMode: BackdropMode {
    lock.lock()
    defer { lock.unlock() }
    return mode
  }

  public var isOn: Bool { currentMode != .off }

  // Bumped by every pick: a raw frame decided under an older one may not go out once an effect is on
  public var generation: Int {
    lock.lock()
    defer { lock.unlock() }
    return _generation
  }

  public func rawAllowed(since generation: Int) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return mode == .off && _generation == generation
  }

  // Picks the effect. `picture` (for .image only): a file URL or a bundled picture's URL, read once
  // here, before anything changes, so a picture that can't be read leaves the effect as it was.
  // From the moment this returns every frame is processed or refused, never passed through raw
  public func set(_ next: BackdropMode, picture url: URL?, ref: String?) throws {
    if next != .off && !Self.isSupported {
      throw BackdropError("ERR_BACKDROP_UNSUPPORTED", "This device can’t run the effect")
    }
    var image: CIImage?
    if next == .image {
      guard let url = url else { throw BackdropError("ERR_BACKDROP_PICTURE", "No picture") }
      image = try Self.readPicture(url)
    }
    lock.lock()
    mode = next
    pictureRef = next == .image ? ref : nil
    picture = image
    _generation += 1
    state = next == .off ? "off" : "starting"
    reason = nil
    verdictMs = nil
    level = 0
    lock.unlock()
    resetMeasures = true
    announce()
  }

  // Read on the camera queue at the next frame (the measures belong to that queue)
  private var _reset = false
  private var resetMeasures: Bool {
    get {
      lock.lock()
      defer { lock.unlock() }
      return _reset
    }
    set {
      lock.lock()
      _reset = newValue
      lock.unlock()
    }
  }

  public func effect() -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    return ["mode": mode.rawValue, "picture": pictureRef as Any]
  }

  public func status() -> [String: Any] {
    lock.lock()
    defer { lock.unlock() }
    return statusLocked()
  }

  private func statusLocked() -> [String: Any] {
    [
      "state": state,
      "mode": mode.rawValue,
      "reason": reason as Any,
      "p95Ms": verdictMs as Any,
      "level": level
    ]
  }

  // Counts and milliseconds only (never a picture), for a call log
  public func stats() -> [String: Any] {
    lock.lock()
    var out = statusLocked()
    lock.unlock()
    measures.lock()
    let recent = times.map { $0.ms }
    let frames = self.frames
    let refused = refusedCount
    let lastMs = self.lastMs
    let lastError = self.lastError
    measures.unlock()
    out["engine"] = "vision"
    out["frames"] = frames
    out["refused"] = refused
    out["p50Ms"] = Self.percentile(recent, 0.5) as Any
    out["p95Ms"] = (out["p95Ms"] as? Double) ?? Self.percentile(recent, 0.95) as Any
    out["lastMs"] = lastMs as Any
    out["thermal"] = Self.thermalName(ProcessInfo.processInfo.thermalState)
    out["error"] = lastError as Any
    return out
  }

  // Each change of state, mode or level, on the thread that made it
  @discardableResult
  public func observe(_ fn: @escaping ([String: Any]) -> Void) -> Int {
    lock.lock()
    defer { lock.unlock() }
    nextObserver += 1
    observers[nextObserver] = fn
    return nextObserver
  }

  public func unobserve(_ token: Int) {
    lock.lock()
    observers.removeValue(forKey: token)
    lock.unlock()
  }

  private func announce() {
    lock.lock()
    let status = statusLocked()
    let targets = Array(observers.values)
    lock.unlock()
    for fn in targets { fn(status) }
  }

  // MARK: frames

  // On the host's camera queue, one frame at a time
  public func process(_ frame: CVPixelBuffer, maxWidth: Int, maxHeight: Int) -> BackdropResult {
    lock.lock()
    let mode = self.mode
    let state = self.state
    let level = self.level
    let picture = self.picture
    let generation = _generation
    lock.unlock()
    if mode == .off { return .passthrough }
    if resetMeasures {
      resetMeasures = false
      measure {
        times = []
        frames = 0
        refusedCount = 0
      }
      checkFrom = nil
      calmSince = nil
      slowSince = nil
      hotSince = nil
      failures = 0
      lastMask = nil
      backdrop = nil
      levelAt = CACurrentMediaTime()
    }
    if state == "stopped" {
      measure { refusedCount += 1 }
      return .refused
    }
    let started = CACurrentMediaTime()
    guard let out = draw(frame, mode: mode, level: level, picture: picture, maxWidth: maxWidth, maxHeight: maxHeight) else {
      measure { refusedCount += 1 }
      failures += 1
      if failures >= 5 { stop("broken", generation: generation) }
      return .refused
    }
    failures = 0
    let now = CACurrentMediaTime()
    let ms = (now - started) * 1000
    measured(ms, at: now, generation: generation)
    // a pick that came while this frame was drawn: the frame belongs to the old one
    if self.generation != generation && currentMode == .off { return .refused }
    return .processed(out)
  }

  // MARK: drawing

  private func draw(
    _ frame: CVPixelBuffer, mode: BackdropMode, level: Int, picture: CIImage?, maxWidth: Int,
    maxHeight: Int
  ) -> CVPixelBuffer? {
    guard #available(iOS 15.0, macOS 12.0, *) else { return nil }
    let sourceWidth = CVPixelBufferGetWidth(frame)
    let sourceHeight = CVPixelBufferGetHeight(frame)
    if sourceWidth < 16 || sourceHeight < 16 { return nil }
    let scale = min(1, min(Double(maxWidth) / Double(sourceWidth), Double(maxHeight) / Double(sourceHeight)))
    let width = max(2, Int((Double(sourceWidth) * scale / 2).rounded()) * 2)
    let height = max(2, Int((Double(sourceHeight) * scale / 2).rounded()) * 2)
    let extent = CGRect(x: 0, y: 0, width: width, height: height)

    // the mask: Vision on the full frame (it scales it itself), every frame or every other one
    frameIndex &+= 1
    let reuse = level >= 2 && frameIndex % 2 == 0 && lastMask != nil
    var mask = lastMask
    if !reuse {
      let request = self.request(fast: level >= 3)
      do {
        try sequence.perform([request.request], on: frame, orientation: .up)
      } catch {
        let failure = error as NSError
        measure { lastError = "\(failure.domain) \(failure.code)" }
        return nil
      }
      guard let result = request.request.results?.first else {
        measure { lastError = "no mask" }
        return nil
      }
      mask = result.pixelBuffer
      lastMask = mask
    }
    guard let maskBuffer = mask else { return nil }

    let source = CIImage(cvPixelBuffer: frame)
    let sx = Double(width) / Double(sourceWidth)
    let sy = Double(height) / Double(sourceHeight)
    let person = (sx == 1 && sy == 1 ? source : source.applyingFilter(
      "CILanczosScaleTransform", parameters: ["inputScale": sy, "inputAspectRatio": sx / sy]))
      .clampedToExtent().cropped(to: extent)

    let rawMask = CIImage(cvPixelBuffer: maskBuffer)
    let mx = Double(width) / rawMask.extent.width
    let my = Double(height) / rawMask.extent.height
    var matte = rawMask.samplingLinear().transformed(by: CGAffineTransform(scaleX: mx, y: my))
      .clampedToExtent().cropped(to: extent)
    if level == 0, let guided = CIFilter(name: "CIGuidedFilter") {
      // edges follow the frame's own detail (a joint upsample of the mask)
      guided.setValue(rawMask, forKey: kCIInputImageKey)
      guided.setValue(person, forKey: "inputGuideImage")
      guided.setValue(max(1.0, Double(width) / 180), forKey: kCIInputRadiusKey)
      guided.setValue(1e-3, forKey: "inputEpsilon")
      if let out = guided.outputImage { matte = out.clampedToExtent().cropped(to: extent) }
    }
    // a soft S curve: background and person firm, the edge band narrow
    matte = matte.applyingFilter(
      "CIToneCurve",
      parameters: [
        "inputPoint0": CIVector(x: 0, y: 0), "inputPoint1": CIVector(x: 0.3, y: 0.04),
        "inputPoint2": CIVector(x: 0.5, y: 0.5), "inputPoint3": CIVector(x: 0.7, y: 0.96),
        "inputPoint4": CIVector(x: 1, y: 1)
      ]
    ).applyingFilter(
      "CIColorClamp",
      parameters: [
        "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 1),
        "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
      ]
    ).cropped(to: extent)

    let behind: CIImage
    if mode == .image, let picture = picture {
      behind = backdropImage(picture, width: width, height: height)
    } else {
      behind = blurred(person, matte: matte, strong: mode == .strong, rough: level >= 2, extent: extent)
    }
    let composed = person.applyingFilter(
      "CIBlendWithMask",
      parameters: [kCIInputBackgroundImageKey: behind, kCIInputMaskImageKey: matte]
    ).cropped(to: extent)

    guard let target = buffer(width, height, CVPixelBufferGetPixelFormatType(frame)) else { return nil }
    CVBufferPropagateAttachments(frame, target)
    context.render(composed, to: target, bounds: extent, colorSpace: nil)
    return target
  }

  // The room blurred with the person left out of it (a normalized convolution, as Meet does): the
  // frame times (1 - mask) and (1 - mask) itself, both made small, blurred and brought back, then
  // divided, so the person's colours don't bleed into the blur around them
  private func blurred(_ person: CIImage, matte: CIImage, strong: Bool, rough: Bool, extent: CGRect) -> CIImage {
    let factor: CGFloat = rough ? 8 : 4
    let sigma = (strong ? 14.0 : 4.0) * Double(extent.width) / 360 / Double(factor)
    let room = matte.applyingFilter("CIColorInvert")
    let black = CIImage(color: .black).cropped(to: extent)
    let weighted = person.applyingFilter(
      "CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: black, kCIInputMaskImageKey: room])
    let small = CGAffineTransform(scaleX: 1 / factor, y: 1 / factor)
    let big = CGAffineTransform(scaleX: factor, y: factor)
    func soften(_ image: CIImage) -> CIImage {
      image.samplingLinear().transformed(by: small)
        .clampedToExtent()
        .applyingGaussianBlur(sigma: max(0.6, sigma))
        .transformed(by: big)
        .cropped(to: extent)
    }
    let sum = soften(weighted)
    let weight = soften(room).applyingFilter(
      "CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0.02, y: 0.02, z: 0.02, w: 1)])
    // CIDivideBlendMode: the background divided by the input
    return weight.applyingFilter("CIDivideBlendMode", parameters: [kCIInputBackgroundImageKey: sum])
      .cropped(to: extent)
  }

  // The picture cover-fitted to the frame once per size and pick, kept as a GPU-backed buffer
  private func backdropImage(_ picture: CIImage, width: Int, height: Int) -> CIImage {
    let key = "\(width)x\(height)/\(generation)"
    if let cached = backdrop, cached.key == key { return cached.image }
    let fit = max(Double(width) / picture.extent.width, Double(height) / picture.extent.height)
    let scaled = picture.applyingFilter("CILanczosScaleTransform", parameters: ["inputScale": fit, "inputAspectRatio": 1.0])
    let dx = (scaled.extent.width - Double(width)) / 2 + scaled.extent.minX
    let dy = (scaled.extent.height - Double(height)) / 2 + scaled.extent.minY
    let placed = scaled.transformed(by: CGAffineTransform(translationX: -dx, y: -dy))
      .clampedToExtent().cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    var image = placed
    var made: CVPixelBuffer?
    let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
    if CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &made) == kCVReturnSuccess,
      let buffer = made
    {
      context.render(placed, to: buffer, bounds: placed.extent, colorSpace: nil)
      image = CIImage(cvPixelBuffer: buffer)
    }
    backdrop = (key, image)
    return image
  }

  private func buffer(_ width: Int, _ height: Int, _ format: OSType) -> CVPixelBuffer? {
    let wanted =
      format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
      ? format : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    if pool == nil || poolKey != (width, height, wanted) {
      var made: CVPixelBufferPool?
      let attributes: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: wanted,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        kCVPixelBufferMetalCompatibilityKey as String: true
      ]
      CVPixelBufferPoolCreate(
        nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 3] as CFDictionary,
        attributes as CFDictionary, &made)
      pool = made
      poolKey = (width, height, wanted)
    }
    guard let pool = pool else { return nil }
    var out: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
    return out
  }

  // One request per quality, kept for the whole session: Vision smooths a request's masks over the
  // frames of a sequence (WWDC21 10040)
  private func request(fast: Bool) -> VNRequestQualityLevelHolder {
    if requests.isEmpty, #available(iOS 15.0, macOS 12.0, *) {
      requests = [VNRequestQualityLevelHolder(fast: false), VNRequestQualityLevelHolder(fast: true)]
    }
    return requests[fast ? 1 : 0]
  }

  // MARK: measuring

  private func measure(_ change: () -> Void) {
    measures.lock()
    change()
    measures.unlock()
  }

  private func measured(_ ms: Double, at now: Double, generation: Int) {
    measure {
      frames += 1
      lastMs = ms
      times.append((now, ms))
      times.removeAll { now - $0.at > 5 }
    }
    lock.lock()
    let mode = self.mode
    var state = self.state
    var level = self.level
    let needsCheck = !passed.contains(mode)
    let current = _generation == generation
    lock.unlock()
    if !current { return }
    var reason: String?
    var verdict: Double?
    var changed = false

    // the system's heat: serious or worse for 10 s stops it
    let thermal = ProcessInfo.processInfo.thermalState
    if thermal == .serious || thermal == .critical {
      hotSince = hotSince ?? now
      if now - hotSince! >= Self.hotSeconds { reason = "hot" }
    } else {
      hotSince = nil
    }

    if reason == nil {
      if state == "starting" {
        state = needsCheck ? "checking" : (level >= 2 ? "lower" : "on")
        if needsCheck { checkFrom = now }
        changed = true
      } else if state == "checking", let from = checkFrom, now - from >= Self.checkSeconds {
        let window = times.filter { $0.at >= from }.map { $0.ms }
        let p95 = Self.percentile(window, 0.95) ?? ms
        if p95 > Self.tooSlowMs {
          reason = "too-slow"
          verdict = p95
        } else {
          lock.lock()
          passed.insert(mode)
          lock.unlock()
          state = level >= 2 ? "lower" : "on"
          changed = true
        }
      }
    }

    if reason == nil && (state == "on" || state == "lower") {
      let recent = times.filter { now - $0.at <= 2 }.map { $0.ms }
      let p95 = Self.percentile(recent, 0.95) ?? ms
      let median = Self.percentile(times.map { $0.ms }, 0.5) ?? ms
      if median > Self.slowMs {
        slowSince = slowSince ?? now
        if now - slowSince! >= 5 { reason = "slow" }
      } else {
        slowSince = nil
      }
      if p95 > Self.budgetMs && level < 3 && now - levelAt >= 2 {
        level += 1
        levelAt = now
        calmSince = nil
        changed = true
      } else if p95 < Self.calmMs && level > 0 {
        calmSince = calmSince ?? now
        if now - calmSince! >= 30 {
          level -= 1
          levelAt = now
          calmSince = nil
          changed = true
        }
      } else {
        calmSince = nil
      }
      let named = level >= 2 ? "lower" : "on"
      if named != state {
        state = named
        changed = true
      }
    }

    if let reason = reason {
      stop(reason, generation: generation, verdict: verdict)
      return
    }
    if changed {
      lock.lock()
      if _generation == generation {
        self.state = state
        self.level = level
      }
      lock.unlock()
      announce()
    }
  }

  private func stop(_ why: String, generation: Int, verdict: Double? = nil) {
    lock.lock()
    guard _generation == generation, state != "stopped" else {
      lock.unlock()
      return
    }
    state = "stopped"
    reason = why
    verdictMs = verdict
    lock.unlock()
    announce()
  }

  static func percentile(_ values: [Double], _ p: Double) -> Double? {
    if values.isEmpty { return nil }
    let sorted = values.sorted()
    let index = min(sorted.count - 1, max(0, Int((Double(sorted.count) * p).rounded(.up)) - 1))
    return sorted[index]
  }

  static func thermalName(_ state: ProcessInfo.ThermalState) -> String {
    switch state {
    case .nominal: return "nominal"
    case .fair: return "fair"
    case .serious: return "serious"
    case .critical: return "critical"
    @unknown default: return "unknown"
    }
  }

  // MARK: pictures

  // A still read once into memory, upright (its EXIF orientation applied), at most 1920 a side
  static func readPicture(_ url: URL) throws -> CIImage {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
      throw BackdropError("ERR_BACKDROP_PICTURE", "Couldn’t read that picture")
    }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: 1920,
      kCGImageSourceShouldCacheImmediately: true
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
      throw BackdropError("ERR_BACKDROP_PICTURE", "Couldn’t read that picture")
    }
    return CIImage(cgImage: image)
  }

  // A person's own still made fit for a background: upright, scaled to fit longest × shortest (its
  // own shape kept), written as a JPEG with no metadata (no EXIF, no GPS, no orientation tag: the
  // pixels are already upright)
  public static func preparePicture(source: URL, target: URL, longest: Int, shortest: Int) throws -> [String: Any] {
    guard let input = CGImageSourceCreateWithURL(source as CFURL, nil) else {
      throw BackdropError("ERR_BACKDROP_PICTURE", "Couldn’t read that picture")
    }
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: max(longest, shortest),
      kCGImageSourceShouldCacheImmediately: true
    ]
    guard let upright = CGImageSourceCreateThumbnailAtIndex(input, 0, options as CFDictionary) else {
      throw BackdropError("ERR_BACKDROP_PICTURE", "Couldn’t read that picture")
    }
    let w = Double(upright.width)
    let h = Double(upright.height)
    let landscape = w >= h
    let fit = min(1, min(Double(longest) / (landscape ? w : h), Double(shortest) / (landscape ? h : w)))
    let width = max(1, Int((w * fit).rounded()))
    let height = max(1, Int((h * fit).rounded()))
    guard
      let space = CGColorSpace(name: CGColorSpace.sRGB),
      let canvas = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw BackdropError("ERR_BACKDROP_PICTURE", "Couldn’t read that picture") }
    canvas.interpolationQuality = .high
    canvas.draw(upright, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let drawn = canvas.makeImage() else {
      throw BackdropError("ERR_BACKDROP_PICTURE", "Couldn’t read that picture")
    }
    try? FileManager.default.removeItem(at: target)
    guard
      let output = CGImageDestinationCreateWithURL(target as CFURL, "public.jpeg" as CFString, 1, nil)
    else { throw BackdropError("ERR_BACKDROP_PICTURE", "Couldn’t write that picture") }
    // only the quality: no properties dictionary, so nothing of the original's metadata is written
    CGImageDestinationAddImage(output, drawn, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
    guard CGImageDestinationFinalize(output) else {
      throw BackdropError("ERR_BACKDROP_PICTURE", "Couldn’t write that picture")
    }
    return ["uri": target.absoluteString, "width": width, "height": height]
  }

  // The pictures this package ships, in the pod's resource bundle
  public static func bundledPicture(_ id: String) -> URL? {
    guard ["mist", "linen", "lamp", "dusk"].contains(id) else { return nil }
    let candidates = [Bundle(for: BackdropEffect.self), Bundle.main]
    for bundle in candidates {
      if let url = bundle.url(forResource: "CirandaBackdrop", withExtension: "bundle"),
        let resources = Bundle(url: url),
        let picture = resources.url(forResource: id, withExtension: "webp")
      {
        return picture
      }
      if let picture = bundle.url(forResource: id, withExtension: "webp") { return picture }
    }
    return nil
  }
}

// A person-segmentation request of one quality, kept across frames
final class VNRequestQualityLevelHolder {
  let request: VNGeneratePersonSegmentationRequest

  @available(iOS 15.0, macOS 12.0, *)
  init(fast: Bool) {
    let made = VNGeneratePersonSegmentationRequest()
    made.qualityLevel = fast ? .fast : .balanced
    made.outputPixelFormat = kCVPixelFormatType_OneComponent8
    request = made
  }
}

