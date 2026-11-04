// The engine on Android: LiteRT (TensorFlow Lite, Apache-2.0, the standalone Maven build: no Play
// services) runs the bundled MediaPipe Selfie Segmentation model on the frame, and this file draws
// the blur or the picture behind the person straight into the host's I420 frame. Plain C, no STL.
//
// LiteRT is reached through its C API (headers/tflite/c/c_api.h in the AAR), resolved with dlsym
// from the libtensorflowlite_jni.so the AAR ships and Java loads first, so this library never links
// against it at build time (the APK carries one copy, LiteRT's own). The model needs one custom
// operator, MediaPipe's Convolution2DTransposeBias: it is registered here (tcb_prepare, tcb_invoke,
// the semantics of MediaPipe's transpose_conv_bias.cc, Apache-2.0), and LiteRT's XNNPACK delegate,
// which knows that operator, runs it itself where it can.
//
// Nothing here opens a file, a socket or anything but memory: the model comes in as bytes from the
// app's assets, the frame as a Java byte array, and only pixels go back.
#include <android/bitmap.h>
#include <dlfcn.h>
#include <jni.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "tflite/c/c_api.h"
#include "tflite/c/c_api_experimental.h"
#include "tflite/c/builtin_op_data.h"
#include "tflite/c/common.h"

// ---- LiteRT's C API, resolved at run time

static struct {
  int loaded;
  TfLiteModel *(*ModelCreate)(const void *, size_t);
  void (*ModelDelete)(TfLiteModel *);
  TfLiteInterpreterOptions *(*OptionsCreate)(void);
  void (*OptionsDelete)(TfLiteInterpreterOptions *);
  void (*OptionsSetNumThreads)(TfLiteInterpreterOptions *, int32_t);
  void (*OptionsAddCustomOp)(TfLiteInterpreterOptions *, const char *, const TfLiteRegistration *, int32_t, int32_t);
  TfLiteInterpreter *(*InterpreterCreate)(const TfLiteModel *, const TfLiteInterpreterOptions *);
  void (*InterpreterDelete)(TfLiteInterpreter *);
  TfLiteStatus (*AllocateTensors)(TfLiteInterpreter *);
  TfLiteStatus (*Invoke)(TfLiteInterpreter *);
  TfLiteTensor *(*GetInputTensor)(const TfLiteInterpreter *, int32_t);
  const TfLiteTensor *(*GetOutputTensor)(const TfLiteInterpreter *, int32_t);
  TfLiteType (*TensorType)(const TfLiteTensor *);
  int32_t (*TensorNumDims)(const TfLiteTensor *);
  int32_t (*TensorDim)(const TfLiteTensor *, int32_t);
  void *(*TensorData)(const TfLiteTensor *);
  TfLiteIntArray *(*IntArrayCreate)(int);
  // XNNPACK, LiteRT's CPU delegate (in the same library): optional, used where it is there
  void *(*XnnCreate)(const void *);
  void (*XnnDelete)(void *);
  void (*OptionsAddDelegate)(TfLiteInterpreterOptions *, void *);
} lite;

char last_error[256] = ""; // also read by test/android/bench.c

static void fail(const char *what) {
  snprintf(last_error, sizeof(last_error), "%s", what);
}

#define RESOLVE(field, name) \
  if (!(lite.field = dlsym(lib, name))) { \
    fail("LiteRT has no " name); \
    return 0; \
  }

static int load_api(void) {
  if (lite.loaded) return 1;
  void *lib = dlopen("libtensorflowlite_jni.so", RTLD_NOW | RTLD_NOLOAD);
  if (!lib) lib = dlopen("libtensorflowlite_jni.so", RTLD_NOW);
  if (!lib) {
    fail("LiteRT's library isn't loaded");
    return 0;
  }
  RESOLVE(ModelCreate, "TfLiteModelCreate")
  RESOLVE(ModelDelete, "TfLiteModelDelete")
  RESOLVE(OptionsCreate, "TfLiteInterpreterOptionsCreate")
  RESOLVE(OptionsDelete, "TfLiteInterpreterOptionsDelete")
  RESOLVE(OptionsSetNumThreads, "TfLiteInterpreterOptionsSetNumThreads")
  RESOLVE(OptionsAddCustomOp, "TfLiteInterpreterOptionsAddCustomOp")
  RESOLVE(InterpreterCreate, "TfLiteInterpreterCreate")
  RESOLVE(InterpreterDelete, "TfLiteInterpreterDelete")
  RESOLVE(AllocateTensors, "TfLiteInterpreterAllocateTensors")
  RESOLVE(Invoke, "TfLiteInterpreterInvoke")
  RESOLVE(GetInputTensor, "TfLiteInterpreterGetInputTensor")
  RESOLVE(GetOutputTensor, "TfLiteInterpreterGetOutputTensor")
  RESOLVE(TensorType, "TfLiteTensorType")
  RESOLVE(TensorNumDims, "TfLiteTensorNumDims")
  RESOLVE(TensorDim, "TfLiteTensorDim")
  RESOLVE(TensorData, "TfLiteTensorData")
  RESOLVE(IntArrayCreate, "TfLiteIntArrayCreate")
  lite.XnnCreate = dlsym(lib, "TfLiteXNNPackDelegateCreate");
  lite.XnnDelete = dlsym(lib, "TfLiteXNNPackDelegateDelete");
  lite.OptionsAddDelegate = dlsym(lib, "TfLiteInterpreterOptionsAddDelegate");
  lite.loaded = 1;
  return 1;
}

