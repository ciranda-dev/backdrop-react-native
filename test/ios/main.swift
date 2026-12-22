// Runs BackdropEffect.process on one queue and stats() on another, under the Thread Sanitizer
import CoreVideo
import Foundation

var made: CVPixelBuffer?
let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
CVPixelBufferCreate(nil, 640, 360, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes as CFDictionary, &made)
guard let frame = made else { fatalError("no frame") }

let effect = BackdropEffect.shared
try effect.set(.light, picture: nil, ref: nil)
let camera = DispatchQueue(label: "camera")
let group = DispatchGroup()
camera.async(group: group) {
  for _ in 0..<60 { _ = effect.process(frame, maxWidth: 360, maxHeight: 640) }
}
DispatchQueue.global().async(group: group) {
  for _ in 0..<2000 { _ = effect.stats() }
}
group.wait()
let stats = effect.stats()
print("frames \(stats["frames"] ?? 0), refused \(stats["refused"] ?? 0)")
if (stats["frames"] as? Int ?? 0) == 0 { fatalError("no frame was drawn: \(stats["error"] ?? "no error")") }
