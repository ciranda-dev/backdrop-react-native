// The engine on Android (ios/BackdropEffect.swift is the same on iOS): LiteRT runs the bundled
// MediaPipe Selfie Segmentation model and src/main/cpp/backdrop.c draws the blur or the picture
// behind the person into the host's I420 frame, in place. Nothing is downloaded or reported: the
// model is in this package's assets, LiteRT is the standalone Maven build (no Play services), and
// no code here touches the network.
//
// The host calls process(frame, offset, width, height) on its camera thread for each frame it
// would send or show, before it hands it on, and gets back:
// - PASSTHROUGH: the effect is off; the host's raw frame is its own to use
// - PROCESSED: the frame in place now has the effect drawn
// - REFUSED: the effect is picked and this frame couldn't be drawn (starting, a failure, stopped):
//   the host sends nothing for it. Never the raw frame (fail closed)
// A frame decided raw keeps the generation it was decided under: rawAllowed(since) says, just
// before the host sends one, whether an effect was picked since (then it must drop it).
//
// The engine measures itself (milliseconds per frame, never a picture): a 2 s check after a pick,
// steps down when it falls behind (every other frame segmented, then a rougher blur), and stops
// (until the next pick) when it can't hold 12 frames a second for 5 s, when the model fails 5 times
// in a row, or when the phone's thermal status stays severe or worse for 10 s.
package dev.ciranda.backdrop

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Matrix
import android.media.ExifInterface
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import java.io.File
import java.io.FileOutputStream
import java.io.InputStream
import java.util.concurrent.Executors

enum class BackdropMode(val id: String, val code: Int) {
  OFF("off", 0),
  LIGHT("light", 1),
  STRONG("strong", 2),
  IMAGE("image", 3);

  companion object {
    fun of(id: String): BackdropMode? = values().firstOrNull { it.id == id }
  }
}

enum class BackdropResult { PASSTHROUGH, PROCESSED, REFUSED }

class BackdropException(val code: String, message: String) : Exception(message)

// The C engine (backdrop.c)
internal object BackdropNative {
  @JvmStatic external fun create(model: ByteArray, threads: Int, xnnpack: Boolean): Long
  @JvmStatic external fun destroy(handle: Long)
  @JvmStatic external fun lastError(): String
  @JvmStatic external fun customCalls(): Int
  @JvmStatic external fun reset(handle: Long)
  @JvmStatic external fun setPicture(handle: Long, argb: IntArray?, width: Int, height: Int): Int
  @JvmStatic external fun process(
    handle: Long, buffer: ByteArray, offset: Int, width: Int, height: Int, mode: Int, level: Int, segment: Boolean
  ): Int
  @JvmStatic external fun toBitmap(buffer: ByteArray, offset: Int, width: Int, height: Int, bitmap: Bitmap): Int
}

object BackdropEffect {
  const val BUDGET_MS = 25.0 // p95 above it: one step down
  const val CALM_MS = 12.0 // p95 under it for 30 s: one step back up
  const val TOO_SLOW_MS = 1000.0 / 15 // the check's p95 above it: this phone can't
  const val SLOW_MS = 1000.0 / 12 // the median above it for 5 s: stopped ('slow')
  const val CHECK_MS = 2000L
  const val HOT_MS = 10000L
  const val ASSETS = "ciranda-backdrop"
  const val XNNPACK = true // LiteRT's XNNPACK delegate (test/android/bench.c measures both)
  val BUNDLED = listOf("mist", "linen", "lamp", "dusk")

  private var context: Context? = null
  private val nativeLock = Any()
  private var handle = 0L
  private var loadError: String? = null
  private var loaded = false

  // what is picked, under `lock`
  private val lock = Any()
  private var mode = BackdropMode.OFF
  private var pictureRef: String? = null
  private var generation = 0
  private var state = "off"
  private var reason: String? = null
  private var verdictMs: Double? = null
  private var level = 0
  private val passed = mutableSetOf<BackdropMode>()
  private val observers = LinkedHashMap<Int, (Map<String, Any?>) -> Unit>()
  private var nextObserver = 0
  @Volatile private var reset = false

  // the measures, on the camera thread
  private val times = ArrayDeque<Pair<Long, Double>>()
  private var checkFrom: Long? = null
  private var levelAt = 0L
  private var calmSince: Long? = null
  private var slowSince: Long? = null
  private var failures = 0
  private var frames = 0
  private var refused = 0
  private var lastMs: Double? = null
  private var frameIndex = 0

  // the phone's heat, as PowerManager says it (Android 10+)
  @Volatile private var thermal = 0
  @Volatile private var hotSince: Long? = null

  fun init(context: Context) {
    if (this.context != null) return
    this.context = context.applicationContext
    watchHeat(context.applicationContext)
  }

