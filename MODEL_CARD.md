# Model card

The Android engine uses MediaPipe Selfie Segmentation (general model), unmodified, from
`assets/models/selfie_segmentation.tflite`. The iOS engine doesn't ship a model: it uses Apple's
Vision framework (`VNGeneratePersonSegmentationRequest`, iOS 15 and later).

## Details

|              |                                                                                                                                  |
| ------------ | -------------------------------------------------------------------------------------------------------------------------------- |
| Model        | MediaPipe Selfie Segmentation, general model ([model card][card])                                                                |
| Authors      | Tingbo Hou, Siargey Pisarchyk, Karthik Raveendran (Google)                                                                       |
| Date         | May 6, 2021                                                                                                                      |
| License      | Apache-2.0                                                                                                                       |
| File         | `selfie_segmentation.tflite`, 249,505 bytes                                                                                      |
| SHA-256      | `9ee168ec7c8f2a16c56fe8e1cfbc514974cbbb7e434051b455635f1bd1462f5c`                                                               |
| Source       | `https://storage.googleapis.com/mediapipe-assets/selfie_segmentation.tflite?generation=1683332563830600`                         |
| Pinned by    | MediaPipe [`third_party/external_files.bzl`][pins] (v0.10.26), same URL and hash                                                 |
| Architecture | Convolutional network with a MobileNetV3-like encoder and a custom decoder                                                       |
| Input        | `1 × 256 × 256 × 3` float32, RGB in `[0, 1]`                                                                                     |
| Output       | `1 × 256 × 256 × 1` float32, person probability in `[0, 1]`                                                                      |
| Operators    | TFLite built-in operators and MediaPipe's custom `Convolution2DTransposeBias`, which `android/src/main/cpp/backdrop.c` registers |

## Why the general model

Phone camera frames are usually portrait. The landscape model (144 × 256) expects upright people in
a landscape frame. The general model takes the portrait frame resized to 256 × 256 without rotating
it, as MediaPipe's own pipeline does.

## Intended use and limitations

From the model card:

- Intended for segmenting people in interactive video, such as video calls and augmented reality.
- It may include several people of a similar size in the mask.
- It may miss thin features such as fingers.
- Quality decreases in low light, with noise, fast motion or large occluders.
- People further than about 4 m (14 ft) are out of scope.
- Surveillance and identity recognition are out of scope.
- It was trained on consented images captured with phone cameras.

## Use in this library

- Each frame is sampled to 256 × 256 RGB.
- The mask is smoothed over time and its edge is sharpened with a smoothstep.
- The mask is used to draw the blur or the picture into the I420 frame.
- Frames, masks and timings aren't sent anywhere by the library.

## Verifying the file

```sh
shasum -a 256 assets/models/selfie_segmentation.tflite
# 9ee168ec7c8f2a16c56fe8e1cfbc514974cbbb7e434051b455635f1bd1462f5c
```

[card]: https://storage.googleapis.com/mediapipe-assets/Model%20Card%20MediaPipe%20Selfie%20Segmentation.pdf
[pins]: https://github.com/google-ai-edge/mediapipe/blob/v0.10.26/third_party/external_files.bzl
