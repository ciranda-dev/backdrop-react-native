// The JavaScript side of the engine (src/index.ts), as an Expo module: picking the effect, reading
// its status and counts, and preparing a person's own picture. Frames never come through here.
// Expo Modules API: Module, Function, AsyncFunction, Events.
package dev.ciranda.backdrop

import expo.modules.kotlin.exception.CodedException
import expo.modules.kotlin.modules.Module
import expo.modules.kotlin.modules.ModuleDefinition

class BackdropModule : Module() {
  private var token: Int? = null

  override fun definition() = ModuleDefinition {
    Name("CirandaBackdrop")

    Events("onStatus")

    // A new JavaScript runtime starts with the effect off: what an earlier one picked doesn't
    // linger behind a pick this one never made
    OnCreate {
      appContext.reactContext?.let { BackdropEffect.init(it) }
      try {
        BackdropEffect.set(BackdropMode.OFF, null, null)
      } catch (_: Exception) {}
      token = BackdropEffect.observe { status -> sendEvent("onStatus", status) }
    }

    OnDestroy {
      token?.let { BackdropEffect.unobserve(it) }
    }

    Function("isSupported") { BackdropEffect.isSupported }

    Function("engine") { if (BackdropEffect.isSupported) "litert" else "none" }

    Function("getEffect") { BackdropEffect.effect() }

    Function("status") { BackdropEffect.status() }

    Function("stats") { BackdropEffect.stats() }

    // The picture is read here, off the JavaScript thread, before the pick takes effect
    AsyncFunction("setEffect") { mode: String, picture: String? ->
      val next = BackdropMode.of(mode) ?: throw CodedException("ERR_BACKDROP_MODE", "Unknown mode: $mode", null)
      try {
        val image = if (next == BackdropMode.IMAGE) {
          BackdropEffect.readPicture(picture ?: throw BackdropException("ERR_BACKDROP_PICTURE", "No picture"))
        } else {
          null
        }
        BackdropEffect.set(next, image, if (next == BackdropMode.IMAGE) picture else null)
      } catch (err: BackdropException) {
        throw CodedException(err.code, err.message ?: "The effect couldn’t start", null)
      }
    }

    AsyncFunction("preparePicture") { source: String, target: String, longest: Int, shortest: Int ->
      try {
        BackdropEffect.preparePicture(source, target, longest.coerceIn(64, 4096), shortest.coerceIn(64, 4096))
      } catch (err: BackdropException) {
        throw CodedException(err.code, err.message ?: "Couldn’t read that picture", null)
      } catch (err: Exception) {
        throw CodedException("ERR_BACKDROP_PICTURE", err.message ?: "Couldn’t read that picture", null)
      }
    }
  }
}