  // Loads LiteRT, this engine and the model once; false (and why, in stats) when it can't
  val isSupported: Boolean
    get() = load()

  private fun load(): Boolean {
    synchronized(nativeLock) {
      if (loaded) return handle != 0L
      val context = context ?: return false.also { loadError = "No context" }
      loaded = true
      return open(context)
    }
  }

  private fun open(context: Context): Boolean {
    try {
      System.loadLibrary("tensorflowlite_jni")
      System.loadLibrary("ciranda_backdrop")
      val model = context.assets.open("$ASSETS/selfie_segmentation.tflite").use { it.readBytes() }
      handle = BackdropNative.create(model, 2, XNNPACK)
      if (handle == 0L) loadError = BackdropNative.lastError()
    } catch (err: Throwable) {
      loadError = err.message ?: err.javaClass.simpleName
    }
    return handle != 0L
  }

  val currentMode: BackdropMode
    get() = synchronized(lock) { mode }

  val isOn: Boolean
    get() = currentMode != BackdropMode.OFF

  // Bumped by every pick: a raw frame decided under an older one may not go out once an effect is on
  fun generation(): Int = synchronized(lock) { generation }

  fun rawAllowed(since: Int): Boolean = synchronized(lock) { mode == BackdropMode.OFF && generation == since }

  // Picks the effect. For IMAGE, `picture` is the decoded picture (readPicture), set before anything
  // changes. From the moment this returns every frame is processed or refused, never passed raw
  fun set(next: BackdropMode, picture: Bitmap?, ref: String?) {
    if (next != BackdropMode.OFF && !isSupported) {
      throw BackdropException("ERR_BACKDROP_UNSUPPORTED", "This device can’t run the effect")
    }
    if (next == BackdropMode.IMAGE) {
      val image = picture ?: throw BackdropException("ERR_BACKDROP_PICTURE", "No picture")
      val pixels = IntArray(image.width * image.height)
      image.getPixels(pixels, 0, image.width, 0, 0, image.width, image.height)
      synchronized(nativeLock) {
        if (BackdropNative.setPicture(handle, pixels, image.width, image.height) != 0) {
          throw BackdropException("ERR_BACKDROP_PICTURE", BackdropNative.lastError())
        }
      }
    }
    synchronized(lock) {
      mode = next
      pictureRef = if (next == BackdropMode.IMAGE) ref else null
      generation++
      state = if (next == BackdropMode.OFF) "off" else "starting"
      reason = null
      verdictMs = null
      level = 0
    }
    reset = true
    announce()
  }

  fun effect(): Map<String, Any?> = synchronized(lock) { mapOf("mode" to mode.id, "picture" to pictureRef) }

  fun status(): Map<String, Any?> = synchronized(lock) { statusLocked() }

  private fun statusLocked(): Map<String, Any?> =
    mapOf("state" to state, "mode" to mode.id, "reason" to reason, "p95Ms" to verdictMs, "level" to level)

  // Counts and milliseconds only (never a picture), for a call log
  fun stats(): Map<String, Any?> {
    val base = synchronized(lock) { statusLocked() }
    val recent = synchronized(times) { times.map { it.second } }
    return base + mapOf(
      "engine" to if (handle != 0L) "litert" else "none",
      "frames" to frames,
      "refused" to refused,
      "p50Ms" to percentile(recent, 0.5),
      "p95Ms" to (base["p95Ms"] ?: percentile(recent, 0.95)),
      "lastMs" to lastMs,
      "thermal" to thermalName(thermal),
      "error" to loadError
    )
  }

  fun observe(fn: (Map<String, Any?>) -> Unit): Int = synchronized(lock) {
    nextObserver++
    observers[nextObserver] = fn
    nextObserver
  }

  fun unobserve(token: Int) {
    synchronized(lock) { observers.remove(token) }
  }

  private fun announce() {
    val (status, targets) = synchronized(lock) { statusLocked() to observers.values.toList() }
    for (fn in targets) {
      try {
        fn(status)
      } catch (_: Throwable) {}
    }
  }

  // ---- frames