// ---- MediaPipe's Convolution2DTransposeBias (a transposed convolution, then a bias)

static int tcb_calls = 0; // how often LiteRT ran our kernel (0: XNNPACK ran the operator)

typedef struct {
  int32_t padding; // TfLitePadding: 1 same, 2 valid
  int32_t stride_w;
  int32_t stride_h;
} tcb_params;

static int tcb_read(const TfLiteNode *node, tcb_params *out) {
  if (!node->custom_initial_data || node->custom_initial_data_size < (int) sizeof(tcb_params)) return 0;
  memcpy(out, node->custom_initial_data, sizeof(tcb_params));
  return out->stride_w >= 1 && out->stride_w <= 8 && out->stride_h >= 1 && out->stride_h <= 8 &&
         (out->padding == kTfLitePaddingSame || out->padding == kTfLitePaddingValid);
}

static int pad_total(int padding, int in, int kernel, int stride) {
  if (padding != kTfLitePaddingSame) return 0;
  int pad = kernel - (in - 1) % stride - 1;
  return pad > 0 ? pad : 0;
}

static TfLiteStatus tcb_prepare(TfLiteContext *ctx, TfLiteNode *node) {
  if (node->inputs->size != 3 || node->outputs->size != 1) return kTfLiteError;
  const TfLiteTensor *input = &ctx->tensors[node->inputs->data[0]];
  const TfLiteTensor *weights = &ctx->tensors[node->inputs->data[1]];
  const TfLiteTensor *bias = &ctx->tensors[node->inputs->data[2]];
  TfLiteTensor *output = &ctx->tensors[node->outputs->data[0]];
  tcb_params p;
  if (!tcb_read(node, &p)) return kTfLiteError;
  if (input->type != kTfLiteFloat32 || weights->type != kTfLiteFloat32 || bias->type != kTfLiteFloat32) return kTfLiteError;
  if (input->dims->size != 4 || weights->dims->size != 4 || bias->dims->size != 1) return kTfLiteError;
  if (input->dims->data[3] != weights->dims->data[3] || weights->dims->data[0] != bias->dims->data[0]) return kTfLiteError;
  int in_h = input->dims->data[1], in_w = input->dims->data[2];
  int k_h = weights->dims->data[1], k_w = weights->dims->data[2];
  TfLiteIntArray *shape = lite.IntArrayCreate(4);
  if (!shape) return kTfLiteError;
  shape->data[0] = input->dims->data[0];
  shape->data[1] = p.stride_h * (in_h - 1) + k_h - pad_total(p.padding, in_h, k_h, p.stride_h);
  shape->data[2] = p.stride_w * (in_w - 1) + k_w - pad_total(p.padding, in_w, k_w, p.stride_w);
  shape->data[3] = weights->dims->data[0];
  return ctx->ResizeTensor(ctx, output, shape);
}

