// The JavaScript side of the engine (src/index.ts), as an Expo module: picking the effect, reading
// its status and counts, and preparing a person's own picture. Frames never come through here.
// Expo Modules API: Module, Function, AsyncFunction, Events.
import ExpoModulesCore

public class BackdropModule: Module {
  private var token: Int?

  public func definition() -> ModuleDefinition {
    Name("CirandaBackdrop")

    Events("onStatus")

    // A new JavaScript runtime starts with the effect off: what an earlier one picked doesn't
    // linger behind a pick this one never made
    OnCreate {
      try? BackdropEffect.shared.set(.off, picture: nil, ref: nil)
      self.token = BackdropEffect.shared.observe { [weak self] status in
        self?.sendEvent("onStatus", status)
      }
    }

    OnDestroy {
      if let token = self.token { BackdropEffect.shared.unobserve(token) }
    }

    Function("isSupported") { () -> Bool in
      return BackdropEffect.isSupported
    }

    Function("engine") { () -> String in
      return BackdropEffect.isSupported ? "vision" : "none"
    }

    Function("getEffect") { () -> [String: Any] in
      return BackdropEffect.shared.effect()
    }

    Function("status") { () -> [String: Any] in
      return BackdropEffect.shared.status()
    }

    Function("stats") { () -> [String: Any] in
      return BackdropEffect.shared.stats()
    }

    // The picture is read here, off the JavaScript thread, before the pick takes effect
    AsyncFunction("setEffect") { (mode: String, picture: String?) in
      guard let next = BackdropMode(rawValue: mode) else {
        throw BackdropError("ERR_BACKDROP_MODE", "Unknown mode: \(mode)")
      }
      var url: URL?
      if next == .image {
        guard let ref = picture else { throw BackdropError("ERR_BACKDROP_PICTURE", "No picture") }
        url = try Self.urlOf(ref)
      }
      try BackdropEffect.shared.set(next, picture: url, ref: next == .image ? picture : nil)
    }.runOnQueue(DispatchQueue.global(qos: .userInitiated))

    AsyncFunction("preparePicture") {
      (source: String, target: String, longest: Int, shortest: Int) -> [String: Any] in
      let from = try Self.urlOf(source)
      let to = try Self.urlOf(target)
      return try BackdropEffect.preparePicture(
        source: from, target: to, longest: max(64, min(4096, longest)),
        shortest: max(64, min(4096, shortest)))
    }.runOnQueue(DispatchQueue.global(qos: .userInitiated))
  }

  // 'bundled:<id>', a file:// URL or an absolute path; nothing else is read
  static func urlOf(_ ref: String) throws -> URL {
    if ref.hasPrefix("bundled:") {
      guard let url = BackdropEffect.bundledPicture(String(ref.dropFirst(8))) else {
        throw BackdropError("ERR_BACKDROP_PICTURE", "No such picture")
      }
      return url
    }
    if ref.hasPrefix("file://"), let url = URL(string: ref), url.isFileURL { return url }
    if ref.hasPrefix("/") { return URL(fileURLWithPath: ref) }
    throw BackdropError("ERR_BACKDROP_PICTURE", "A picture must be a file on this device")
  }
}

extension BackdropError: CodedError {
  public var description: String { message }
}
