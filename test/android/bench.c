// The Android engine (src/main/cpp/backdrop.c) run on a device or an emulator without the app:
// adb push this program, libtensorflowlite_jni.so (from the LiteRT AAR) and the model to
// /data/local/tmp, then run it. A synthetic I420 frame (a drawn figure over a busy pattern, never a
// real person) goes through each mode; it prints milliseconds per frame and writes the outputs as
// raw I420 for a look. Built by test/android/bench.sh with the NDK.
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

typedef struct engine engine;
engine *bd_create(const void *model, size_t size, int threads, int xnnpack);
int bd_set_picture(engine *e, const uint32_t *argb, int w, int h);
int bd_process(engine *e, uint8_t *frame, int w, int h, int mode, int level, int segment_now);
extern char last_error[256];
extern int bd_tcb_calls(void);

static double now_ms(void) {
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec * 1000.0 + t.tv_nsec / 1e6;
}

static void scene(uint8_t *f, int w, int h, int shift) {
  uint8_t *Y = f, *U = f + w * h, *V = U + (w / 2) * (h / 2);
  for (int y = 0; y < h; y++)
    for (int x = 0; x < w; x++) {
      int stripe = ((x / 24) + (y / 80)) % 5;
      int cx = x - w / 2 - shift, head = (cx * cx) * 4 + (y - h * 3 / 10) * (y - h * 3 / 10) * 3 < (w * w) / 3;
      int body = y > h / 2 && cx * cx < (w * w) / 6 + (y - h / 2) * w / 2;
      Y[y * w + x] = head ? 170 : body ? 70 : 60 + stripe * 35;
    }
  for (int y = 0; y < h / 2; y++)
    for (int x = 0; x < w / 2; x++) {
      int stripe = ((x * 2 / 24) + (y * 2 / 80)) % 5;
      U[y * (w / 2) + x] = 90 + stripe * 20;
      V[y * (w / 2) + x] = 160 - stripe * 15;
    }
}

static int cmp(const void *a, const void *b) {
  double d = *(const double *) a - *(const double *) b;
  return d < 0 ? -1 : d > 0;
}

int main(int argc, char **argv) {
  const char *model_path = argc > 1 ? argv[1] : "selfie_segmentation.tflite";
  int w = argc > 2 ? atoi(argv[2]) : 360, h = argc > 3 ? atoi(argv[3]) : 640, frames = argc > 4 ? atoi(argv[4]) : 100;
  int xnnpack = argc > 5 ? atoi(argv[5]) : 1;
  const char *scene_path = argc > 6 ? argv[6] : NULL; // an I420 frame of w x h to use instead of the drawn one
  if (!dlopen("libtensorflowlite_jni.so", RTLD_NOW | RTLD_GLOBAL)) {
    printf("no LiteRT: %s\n", dlerror());
    return 1;
  }
  FILE *file = fopen(model_path, "rb");
  if (!file) return printf("no model\n"), 1;
  fseek(file, 0, SEEK_END);
  long size = ftell(file);
  fseek(file, 0, SEEK_SET);
  void *bytes = malloc(size);
  fread(bytes, 1, size, file);
  fclose(file);
  double t0 = now_ms();
  engine *e = bd_create(bytes, size, 2, xnnpack);
  if (!e) return printf("create failed: %s\n", last_error), 1;
  printf("created in %.1f ms (xnnpack %s)\n", now_ms() - t0, xnnpack ? "asked" : "off");
  uint32_t *picture = malloc(1280 * 720 * 4);
  for (int y = 0; y < 720; y++)
    for (int x = 0; x < 1280; x++) picture[y * 1280 + x] = 0xff000000u | ((40 + y / 6) << 16) | ((60 + y / 8) << 8) | (120 + x / 12);
  bd_set_picture(e, picture, 1280, 720);
  size_t frame_size = (size_t) w * h * 3 / 2;
  uint8_t *frame = malloc(frame_size);
  uint8_t *given = NULL;
  if (scene_path) {
    FILE *in = fopen(scene_path, "rb");
    given = malloc(frame_size);
    if (!in || fread(given, 1, frame_size, in) != frame_size) return printf("no scene\n"), 1;
    fclose(in);
  }
  // warm up (the first runs of a model are slower everywhere)
  for (int i = 0; i < 30; i++) {
    scene(frame, w, h, 0);
    bd_process(e, frame, w, h, 1, 0, 1);
  }
  const char *names[] = {"", "light", "strong", "image"};
  double *times = malloc(sizeof(double) * frames);
  for (int mode = 1; mode <= 3; mode++) {
    for (int level = 0; level <= 2; level += 2) {
      for (int i = 0; i < frames; i++) {
        if (given) memcpy(frame, given, frame_size);
        else scene(frame, w, h, (i % 8) * 4);
        double s = now_ms();
        if (bd_process(e, frame, w, h, mode, level, level < 2 || i % 2 == 0) != 0) return printf("process failed: %s\n", last_error), 1;
        times[i] = now_ms() - s;
      }
      qsort(times + 5, frames - 5, sizeof(double), cmp);
      int n = frames - 5;
      printf("%-6s level %d: p50 %.1f ms  p95 %.1f ms  max %.1f ms (%d frames, %dx%d)\n", names[mode], level, times[5 + n / 2],
             times[5 + (int) (n * 0.95)], times[frames - 1], n, w, h);
      if (level == 0) {
        char path[64];
        snprintf(path, sizeof(path), "out-%s.yuv", names[mode]);
        FILE *out = fopen(path, "wb");
        if (out) fwrite(frame, 1, frame_size, out), fclose(out);
      }
    }
  }
  // the model alone
  for (int i = 0; i < frames; i++) {
    scene(frame, w, h, 0);
    double s = now_ms();
    bd_process(e, frame, w, h, 3, 0, 1);
    times[i] = now_ms() - s;
  }
  printf("custom op calls by LiteRT's own kernel (0: XNNPACK ran it): %d\n", bd_tcb_calls());
  return 0;
}