static TfLiteStatus tcb_invoke(TfLiteContext *ctx, TfLiteNode *node) {
  tcb_calls++;
  const TfLiteTensor *input = &ctx->tensors[node->inputs->data[0]];
  const TfLiteTensor *weights = &ctx->tensors[node->inputs->data[1]];
  const TfLiteTensor *bias = &ctx->tensors[node->inputs->data[2]];
  TfLiteTensor *output = &ctx->tensors[node->outputs->data[0]];
  tcb_params p;
  if (!tcb_read(node, &p)) return kTfLiteError;
  const float *in = input->data.f, *w = weights->data.f, *b = bias->data.f;
  float *out = output->data.f;
  if (!in || !w || !b || !out) return kTfLiteError;
  int n = input->dims->data[0], in_h = input->dims->data[1], in_w = input->dims->data[2], in_c = input->dims->data[3];
  int k_h = weights->dims->data[1], k_w = weights->dims->data[2], out_c = weights->dims->data[0];
  int out_h = output->dims->data[1], out_w = output->dims->data[2];
  int pad_h = pad_total(p.padding, in_h, k_h, p.stride_h) / 2;
  int pad_w = pad_total(p.padding, in_w, k_w, p.stride_w) / 2;
  for (int batch = 0; batch < n; batch++) {
    float *o = out + (size_t) batch * out_h * out_w * out_c;
    for (int i = 0; i < out_h * out_w; i++) memcpy(o + (size_t) i * out_c, b, sizeof(float) * out_c);
    for (int iy = 0; iy < in_h; iy++) {
      for (int ix = 0; ix < in_w; ix++) {
        const float *pixel = in + (((size_t) batch * in_h + iy) * in_w + ix) * in_c;
        int oy0 = iy * p.stride_h - pad_h, ox0 = ix * p.stride_w - pad_w;
        for (int fy = 0; fy < k_h; fy++) {
          int oy = oy0 + fy;
          if (oy < 0 || oy >= out_h) continue;
          for (int fx = 0; fx < k_w; fx++) {
            int ox = ox0 + fx;
            if (ox < 0 || ox >= out_w) continue;
            float *target = o + ((size_t) oy * out_w + ox) * out_c;
            for (int oc = 0; oc < out_c; oc++) {
              const float *filter = w + (((size_t) oc * k_h + fy) * k_w + fx) * in_c;
              float sum = 0;
              for (int ic = 0; ic < in_c; ic++) sum += pixel[ic] * filter[ic];
              target[oc] += sum;
            }
          }
        }
      }
    }
  }
  return kTfLiteOk;
}

int bd_tcb_calls(void) { return tcb_calls; }

static TfLiteRegistration tcb_registration = {
  .init = NULL,
  .free = NULL,
  .prepare = tcb_prepare,
  .invoke = tcb_invoke,
};

// ---- the engine

typedef struct {
  void *model_bytes;
  void *xnnpack;
  TfLiteModel *model;
  TfLiteInterpreterOptions *options;
  TfLiteInterpreter *interpreter;
  TfLiteTensor *input;
  const TfLiteTensor *output;
  int mw, mh; // the model's input (and mask) width and height
  float *mask; // the smoothed mask, mw x mh, 0 background … 1 person
  int has_mask;
  uint8_t *frame;
  size_t frame_cap;
  float *small; // the blur's planes: Y, U, V and the weight, each sw x sh, and a row of scratch
  size_t small_cap;
  // the picture behind, as ARGB, and made into I420 at a frame's size once
  uint32_t *picture;
  int pw, ph;
  uint8_t *behind;
  int bw, bh;
} engine;

static inline float clampf(float v, float lo, float hi) { return v < lo ? lo : v > hi ? hi : v; }
static inline uint8_t byte_of(float v) { return (uint8_t) clampf(v + 0.5f, 0, 255); }

// The mask at a point of the frame (in its pixel space), bilinear
static inline float mask_at(const engine *e, float x, float y, int w, int h) {
  float fx = (x + 0.5f) * e->mw / w - 0.5f, fy = (y + 0.5f) * e->mh / h - 0.5f;
  fx = clampf(fx, 0, e->mw - 1);
  fy = clampf(fy, 0, e->mh - 1);
  int x0 = (int) fx, y0 = (int) fy;
  int x1 = x0 + 1 < e->mw ? x0 + 1 : x0, y1 = y0 + 1 < e->mh ? y0 + 1 : y0;
  float tx = fx - x0, ty = fy - y0;
  const float *m = e->mask;
  float top = m[y0 * e->mw + x0] + (m[y0 * e->mw + x1] - m[y0 * e->mw + x0]) * tx;
  float bottom = m[y1 * e->mw + x0] + (m[y1 * e->mw + x1] - m[y1 * e->mw + x0]) * tx;
  return top + (bottom - top) * ty;
}

// The mask's edge made firm and narrow (a smoothstep from 0.3 to 0.7)
static inline float alpha_of(float m) {
  float t = clampf((m - 0.3f) / 0.4f, 0, 1);
  return t * t * (3 - 2 * t);
}