  // On the host's camera thread: draws the effect into the I420 frame at frame[offset…] (width x
  // height, even sides: Y, then U, then V, each row packed)
  fun process(frame: ByteArray, offset: Int, width: Int, height: Int): BackdropResult {
    val (mode, state, level, generation) = synchronized(lock) { Quad(mode, state, level, generation) }
    if (mode == BackdropMode.OFF) return BackdropResult.PASSTHROUGH
    if (reset) {
      reset = false
      synchronized(times) { times.clear() }
      checkFrom = null
      calmSince = null
      slowSince = null
      frames = 0
      refused = 0
      failures = 0
      frameIndex = 0
      levelAt = SystemClock.elapsedRealtime()
      synchronized(nativeLock) { if (handle != 0L) BackdropNative.reset(handle) }
    }
    if (state == "stopped" || handle == 0L) {
      refused++
      return BackdropResult.REFUSED
    }
    frameIndex++
    val started = SystemClock.elapsedRealtimeNanos()
    val code = synchronized(nativeLock) {
      BackdropNative.process(handle, frame, offset, width, height, mode.code, level, level < 2 || frameIndex % 2 == 0)
    }
    if (code != 0) {
      refused++
      failures++
      if (failures >= 5) stop("broken", generation, null)
      return BackdropResult.REFUSED
    }
    failures = 0
    val ms = (SystemClock.elapsedRealtimeNanos() - started) / 1e6
    measured(ms, SystemClock.elapsedRealtime(), generation)
    return BackdropResult.PROCESSED
  }

  // A processed frame drawn into an RGBA_8888 bitmap of its size (a self view)
  fun toBitmap(frame: ByteArray, offset: Int, width: Int, height: Int, bitmap: Bitmap): Boolean =
    loaded && handle != 0L && BackdropNative.toBitmap(frame, offset, width, height, bitmap) == 0

  private data class Quad(val mode: BackdropMode, val state: String, val level: Int, val generation: Int)

  private fun measured(ms: Double, now: Long, generation: Int) {
    frames++
    lastMs = ms
    synchronized(times) {
      times.addLast(now to ms)
      while (times.isNotEmpty() && now - times.first().first > 5000) times.removeFirst()
    }
    val (mode, startState, startLevel, current) = synchronized(lock) {
      Quad(this.mode, this.state, this.level, this.generation)
    }
    if (current != generation) return
    var state = startState
    var level = startLevel
    val needsCheck = synchronized(lock) { mode !in passed }
    var reason: String? = null
    var verdict: Double? = null
    var changed = false
    val all = synchronized(times) { times.toList() }

    val hot = hotSince
    if (hot != null && now - hot >= HOT_MS) reason = "hot"

    if (reason == null) {
      if (state == "starting") {
        state = if (needsCheck) "checking" else if (level >= 2) "lower" else "on"
        if (needsCheck) checkFrom = now
        changed = true
      } else if (state == "checking") {
        val from = checkFrom
        if (from != null && now - from >= CHECK_MS) {
          val p95 = percentile(all.filter { it.first >= from }.map { it.second }, 0.95) ?: ms
          if (p95 > TOO_SLOW_MS) {
            reason = "too-slow"
            verdict = p95
          } else {
            synchronized(lock) { passed.add(mode) }
            state = if (level >= 2) "lower" else "on"
            changed = true
          }
        }
      }
    }

    if (reason == null && (state == "on" || state == "lower")) {
      val p95 = percentile(all.filter { now - it.first <= 2000 }.map { it.second }, 0.95) ?: ms
      val median = percentile(all.map { it.second }, 0.5) ?: ms
      if (median > SLOW_MS) {
        val since = slowSince ?: now.also { slowSince = it }
        if (now - since >= 5000) reason = "slow"
      } else {
        slowSince = null
      }
      if (p95 > BUDGET_MS && level < 3 && now - levelAt >= 2000) {
        level++
        levelAt = now
        calmSince = null
        changed = true
      } else if (p95 < CALM_MS && level > 0) {
        val since = calmSince ?: now.also { calmSince = it }
        if (now - since >= 30000) {
          level--
          levelAt = now
          calmSince = null
          changed = true
        }
      } else {
        calmSince = null
      }
      val named = if (level >= 2) "lower" else "on"
      if (named != state) {
        state = named
        changed = true
      }
    }

    if (reason != null) {
      stop(reason, generation, verdict)
      return
    }
    if (changed) {
      synchronized(lock) {
        if (this.generation == generation) {
          this.state = state
          this.level = level
        }
      }
      announce()
    }
  }

  private fun stop(why: String, generation: Int, verdict: Double?) {
    synchronized(lock) {
      if (this.generation != generation || state == "stopped") return
      state = "stopped"
      reason = why
      verdictMs = verdict
    }
    announce()
  }

  private fun percentile(values: List<Double>, p: Double): Double? {
    if (values.isEmpty()) return null
    val sorted = values.sorted()
    val index = (Math.ceil(sorted.size * p).toInt() - 1).coerceIn(0, sorted.size - 1)
    return sorted[index]
  }

  // ---- heat

