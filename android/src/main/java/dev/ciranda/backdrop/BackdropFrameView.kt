// A self view of processed frames: what the effect sends is what the person sees. A host shows this
// view over (or in place of) its camera preview while an effect is on, and hands it each frame
// BackdropEffect.process drew. Mirrored for a front camera, as CameraX's PreviewView is.
package dev.ciranda.backdrop

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Paint
import android.graphics.PorterDuff
import android.graphics.RectF
import android.view.TextureView
import java.util.concurrent.atomic.AtomicBoolean

class BackdropFrameView(context: Context) : TextureView(context) {
  @Volatile var mirrored = false
  @Volatile var fit = "cover" // or "contain"
  private val paint = Paint(Paint.FILTER_BITMAP_FLAG)
  private val drawing = AtomicBoolean(false)
  private var bitmap: Bitmap? = null

  init {
    isOpaque = false
  }

  // From the camera thread: the frame (I420 at frame[offset…], width x height) is turned into a
  // picture here and drawn on the main thread. A frame that comes while the last one is still being
  // drawn is skipped (the self view never queues behind the camera)
  fun show(frame: ByteArray, offset: Int, width: Int, height: Int) {
    if (!isAttachedToWindow || !drawing.compareAndSet(false, true)) return
    val target = bitmap?.takeIf { it.width == width && it.height == height && !it.isRecycled }
      ?: Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888).also { bitmap = it }
    if (!BackdropEffect.toBitmap(frame, offset, width, height, target)) {
      drawing.set(false)
      return
    }
    post {
      try {
        draw(target)
      } finally {
        drawing.set(false)
      }
    }
  }

  // Nothing shown (the effect stopped, the camera closed)
  fun clear() {
    post {
      if (!isAvailable) return@post
      val canvas = lockCanvas() ?: return@post
      canvas.drawColor(0, PorterDuff.Mode.CLEAR)
      unlockCanvasAndPost(canvas)
    }
  }

  private fun draw(picture: Bitmap) {
    if (!isAvailable || picture.isRecycled) return
    val canvas = lockCanvas() ?: return
    try {
      canvas.drawColor(0, PorterDuff.Mode.CLEAR)
      val w = width.toFloat()
      val h = height.toFloat()
      val scale = if (fit == "contain") minOf(w / picture.width, h / picture.height) else maxOf(w / picture.width, h / picture.height)
      val dw = picture.width * scale
      val dh = picture.height * scale
      val left = (w - dw) / 2
      val top = (h - dh) / 2
      if (mirrored) {
        canvas.save()
        canvas.scale(-1f, 1f, w / 2, h / 2)
      }
      canvas.drawBitmap(picture, null, RectF(left, top, left + dw, top + dh), paint)
      if (mirrored) canvas.restore()
    } finally {
      unlockCanvasAndPost(canvas)
    }
  }
}