// Segments one I420 frame (w x h, Y then U then V) into e->mask
static int segment(engine *e, const uint8_t *frame, int w, int h) {
  float *in = (float *) lite.TensorData(e->input);
  if (!in) return fail("No input tensor"), 0;
  const uint8_t *Y = frame, *U = frame + w * h, *V = U + (w / 2) * (h / 2);
  int cw = w / 2;
  for (int oy = 0; oy < e->mh; oy++) {
    int sy = (int) ((oy + 0.5f) * h / e->mh);
    if (sy >= h) sy = h - 1;
    for (int ox = 0; ox < e->mw; ox++) {
      int sx = (int) ((ox + 0.5f) * w / e->mw);
      if (sx >= w) sx = w - 1;
      float y = Y[sy * w + sx];
      float u = U[(sy / 2) * cw + sx / 2] - 128.0f;
      float v = V[(sy / 2) * cw + sx / 2] - 128.0f;
      float *px = in + ((size_t) oy * e->mw + ox) * 3;
      // full-range BT.601 (JFIF), as Android's YUV_420_888 from a camera is
      px[0] = clampf(y + 1.402f * v, 0, 255) / 255.0f;
      px[1] = clampf(y - 0.344136f * u - 0.714136f * v, 0, 255) / 255.0f;
      px[2] = clampf(y + 1.772f * u, 0, 255) / 255.0f;
    }
  }
  if (lite.Invoke(e->interpreter) != kTfLiteOk) return fail("The model didn't run"), 0;
  const float *out = (const float *) lite.TensorData(e->output);
  if (!out) return fail("No output tensor"), 0;
  int count = e->mw * e->mh;
  if (!e->has_mask) {
    for (int i = 0; i < count; i++) e->mask[i] = clampf(out[i], 0, 1);
    e->has_mask = 1;
  } else {
    // over time: follows a change at once, holds where little changed (no flicker, no ghost)
    for (int i = 0; i < count; i++) {
      float now = clampf(out[i], 0, 1), was = e->mask[i];
      float a = 0.35f + 0.65f * clampf(fabsf(now - was) * 3, 0, 1);
      e->mask[i] = was + a * (now - was);
    }
  }
  return 1;
}

// A box blur of `plane` (sw x sh) in place, radius r, edges clamped; `row` holds max(sw, sh) floats
static void box(float *plane, int sw, int sh, int r, float *row) {
  float scale = 1.0f / (2 * r + 1);
  for (int y = 0; y < sh; y++) {
    float *p = plane + (size_t) y * sw;
    float sum = 0;
    for (int i = -r; i <= r; i++) sum += p[i < 0 ? 0 : i >= sw ? sw - 1 : i];
    for (int x = 0; x < sw; x++) {
      row[x] = sum * scale;
      int out = x - r, in = x + r + 1;
      sum += p[in >= sw ? sw - 1 : in] - p[out < 0 ? 0 : out];
    }
    memcpy(p, row, sizeof(float) * sw);
  }
  for (int x = 0; x < sw; x++) {
    float sum = 0;
    for (int i = -r; i <= r; i++) sum += plane[(size_t) (i < 0 ? 0 : i >= sh ? sh - 1 : i) * sw + x];
    for (int y = 0; y < sh; y++) {
      row[y] = sum * scale;
      int out = y - r, in = y + r + 1;
      sum += plane[(size_t) (in >= sh ? sh - 1 : in) * sw + x] - plane[(size_t) (out < 0 ? 0 : out) * sw + x];
    }
    for (int y = 0; y < sh; y++) plane[(size_t) y * sw + x] = row[y];
  }
}

static inline float sample(const float *plane, int sw, int sh, float fx, float fy) {
  fx = clampf(fx, 0, sw - 1);
  fy = clampf(fy, 0, sh - 1);
  int x0 = (int) fx, y0 = (int) fy;
  int x1 = x0 + 1 < sw ? x0 + 1 : x0, y1 = y0 + 1 < sh ? y0 + 1 : y0;
  float tx = fx - x0, ty = fy - y0;
  float top = plane[y0 * sw + x0] + (plane[y0 * sw + x1] - plane[y0 * sw + x0]) * tx;
  float bottom = plane[y1 * sw + x0] + (plane[y1 * sw + x1] - plane[y1 * sw + x0]) * tx;
  return top + (bottom - top) * ty;
}