  private fun watchHeat(context: Context) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return
    val power = context.getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return
    heat(power.currentThermalStatus)
    power.addThermalStatusListener(Executors.newSingleThreadExecutor()) { status -> heat(status) }
  }

  private fun heat(status: Int) {
    thermal = status
    hotSince = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && status >= PowerManager.THERMAL_STATUS_SEVERE) {
      hotSince ?: SystemClock.elapsedRealtime()
    } else {
      null
    }
  }

  private fun thermalName(status: Int): String? {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return null
    return when {
      status >= PowerManager.THERMAL_STATUS_EMERGENCY -> "shutdown"
      status >= PowerManager.THERMAL_STATUS_CRITICAL -> "critical"
      status >= PowerManager.THERMAL_STATUS_SEVERE -> "serious"
      status >= PowerManager.THERMAL_STATUS_LIGHT -> "fair"
      else -> "nominal"
    }
  }

  // ---- pictures

  // 'bundled:<id>' (this package's assets), a file:// URI or an absolute path, decoded upright and
  // at most 1920 on its long side
  fun readPicture(ref: String): Bitmap {
    val context = context ?: throw BackdropException("ERR_BACKDROP_UNSUPPORTED", "Not ready")
    if (ref.startsWith("bundled:")) {
      val id = ref.removePrefix("bundled:")
      if (id !in BUNDLED) throw BackdropException("ERR_BACKDROP_PICTURE", "No such picture")
      return decode({ context.assets.open("$ASSETS/backgrounds/$id.webp") }, 1920, 0)
        ?: throw BackdropException("ERR_BACKDROP_PICTURE", "Couldn’t read that picture")
    }
    val file = fileOf(ref)
    return decode({ file.inputStream() }, 1920, orientationOf(file))
      ?: throw BackdropException("ERR_BACKDROP_PICTURE", "Couldn’t read that picture")
  }

  // A person's own still made fit for a background: upright, scaled to fit longest x shortest (its
  // own shape kept), written as a JPEG with no metadata at all (Bitmap.compress writes none)
  fun preparePicture(source: String, target: String, longest: Int, shortest: Int): Map<String, Any> {
    val from = fileOf(source)
    val to = fileOf(target)
    val image = decode({ from.inputStream() }, maxOf(longest, shortest) * 2, orientationOf(from))
      ?: throw BackdropException("ERR_BACKDROP_PICTURE", "Couldn’t read that picture")
    val landscape = image.width >= image.height
    val long = if (landscape) image.width else image.height
    val short = if (landscape) image.height else image.width
    val fit = minOf(1.0, minOf(longest.toDouble() / long, shortest.toDouble() / short))
    val width = maxOf(1, Math.round(image.width * fit).toInt())
    val height = maxOf(1, Math.round(image.height * fit).toInt())
    val scaled = if (width == image.width && height == image.height) image else Bitmap.createScaledBitmap(image, width, height, true)
    to.parentFile?.mkdirs()
    FileOutputStream(to).use { out ->
      if (!scaled.compress(Bitmap.CompressFormat.JPEG, 88, out)) {
        throw BackdropException("ERR_BACKDROP_PICTURE", "Couldn’t write that picture")
      }
    }
    return mapOf("uri" to "file://" + to.absolutePath, "width" to width, "height" to height)
  }

  private fun fileOf(ref: String): File {
    val path = when {
      ref.startsWith("file://") -> android.net.Uri.parse(ref).path
      ref.startsWith("/") -> ref
      else -> null
    } ?: throw BackdropException("ERR_BACKDROP_PICTURE", "A picture must be a file on this device")
    return File(path)
  }

  private fun orientationOf(file: File): Int = try {
    when (ExifInterface(file.absolutePath).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)) {
      ExifInterface.ORIENTATION_ROTATE_90 -> 90
      ExifInterface.ORIENTATION_ROTATE_180 -> 180
      ExifInterface.ORIENTATION_ROTATE_270 -> 270
      else -> 0
    }
  } catch (_: Exception) {
    0
  }

  private fun decode(open: () -> InputStream, longest: Int, degrees: Int): Bitmap? {
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    open().use { BitmapFactory.decodeStream(it, null, bounds) }
    if (bounds.outWidth <= 0 || bounds.outHeight <= 0) return null
    var sample = 1
    while (maxOf(bounds.outWidth, bounds.outHeight) / (sample * 2) >= longest) sample *= 2
    val options = BitmapFactory.Options().apply {
      inSampleSize = sample
      inPreferredConfig = Bitmap.Config.ARGB_8888
    }
    var image = open().use { BitmapFactory.decodeStream(it, null, options) } ?: return null
    if (degrees != 0) {
      val turn = Matrix().apply { postRotate(degrees.toFloat()) }
      image = Bitmap.createBitmap(image, 0, 0, image.width, image.height, turn, true)
    }
    val long = maxOf(image.width, image.height)
    if (long > longest) {
      val fit = longest.toDouble() / long
      image = Bitmap.createScaledBitmap(
        image, maxOf(1, (image.width * fit).toInt()), maxOf(1, (image.height * fit).toInt()), true
      )
    }
    return image
  }
}
