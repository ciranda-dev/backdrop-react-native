<div align="center">

# @ciranda/backdrop-react-native

Background blur and background replacement for camera frames in React Native and Expo apps.

[![Status: beta](https://img.shields.io/badge/status-beta-orange)](#status)
[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-blue)](LICENSE)
[![Platforms: iOS | Android](https://img.shields.io/badge/platforms-iOS%20%7C%20Android-lightgrey)](#requirements)
[![React Native | Expo](https://img.shields.io/badge/React%20Native%20%7C%20Expo-module-4630eb)](#installation)

</div>

This library segments the person in each camera frame and draws a blur or a picture behind them, on
the device. Your app's native camera code passes each frame to the library before it encodes or
sends it, and gets the processed frame back. It uses Apple's Vision framework on iOS and LiteRT with
MediaPipe's Selfie Segmentation model on Android.

Made by [Ciranda](https://ciranda.dev).

## Contents

- [Features](#features)
- [Requirements](#requirements)
- [Installation](#installation)
- [Usage](#usage)
- [Pear mobile apps](#pear-mobile-apps)
- [API reference](#api-reference)
- [How it works](#how-it-works)
- [Benchmarks](#benchmarks)
- [Model](#model)
- [Bundled images](#bundled-images)
- [Network and data](#network-and-data)
- [Status](#status)
- [Contributing](#contributing)
- [License](#license)

## Features

- Four modes: `off`, `light` blur, `strong` blur and `image` (four bundled pictures, or a picture
  from the device).
- Works on the frames your app already captures: `CVPixelBuffer` (NV12) on iOS, I420 byte arrays on
  Android.
- Self view components that show the processed frames: `BackdropPreviewLayer` (iOS) and
  `BackdropFrameView` (Android).
- No network requests and no telemetry at run time. The Android model and the pictures are bundled;
  iOS uses the system's Vision framework.
- Fails closed: while an effect is selected, a frame the engine can't process is refused rather than
  returned unprocessed.
- Measures its own frame times, lowers its quality when the device falls behind, and stops when it
  can't keep up or the device overheats.
- A helper that re-encodes a user's picture without metadata.

## Requirements

|              |                                                                                                                                                                                    |
| ------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| iOS          | 15.1 or later                                                                                                                                                                      |
| Android      | API 24 (7.0) or later; arm64-v8a, armeabi-v7a, x86, x86_64. The thermal stop needs API 29                                                                                          |
| React Native | An app with the `expo` package (Expo, or bare React Native with `install-expo-modules`). Tested with Expo SDK 55 and React Native 0.83, and with Expo SDK 58 and React Native 0.88 |
| Build tools  | Android NDK r27 and CMake 3.22 (both come with a React Native Android setup)                                                                                                       |
| Your app     | Native camera code with a frame callback (Swift or Kotlin). The library doesn't open the camera                                                                                    |

## Installation

```sh
npm install @ciranda/backdrop-react-native
```

Install it as a copy, not with `npm link`, because the native builds read it from `node_modules`.

### Expo

No config plugin is needed: the library adds no permission, entitlement or native project change.
Run `npx expo prebuild` (or `npx expo run:ios` / `npx expo run:android`) and autolinking adds the pod
and the Gradle module.

### Bare React Native

Install Expo modules once with `npx install-expo-modules@latest`, then run `pod install` in `ios/`.
Gradle picks the module up automatically.

### Depending on it from your camera module

Your native module calls the engine directly, so it needs the pod and the Gradle project:

```ruby
# your-camera-module.podspec
s.dependency 'CirandaBackdrop'
```

```groovy
// your-camera-module/android/build.gradle (Expo names the project after the npm package)
dependencies {
  implementation project(':ciranda-backdrop-react-native')
}
```

On Android the module depends on `com.google.ai.edge.litert:litert:1.4.2` from Google's Maven
repository (`google()`). Its native library and the module's own library use 16 KB pages.

## Usage

### Selecting an effect (TypeScript)

```ts
import * as backdrop from '@ciranda/backdrop-react-native'

if (backdrop.isSupported()) {
  await backdrop.setEffect('light')
  await backdrop.setEffect('image', { bundled: 'dusk' })
  await backdrop.setEffect('image', { uri: 'file:///path/to/picture.jpg' })
  await backdrop.setEffect('off')
}

const unsubscribe = backdrop.onStatus((status) => {
  if (status.state === 'stopped') {
    // Stop sending video and tell the user why (status.reason)
  }
})
```

Frames don't pass through JavaScript. The calls above only select the effect and report its state.

### Processing frames (Swift)

Call the engine on your capture queue, before you scale, pack or encode the frame.

```swift
import CirandaBackdrop

let selfView = BackdropPreviewLayer() // shown instead of the capture preview while an effect is on

func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
  guard let frame = CMSampleBufferGetImageBuffer(sample) else { return }
  let effect = BackdropEffect.shared
  let generation = effect.generation
  guard effect.isOn else {
    send(frame, generation: generation) // check effect.rawAllowed(since: generation) before sending
    return
  }
  switch effect.process(frame, maxWidth: 360, maxHeight: 640) {
  case .processed(let output):
    selfView.mirrored = isFrontCamera
    selfView.show(output)
    send(output)
  case .refused, .passthrough:
    return // send nothing for this frame
  }
}
```

### Processing frames (Kotlin, CameraX)

```kotlin
import dev.ciranda.backdrop.BackdropEffect
import dev.ciranda.backdrop.BackdropFrameView
import dev.ciranda.backdrop.BackdropResult

// Once: BackdropEffect.init(context). Put a BackdropFrameView over your PreviewView.

analysis.setAnalyzer(executor) { image ->
  image.use {
    val generation = BackdropEffect.generation()
    val frame = packI420(it) // Y, then U, then V, rows packed, even width and height
    if (!BackdropEffect.isOn) {
      send(frame, generation) // check BackdropEffect.rawAllowed(generation) before sending
      return@use
    }
    if (BackdropEffect.process(frame, 0, it.width, it.height) != BackdropResult.PROCESSED) return@use
    frameView.mirrored = isFrontCamera
    frameView.show(frame, 0, it.width, it.height)
    send(frame)
  }
}
```

`rawAllowed` covers a frame captured just before an effect was selected and sent just after: it
returns `false` and the frame should be dropped. On Android, keep the CameraX `PreviewView` attached
(for example with `alpha = 0`) while the frame view covers it, because a `Preview` without a surface
stops the camera session.

## Pear mobile apps

The library works in Pear mobile apps built like
[hello-pear-react-native](https://github.com/holepunchto/hello-pear-react-native), where the app's
backend runs in a Bare worklet through `react-native-bare-kit`. Frame processing happens in the
native camera code, before frames reach JavaScript or the worklet, so the worklet, its bundle and
its linked addons are unchanged.

```
camera (Swift / Kotlin) -> BackdropEffect.process -> pack -> JavaScript -> Bare worklet
                                  |
                                  +-> BackdropPreviewLayer / BackdropFrameView
```

The library doesn't depend on any Holepunch or Bare package and uses its own native names
(`CirandaBackdrop`, `:ciranda-backdrop-react-native`, `libciranda_backdrop.so`).

| Package                                    | Versions       | Notes                                                                                                                                      |
| ------------------------------------------ | -------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| `react-native-bare-kit`                    | 0.16.0, 0.17.1 | 0.17 moves Bare Kit and the worklet addons into a Swift package and a Gradle module generated by `bare-stow`. No overlap with this library |
| `expo-bare-kit`                            | 0.2.0          | Its config plugin sets `minSdk` 29 and Kotlin 2.4.20; this library supports both                                                           |
| `bare-link`                                | 4.0.1, 4.2.0   | Links worklet addons only; this library isn't a Bare addon                                                                                 |
| `bare-stow`                                | 0.3.0          | As above                                                                                                                                   |
| `bare-pack`                                | 2.x, 3.0.2     | Nothing from this library goes into a worklet bundle                                                                                       |
| `pear-mobile`, `pear-runtime-react-native` | 4.3.0, 3.0.1   | OTA updates replace the JavaScript bundle; this library's native code ships with the app binary                                            |

Build checks so far:

- An Expo SDK 55 app on `react-native-bare-kit` 0.16.0, with its worklets linked by `bare-link`
  4.0.1, builds for the iOS simulator and for Android with this library.
- A new Expo SDK 55 app with `react-native-bare-kit` 0.17.1, `expo-bare-kit` 0.2.0 (one worker,
  plus `bare-stow-runtime`) and this library: `expo prebuild` and `pod install` succeed, with the
  `CirandaBackdrop` and `react-native-bare-kit` pods side by side. The iOS build wasn't completed.
  The Android build stops while Gradle evaluates the root project, before any module is
  configured: `expo-bare-kit` 0.2.0 sets Kotlin 2.4.20, and Expo SDK 55's root project plugin has no
  KSP version for it.

## API reference

### JavaScript

```ts
import * as backdrop from '@ciranda/backdrop-react-native'
```

| Function                                   | Returns                           | Description                                                                                                                                                                   |
| ------------------------------------------ | --------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `isSupported()`                            | `boolean`                         | Whether this build and device can run the effect. `false` without the native module (web, tests)                                                                              |
| `engine()`                                 | `'vision' \| 'litert' \| 'none'`  | The segmentation engine in use                                                                                                                                                |
| `setEffect(mode, picture?)`                | `Promise<void>`                   | Selects the effect. Resolves when the engine has it. `'image'` requires a picture, which is read here; if it can't be read, the promise rejects and the effect doesn't change |
| `getEffect()`                              | `{ mode, picture }`               | The current selection. `picture` is `'bundled:<id>'`, a file, or `null`                                                                                                       |
| `status()`                                 | `BackdropStatus`                  | The engine's current state                                                                                                                                                    |
| `onStatus(listener)`                       | `() => void`                      | Calls `listener` when the state, mode or level changes. Returns an unsubscribe function                                                                                       |
| `stats()`                                  | `BackdropStats \| null`           | Frame counts and timings since the last `setEffect`                                                                                                                           |
| `preparePicture(source, target, options?)` | `Promise<{ uri, width, height }>` | Decodes a picture, applies its orientation, scales it to fit `longest` × `shortest` (default 1280 × 720, aspect ratio kept) and writes a JPEG without metadata to `target`    |
| `pictures`                                 | `{ id, thumbnail }[]`             | The bundled pictures with 288 × 180 thumbnails for `<Image source>`                                                                                                           |

Pure helpers, usable in tests: `MODES`, `BUNDLED`, `isMode()`, `isBundled()`, `pictureRef()`,
`checkPick()`, `statusOf()` and `sends(status)`.

#### Types

```ts
type BackdropMode = 'off' | 'light' | 'strong' | 'image'

type BackdropPicture = { bundled: 'mist' | 'linen' | 'lamp' | 'dusk' } | { uri: string } // file:// URI or absolute path

type BackdropStatus = {
  state: 'off' | 'starting' | 'checking' | 'on' | 'lower' | 'stopped'
  mode: BackdropMode
  reason: 'broken' | 'slow' | 'hot' | 'too-slow' | null // set when stopped
  p95Ms: number | null // the measured p95 for 'too-slow'
  level: number // 0 (full quality) to 3
}

type BackdropStats = BackdropStatus & {
  engine: 'vision' | 'litert' | 'none'
  frames: number
  refused: number
  p50Ms: number | null
  lastMs: number | null
  thermal: string | null // 'nominal' | 'fair' | 'serious' | 'critical'
}
```

#### States

| State      | Engine                                                                     | Host app               |
| ---------- | -------------------------------------------------------------------------- | ---------------------- |
| `off`      | Returns `passthrough`                                                      | Sends its own frames   |
| `starting` | An effect is selected and no frame has been processed yet; refuses frames  | Sends nothing          |
| `checking` | Measures the first 2 seconds after a selection (once per mode per session) | Sends processed frames |
| `on`       | Processes every frame                                                      | Sends processed frames |
| `lower`    | Runs at level 2 or 3 to keep up                                            | Sends processed frames |
| `stopped`  | Refuses every frame until the next `setEffect`                             | Stops sending video    |

#### Stop reasons

| Reason     | Condition                                                                            |
| ---------- | ------------------------------------------------------------------------------------ |
| `too-slow` | The p95 frame time during the check is above 66.7 ms (under 15 frames per second)    |
| `slow`     | The median frame time stays above 83.3 ms (under 12 frames per second) for 5 seconds |
| `hot`      | The thermal state is serious or worse (Android: severe or worse) for 10 seconds      |
| `broken`   | 5 consecutive frames fail                                                            |

#### Errors

`setEffect` and `preparePicture` reject with a `BackdropError` that has a `code`:

| Code                       | Cause                                                                                                   |
| -------------------------- | ------------------------------------------------------------------------------------------------------- |
| `ERR_BACKDROP_MODE`        | Not one of the four modes                                                                               |
| `ERR_BACKDROP_PICTURE`     | `'image'` without a picture; a picture that isn't bundled or a local file; a file that can't be decoded |
| `ERR_BACKDROP_UNSUPPORTED` | An effect was selected where `isSupported()` is `false`                                                 |

### Swift (`import CirandaBackdrop`)

| Member                                             | Description                                                                                                                                          |
| -------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------- |
| `BackdropEffect.shared`                            | The engine                                                                                                                                           |
| `BackdropEffect.isSupported`                       | Whether Vision's person segmentation is available                                                                                                    |
| `isOn`, `currentMode`                              | The current selection                                                                                                                                |
| `generation`, `rawAllowed(since:)`                 | Whether an unprocessed frame captured under `generation` may be sent                                                                                 |
| `process(_:maxWidth:maxHeight:) -> BackdropResult` | `.processed(CVPixelBuffer)`, `.refused` or `.passthrough`. The output is NV12, at most `maxWidth` × `maxHeight`, from a pool. Call it from one queue |
| `set(_:picture:ref:)`                              | Selects the effect (used by `setEffect`)                                                                                                             |
| `observe(_:) -> Int`, `unobserve(_:)`              | Status updates for native code                                                                                                                       |
| `status()`, `stats()`                              | As in JavaScript                                                                                                                                     |
| `BackdropPreviewLayer`                             | An `AVSampleBufferDisplayLayer` with `show(_:)` (any thread), `mirrored` and `clear()`                                                               |

### Kotlin (`dev.ciranda.backdrop`)

| Member                                                              | Description                                                                                                                                                       |
| ------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `BackdropEffect.init(context)`                                      | Call once (the Expo module also calls it)                                                                                                                         |
| `BackdropEffect.isSupported`                                        | Whether LiteRT, the engine and the model loaded                                                                                                                   |
| `isOn`, `currentMode`                                               | The current selection                                                                                                                                             |
| `generation()`, `rawAllowed(since)`                                 | As on iOS                                                                                                                                                         |
| `process(frame, offset, width, height): BackdropResult`             | Draws into the I420 frame in place. Returns `PROCESSED`, `REFUSED` or `PASSTHROUGH`. Call it from one thread                                                      |
| `set(mode, picture, ref)`, `readPicture(ref)`                       | Selects the effect (used by `setEffect`)                                                                                                                          |
| `observe(listener): Int`, `unobserve(token)`, `status()`, `stats()` | As on iOS                                                                                                                                                         |
| `BackdropFrameView`                                                 | A `TextureView` with `show(frame, offset, width, height)` (camera thread; skips a frame while the previous one is still drawing), `mirrored`, `fit` and `clear()` |

## How it works

|                 | iOS                                                                                                                                                | Android                                                                                         |
| --------------- | -------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------- |
| Segmentation    | Vision `VNGeneratePersonSegmentationRequest`, `.balanced` quality (`.fast` at level 3); one request is reused so Vision smooths the mask over time | LiteRT with the XNNPACK delegate, MediaPipe Selfie Segmentation (general, 256 × 256), 2 threads |
| Mask refinement | Core Image guided filter (level 0) and a tone curve                                                                                                | Temporal smoothing and a smoothstep                                                             |
| Drawing         | Core Image on Metal into a pooled NV12 buffer                                                                                                      | C code, in place in the I420 frame                                                              |
| Self view       | `BackdropPreviewLayer`                                                                                                                             | `BackdropFrameView`                                                                             |

Blur uses a normalized convolution: the frame weighted by `1 − mask` and the weight itself are
downscaled (4× or, at level 2 and above, 8×), blurred and divided, so the person's colors don't
spread into the background. Light blur is about σ = 4 px and strong blur about σ = 14 px at a width
of 360 px. The image mode cover-fits the picture to the frame once per selection and frame size.

The engine moves one level down when the p95 frame time of the last 2 seconds is above 25 ms (at
most once every 2 seconds) and one level up after 30 seconds below 12 ms. Level 1 (iOS) skips the
guided filter, level 2 segments every other frame and blurs at 8×, level 3 also uses Vision's fast
quality.

## Benchmarks

Time per call to `process()` on synthetic frames (a drawn figure in front of a patterned background).
The emulator and the Mac don't have a phone's thermal limits, and the emulator runs on the Mac's
CPU, so these numbers are not representative of phones.

Android emulator: Pixel 9 profile, Android 16, arm64-v8a, on an Apple M5 Mac. LiteRT 1.4.2 with
the XNNPACK delegate (all 246 graph nodes delegated), 2 threads, 145 frames after 30 warm-up frames.

| Output    | Mode   | Level 0 p50 / p95 | Level 2 p50 / p95 |
| --------- | ------ | ----------------- | ----------------- |
| 360 × 640 | light  | 3.7 / 3.9 ms      | 1.9 / 3.9 ms      |
| 360 × 640 | strong | 3.7 / 4.2 ms      | 1.6 / 3.5 ms      |
| 360 × 640 | image  | 3.0 / 3.1 ms      | 2.0 / 3.1 ms      |
| 480 × 640 | light  | 4.2 / 4.4 ms      | 2.3 / 4.0 ms      |
| 480 × 640 | strong | 4.3 / 4.4 ms      | 2.9 / 4.2 ms      |
| 480 × 640 | image  | 3.4 / 3.6 ms      | 1.7 / 3.4 ms      |

Without the XNNPACK delegate (LiteRT's built-in kernels), the same emulator took 5.7–9.1 ms p50 and
7.4–18.6 ms p95 at level 0.

macOS: the iOS engine's Swift code (Vision and Core Image) compiled for macOS 26 on an Apple M5,
a 720 × 1280 input scaled to a 360 × 640 output, one frame every 33 ms, 150 frames, with other build
jobs running on the machine: p50 12.8–14.3 ms and p95 29.1–31.6 ms across the three modes. The
engine stepped down to level 3 during these runs.

iOS simulator: Vision's person segmentation fails on the simulator, so `isSupported()` returns
`false` there. Before that check was added, the simulator run confirmed that the engine refuses
every frame and stops with `broken` when Vision fails.

No iPhone or Android phone has been measured yet.

To measure the Android engine on a device without an app, connect the device and run
`LITERT_DIR=<unpacked litert-1.4.2.aar> npm run bench:android`.

## Model

|         |                                                                                                                                                                                                                              |
| ------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Model   | MediaPipe Selfie Segmentation, general (256 × 256), unmodified                                                                                                                                                               |
| Source  | `https://storage.googleapis.com/mediapipe-assets/selfie_segmentation.tflite?generation=1683332563830600`                                                                                                                     |
| SHA-256 | `9ee168ec7c8f2a16c56fe8e1cfbc514974cbbb7e434051b455635f1bd1462f5c` (matches MediaPipe's `third_party/external_files.bzl`)                                                                                                    |
| Size    | 249,505 bytes                                                                                                                                                                                                                |
| License | Apache-2.0, Google, May 2021                                                                                                                                                                                                 |
| Limits  | May miss thin features such as fingers, may include several people of similar size, degrades in low light and with fast motion, intended for people within about 4 m. Surveillance and identity recognition are out of scope |

iOS doesn't ship a model. See [MODEL_CARD.md](MODEL_CARD.md) for details.

## Bundled images

`mist`, `linen`, `lamp` and `dusk` are 1280 × 720 WebP files without metadata, rendered by
[`scripts/render-backgrounds.swift`](scripts/render-backgrounds.swift) from gradients and seeded
noise. They contain no photographs. They are © 2026 Ciranda under the Apache-2.0 license.
`npm run backgrounds` renders them again (requires `swift` and `cwebp`).

## Network and data

- The library makes no network requests, has no analytics and asks for no permissions.
- Frames and masks aren't stored or logged. `stats()` contains only counts and times.
- LiteRT 1.4.2 (Android) was inspected: its manifest has no permissions, its native library imports
  no networking functions (`socket`, `connect`, `getaddrinfo`, `send`, `recv`), and the only file
  paths it contains are CPU information under `/proc` and `/sys`, and `/dev/urandom`. Its Java classes include
  an optional Google Play services runtime, which is used only through `InterpreterApi` with a
  system runtime option. This library doesn't use the Java API; it calls the LiteRT C API.
- `preparePicture` writes a new JPEG without EXIF or location data. Where that file is stored and
  when it is deleted is up to the app.

## Status

Beta. The engines have been measured on a Mac, an iOS simulator and an Android emulator. Device
benchmarks and long thermal tests are pending. The API may change before 1.0.

## Contributing

Issues and pull requests are welcome at
[ciranda-dev/backdrop-react-native](https://github.com/ciranda-dev/backdrop-react-native).

```sh
npm test                # unit tests for the JavaScript rules (Node)
npm run test:ios        # the iOS engine under the Thread Sanitizer (macOS with Xcode)
npm run lint            # Prettier
npm run bench:android   # Android engine benchmark on a connected device
npm run backgrounds     # re-render the bundled images
```

Changes to the engine should include benchmark results and the device they were measured on.

## License

Apache-2.0 © 2026 [Ciranda](https://ciranda.dev). See [LICENSE](LICENSE) and [NOTICE](NOTICE) for
third-party attributions (the MediaPipe model, MediaPipe's operator and LiteRT).