// The room blurred with the person left out (a normalized convolution: the frame times (1 - mask)
// and (1 - mask) itself, made small, blurred, then divided), drawn behind the person
static int blur_behind(engine *e, uint8_t *frame, int w, int h, int strong, int rough) {
  int f = rough ? 8 : 4;
  int sw = (w + f - 1) / f, sh = (h + f - 1) / f;
  size_t need = (size_t) sw * sh * 4 + (size_t) (sw > sh ? sw : sh);
  if (e->small_cap < need) {
    float *grown = realloc(e->small, need * sizeof(float));
    if (!grown) return fail("Out of memory"), 0;
    e->small = grown;
    e->small_cap = need;
  }
  float *sy = e->small, *su = sy + sw * sh, *sv = su + sw * sh, *sweight = sv + sw * sh, *row = sweight + sw * sh;
  uint8_t *Y = frame, *U = frame + w * h, *V = U + (w / 2) * (h / 2);
  int cw = w / 2, ch = h / 2, half = f / 2;
  for (int by = 0; by < sh; by++) {
    for (int bx = 0; bx < sw; bx++) {
      int x0 = bx * f, y0 = by * f;
      int x1 = x0 + f < w ? x0 + f : w, y1 = y0 + f < h ? y0 + f : h;
      float sum = 0;
      for (int y = y0; y < y1; y++)
        for (int x = x0; x < x1; x++) sum += Y[y * w + x];
      float avg = sum / ((x1 - x0) * (y1 - y0));
      float room = 1 - alpha_of(mask_at(e, (x0 + x1) * 0.5f - 0.5f, (y0 + y1) * 0.5f - 0.5f, w, h));
      float usum = 0, vsum = 0;
      int cx0 = x0 / 2, cy0 = y0 / 2;
      int cx1 = cx0 + half < cw ? cx0 + half : cw, cy1 = cy0 + half < ch ? cy0 + half : ch;
      for (int y = cy0; y < cy1; y++)
        for (int x = cx0; x < cx1; x++) {
          usum += U[y * cw + x];
          vsum += V[y * cw + x];
        }
      int cells = (cx1 - cx0) * (cy1 - cy0);
      size_t i = (size_t) by * sw + bx;
      sweight[i] = room;
      sy[i] = avg * room;
      su[i] = (cells ? usum / cells : 128) * room;
      sv[i] = (cells ? vsum / cells : 128) * room;
    }
  }
  // light: about σ 4 px of a 360-wide frame, strong: about 14 (three box passes ≈ a gaussian)
  float scale = w / 360.0f;
  int r = (int) roundf((strong ? 3.0f : 1.0f) * scale * 4 / f);
  if (r < 1) r = 1;
  int passes = rough ? 2 : 3;
  for (int p = 0; p < passes; p++) {
    box(sy, sw, sh, r, row);
    box(su, sw, sh, r, row);
    box(sv, sw, sh, r, row);
    box(sweight, sw, sh, r, row);
  }
  for (int i = 0; i < sw * sh; i++) {
    float weight = sweight[i] > 0.02f ? sweight[i] : 0.02f;
    sy[i] /= weight;
    su[i] /= weight;
    sv[i] /= weight;
  }
  for (int y = 0; y < h; y++) {
    float fy = (y + 0.5f) / f - 0.5f;
    for (int x = 0; x < w; x++) {
      float a = alpha_of(mask_at(e, x, y, w, h));
      if (a >= 0.999f) continue;
      float bg = sample(sy, sw, sh, (x + 0.5f) / f - 0.5f, fy);
      Y[y * w + x] = byte_of(a * Y[y * w + x] + (1 - a) * bg);
    }
  }
  for (int y = 0; y < ch; y++) {
    float fy = (y + 0.5f) / half - 0.5f;
    for (int x = 0; x < cw; x++) {
      float a = alpha_of(mask_at(e, 2 * x + 0.5f, 2 * y + 0.5f, w, h));
      if (a >= 0.999f) continue;
      float fx = (x + 0.5f) / half - 0.5f;
      U[y * cw + x] = byte_of(a * U[y * cw + x] + (1 - a) * sample(su, sw, sh, fx, fy));
      V[y * cw + x] = byte_of(a * V[y * cw + x] + (1 - a) * sample(sv, sw, sh, fx, fy));
    }
  }
  return 1;
}

// The picture cover-fitted to w x h, as I420 (full-range BT.601), made once per size and picture
static int make_behind(engine *e, int w, int h) {
  if (e->behind && e->bw == w && e->bh == h) return 1;
  if (!e->picture) return fail("No picture"), 0;
  uint8_t *made = realloc(e->behind, (size_t) w * h * 3 / 2);
  if (!made) return fail("Out of memory"), 0;
  e->behind = made;
  e->bw = w;
  e->bh = h;
  float fit = fmaxf((float) w / e->pw, (float) h / e->ph);
  float ox = (e->pw * fit - w) / 2, oy = (e->ph * fit - h) / 2;
  int cw = w / 2;
  uint8_t *Y = made, *U = made + w * h, *V = U + (w / 2) * (h / 2);
  for (int y = 0; y < h; y++) {
    for (int x = 0; x < w; x++) {
      int px = (int) ((x + 0.5f + ox) / fit), py = (int) ((y + 0.5f + oy) / fit);
      if (px >= e->pw) px = e->pw - 1;
      if (py >= e->ph) py = e->ph - 1;
      uint32_t c = e->picture[(size_t) py * e->pw + px];
      float r = (c >> 16) & 255, g = (c >> 8) & 255, b = c & 255;
      Y[y * w + x] = byte_of(0.299f * r + 0.587f * g + 0.114f * b);
      if ((x & 1) == 0 && (y & 1) == 0) {
        U[(y / 2) * cw + x / 2] = byte_of(-0.168736f * r - 0.331264f * g + 0.5f * b + 128);
        V[(y / 2) * cw + x / 2] = byte_of(0.5f * r - 0.418688f * g - 0.081312f * b + 128);
      }
    }
  }
  return 1;
}

static int picture_behind(engine *e, uint8_t *frame, int w, int h) {
  if (!make_behind(e, w, h)) return 0;
  uint8_t *Y = frame, *U = frame + w * h, *V = U + (w / 2) * (h / 2);
  const uint8_t *BY = e->behind, *BU = e->behind + w * h, *BV = BU + (w / 2) * (h / 2);
  int cw = w / 2, ch = h / 2;
  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++) {
      float a = alpha_of(mask_at(e, x, y, w, h));
      int i = y * w + x;
      Y[i] = byte_of(a * Y[i] + (1 - a) * BY[i]);
    }
  for (int y = 0; y < ch; y++)
    for (int x = 0; x < cw; x++) {
      float a = alpha_of(mask_at(e, 2 * x + 0.5f, 2 * y + 0.5f, w, h));
      int i = y * cw + x;
      U[i] = byte_of(a * U[i] + (1 - a) * BU[i]);
      V[i] = byte_of(a * V[i] + (1 - a) * BV[i]);
    }
  return 1;
}

static void destroy(engine *e) {
  if (!e) return;
  if (e->interpreter) lite.InterpreterDelete(e->interpreter);
  if (e->options) lite.OptionsDelete(e->options);
  if (e->xnnpack && lite.XnnDelete) lite.XnnDelete(e->xnnpack);
  if (e->model) lite.ModelDelete(e->model);
  free(e->model_bytes);
  free(e->mask);
  free(e->frame);
  free(e->small);
  free(e->picture);
  free(e->behind);
  free(e);
}

// ---- the engine's calls (the JNI functions below are thin wrappers; test/android runs these)

// xnnpack: hand the graph to LiteRT's XNNPACK delegate (its default options: NULL), which runs
// what it supports, MediaPipe's operator included where its options say so; the rest stays on
// LiteRT's built-in kernels and tcb_invoke
engine *bd_create(const void *model, size_t size, int threads, int xnnpack) {
  if (!load_api()) return NULL;
  engine *e = calloc(1, sizeof(engine));
  if (!e) return fail("Out of memory"), NULL;
  e->model_bytes = malloc(size);
  if (!e->model_bytes) return destroy(e), fail("Out of memory"), NULL;
  memcpy(e->model_bytes, model, size);
  e->model = lite.ModelCreate(e->model_bytes, size);
  if (!e->model) return destroy(e), fail("The model couldn't be read"), NULL;
  e->options = lite.OptionsCreate();
  lite.OptionsSetNumThreads(e->options, threads > 0 ? threads : 2);
  lite.OptionsAddCustomOp(e->options, "Convolution2DTransposeBias", &tcb_registration, 1, 1);
  if (xnnpack && lite.XnnCreate && lite.OptionsAddDelegate && (e->xnnpack = lite.XnnCreate(NULL))) {
    lite.OptionsAddDelegate(e->options, e->xnnpack);
  }
  e->interpreter = lite.InterpreterCreate(e->model, e->options);
  if (!e->interpreter) return destroy(e), fail("The model couldn't be loaded"), NULL;
  if (lite.AllocateTensors(e->interpreter) != kTfLiteOk) return destroy(e), fail("The model's tensors couldn't be allocated"), NULL;
  e->input = lite.GetInputTensor(e->interpreter, 0);
  e->output = lite.GetOutputTensor(e->interpreter, 0);
  if (!e->input || !e->output || lite.TensorType(e->input) != kTfLiteFloat32 || lite.TensorType(e->output) != kTfLiteFloat32 ||
      lite.TensorNumDims(e->input) != 4 || lite.TensorDim(e->input, 3) != 3 || lite.TensorNumDims(e->output) != 4 ||
      lite.TensorDim(e->output, 3) != 1 || lite.TensorDim(e->output, 1) != lite.TensorDim(e->input, 1) ||
      lite.TensorDim(e->output, 2) != lite.TensorDim(e->input, 2)) {
    return destroy(e), fail("The model isn't the one this engine reads"), NULL;
  }
  e->mh = lite.TensorDim(e->input, 1);
  e->mw = lite.TensorDim(e->input, 2);
  e->mask = calloc((size_t) e->mw * e->mh, sizeof(float));
  if (!e->mask) return destroy(e), fail("Out of memory"), NULL;
  return e;
}

int bd_set_picture(engine *e, const uint32_t *argb, int w, int h) {
  free(e->picture);
  e->picture = NULL;
  free(e->behind);
  e->behind = NULL;
  e->bw = e->bh = 0;
  if (!argb) return 0;
  if (w < 1 || h < 1) return fail("Bad picture"), -1;
  e->picture = malloc((size_t) w * h * sizeof(uint32_t));
  if (!e->picture) return fail("Out of memory"), -1;
  memcpy(e->picture, argb, (size_t) w * h * sizeof(uint32_t));
  e->pw = w;
  e->ph = h;
  return 0;
}

int bd_process(engine *e, uint8_t *frame, int w, int h, int mode, int level, int segment_now) {
  if ((segment_now || !e->has_mask) && !segment(e, frame, w, h)) return -1;
  int ok = mode == 3 ? picture_behind(e, frame, w, h) : blur_behind(e, frame, w, h, mode == 2, level >= 2);
  return ok ? 0 : -1;
}

// ---- JNI: dev.ciranda.backdrop.BackdropNative

JNIEXPORT jlong JNICALL
Java_dev_ciranda_backdrop_BackdropNative_create(JNIEnv *env, jclass cls, jbyteArray model, jint threads, jboolean xnnpack) {
  (void) cls;
  jsize size = (*env)->GetArrayLength(env, model);
  jbyte *bytes = (*env)->GetByteArrayElements(env, model, NULL);
  if (!bytes) return 0;
  engine *e = bd_create(bytes, (size_t) size, threads, xnnpack);
  (*env)->ReleaseByteArrayElements(env, model, bytes, JNI_ABORT);
  return (jlong) (intptr_t) e;
}

JNIEXPORT void JNICALL
Java_dev_ciranda_backdrop_BackdropNative_destroy(JNIEnv *env, jclass cls, jlong handle) {
  (void) env;
  (void) cls;
  destroy((engine *) (intptr_t) handle);
}

JNIEXPORT jstring JNICALL
Java_dev_ciranda_backdrop_BackdropNative_lastError(JNIEnv *env, jclass cls) {
  (void) cls;
  return (*env)->NewStringUTF(env, last_error);
}

JNIEXPORT jint JNICALL
Java_dev_ciranda_backdrop_BackdropNative_customCalls(JNIEnv *env, jclass cls) {
  (void) env;
  (void) cls;
  return tcb_calls;
}

// A new pick or a new camera: the mask starts over (no ghost of the last scene)
JNIEXPORT void JNICALL
Java_dev_ciranda_backdrop_BackdropNative_reset(JNIEnv *env, jclass cls, jlong handle) {
  (void) env;
  (void) cls;
  engine *e = (engine *) (intptr_t) handle;
  if (e) e->has_mask = 0;
}

// The picture to draw behind, as ARGB ints (Bitmap.getPixels), or null for none
JNIEXPORT jint JNICALL
Java_dev_ciranda_backdrop_BackdropNative_setPicture(JNIEnv *env, jclass cls, jlong handle, jintArray argb, jint w, jint h) {
  (void) cls;
  engine *e = (engine *) (intptr_t) handle;
  if (!e) return -1;
  if (!argb) return bd_set_picture(e, NULL, 0, 0);
  if (w < 1 || h < 1 || (*env)->GetArrayLength(env, argb) < (jsize) w * h) return fail("Bad picture"), -1;
  jint *pixels = (*env)->GetIntArrayElements(env, argb, NULL);
  if (!pixels) return -1;
  int result = bd_set_picture(e, (const uint32_t *) pixels, w, h);
  (*env)->ReleaseIntArrayElements(env, argb, pixels, JNI_ABORT);
  return result;
}

// Draws the effect into the I420 frame at frame[offset…] (w x h, even sides) in place.
// mode: 1 light blur, 2 strong blur, 3 picture. level: 0-3 (2+: rougher blur). segment: run the
// model on this frame (else the last mask is used). Returns 0, or -1 (nothing usable: the host must
// not send this frame; lastError says why)
JNIEXPORT jint JNICALL
Java_dev_ciranda_backdrop_BackdropNative_process(JNIEnv *env, jclass cls, jlong handle, jbyteArray buffer, jint offset, jint w,
                                                 jint h, jint mode, jint level, jboolean segment_now) {
  (void) cls;
  engine *e = (engine *) (intptr_t) handle;
  if (!e || w < 16 || h < 16 || (w & 1) || (h & 1) || mode < 1 || mode > 3) return fail("Bad frame"), -1;
  size_t size = (size_t) w * h * 3 / 2;
  if (offset < 0 || (*env)->GetArrayLength(env, buffer) < offset + (jsize) size) return fail("Short frame"), -1;
  if (e->frame_cap < size) {
    uint8_t *grown = realloc(e->frame, size);
    if (!grown) return fail("Out of memory"), -1;
    e->frame = grown;
    e->frame_cap = size;
  }
  (*env)->GetByteArrayRegion(env, buffer, offset, (jsize) size, (jbyte *) e->frame);
  if (bd_process(e, e->frame, w, h, mode, level, segment_now) != 0) return -1;
  (*env)->SetByteArrayRegion(env, buffer, offset, (jsize) size, (const jbyte *) e->frame);
  return 0;
}

// An I420 frame drawn into an RGBA_8888 bitmap of the same size (a self view of what is sent)
JNIEXPORT jint JNICALL
Java_dev_ciranda_backdrop_BackdropNative_toBitmap(JNIEnv *env, jclass cls, jbyteArray buffer, jint offset, jint w, jint h,
                                                  jobject bitmap) {
  (void) cls;
  AndroidBitmapInfo info;
  if (AndroidBitmap_getInfo(env, bitmap, &info) != ANDROID_BITMAP_RESULT_SUCCESS) return -1;
  if (info.format != ANDROID_BITMAP_FORMAT_RGBA_8888 || (int) info.width != w || (int) info.height != h) return -1;
  size_t size = (size_t) w * h * 3 / 2;
  if (offset < 0 || (*env)->GetArrayLength(env, buffer) < offset + (jsize) size) return -1;
  uint8_t *frame = (uint8_t *) (*env)->GetPrimitiveArrayCritical(env, buffer, NULL);
  if (!frame) return -1;
  void *pixels = NULL;
  if (AndroidBitmap_lockPixels(env, bitmap, &pixels) != ANDROID_BITMAP_RESULT_SUCCESS || !pixels) {
    (*env)->ReleasePrimitiveArrayCritical(env, buffer, frame, JNI_ABORT);
    return -1;
  }
  const uint8_t *Y = frame + offset, *U = Y + w * h, *V = U + (w / 2) * (h / 2);
  int cw = w / 2;
  for (int y = 0; y < h; y++) {
    uint32_t *row = (uint32_t *) ((uint8_t *) pixels + (size_t) y * info.stride);
    for (int x = 0; x < w; x++) {
      int l = Y[y * w + x];
      int u = U[(y / 2) * cw + x / 2] - 128, v = V[(y / 2) * cw + x / 2] - 128;
      int r = l + ((91881 * v) >> 16);
      int g = l - ((22554 * u + 46802 * v) >> 16);
      int b = l + ((116130 * u) >> 16);
      r = r < 0 ? 0 : r > 255 ? 255 : r;
      g = g < 0 ? 0 : g > 255 ? 255 : g;
      b = b < 0 ? 0 : b > 255 ? 255 : b;
      row[x] = 0xff000000u | ((uint32_t) b << 16) | ((uint32_t) g << 8) | (uint32_t) r;
    }
  }
  AndroidBitmap_unlockPixels(env, bitmap);
  (*env)->ReleasePrimitiveArrayCritical(env, buffer, frame, JNI_ABORT);
  return 0;
}
