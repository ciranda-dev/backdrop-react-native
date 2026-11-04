// @ciranda/backdrop-react-native: background blur and replacement for a React Native app's own
// camera pipeline, on the device (README.md). This file is the JavaScript side: it picks the
// effect and reads what the engine says. The frames never pass through JavaScript: the host's
// native camera code hands each one to BackdropEffect (Swift or Kotlin) before it packs or encodes
// it, and gets the processed frame back, or nothing (fail closed).
import { requireOptionalNativeModule } from 'expo-modules-core'
import {
  BUNDLED,
  BackdropError,
  checkPick,
  statusOf,
  type BackdropMode,
  type BackdropPicture,
  type BackdropStats,
  type BackdropStatus,
  type BundledPicture
} from './rules'

export * from './rules'

type Subscription = { remove(): void }

type Native = {
  isSupported(): boolean
  engine(): string
  setEffect(mode: string, picture: string | null): Promise<void>
  getEffect(): { mode: string; picture: string | null }
  status(): any
  stats(): any
  preparePicture(
    source: string,
    target: string,
    longest: number,
    shortest: number
  ): Promise<{ uri: string; width: number; height: number }>
  addListener(event: 'onStatus', fn: (status: any) => void): Subscription
}

const native = requireOptionalNativeModule<Native>('CirandaBackdrop')

// Whether this build and this device can run the effect (iOS 15.1+ with Vision; an Android build
// with the engine's native library loaded and the model read). False also in a build without the
// module, on the web and in tests
export function isSupported(): boolean {
  try {
    return !!native && native.isSupported()
  } catch {
    return false
  }
}

// What draws the mask: Apple's Vision on iOS, LiteRT running the bundled model on Android
export function engine(): 'vision' | 'litert' | 'none' {
  const name = native?.engine?.()
  return name === 'vision' || name === 'litert' ? name : 'none'
}

// Picks the effect. Resolves once the engine has it: from then on every frame the host hands it is
// processed, or refused (never passed through raw), until the next setEffect. 'image' needs a
// picture, read once here (a picture that can't be read rejects, and the effect stays as it was).
// Errors: BackdropError with code ERR_BACKDROP_MODE, ERR_BACKDROP_PICTURE or ERR_BACKDROP_UNSUPPORTED
export async function setEffect(
  mode: BackdropMode,
  picture?: BackdropPicture | null
): Promise<void> {
  const pick = checkPick(mode, picture)
  if (!native || !isSupported()) {
    if (pick.mode === 'off') return
    throw new BackdropError('ERR_BACKDROP_UNSUPPORTED', 'This device can’t run the effect')
  }
  try {
    await native.setEffect(pick.mode, pick.ref)
  } catch (err: any) {
    const code =
      typeof err?.code === 'string' && err.code.startsWith('ERR_BACKDROP')
        ? err.code
        : 'ERR_BACKDROP_PICTURE'
    throw new BackdropError(code, String(err?.message || 'The effect couldn’t start'))
  }
}

// The effect picked now: its mode and the picture's reference ('bundled:mist', or the file)
export function getEffect(): { mode: BackdropMode; picture: string | null } {
  const raw = native?.getEffect?.()
  const status = statusOf({ mode: raw?.mode, state: 'on' })
  return { mode: status.mode, picture: typeof raw?.picture === 'string' ? raw.picture : null }
}

export function status(): BackdropStatus {
  if (!native) return statusOf({ mode: 'off', state: 'off' })
  try {
    return statusOf(native.status())
  } catch {
    return statusOf({ mode: 'on', state: 'stopped', reason: 'broken' })
  }
}

// Counts and timings since the last pick, for a call log: never a picture or a mask
export function stats(): BackdropStats | null {
  if (!native) return null
  try {
    const raw = native.stats()
    const base = statusOf(raw)
    const num = (value: unknown) => {
      const n = Number(value)
      return Number.isFinite(n) && n >= 0 ? Math.round(n * 10) / 10 : null
    }
    return {
      ...base,
      engine: engine(),
      frames: Number(raw?.frames) || 0,
      refused: Number(raw?.refused) || 0,
      p50Ms: num(raw?.p50Ms),
      lastMs: num(raw?.lastMs),
      thermal: typeof raw?.thermal === 'string' ? raw.thermal : null
    }
  } catch {
    return null
  }
}

// The engine's state as it changes (see BackdropState). Returns the unsubscribe
export function onStatus(fn: (status: BackdropStatus) => void): () => void {
  if (!native) return () => {}
  const subscription = native.addListener('onStatus', (raw) => fn(statusOf(raw)))
  return () => subscription.remove()
}

// A still of the person's own, made fit for a background: decoded, turned upright, scaled to fit
// `longest` × `shortest` (its own shape kept), and written as a new JPEG at `target` with no
// metadata at all (no EXIF, no location). Nothing is read or written anywhere else. Resolves with
// the new file's URI and size; rejects with ERR_BACKDROP_PICTURE when the source can't be decoded
export async function preparePicture(
  source: string,
  target: string,
  { longest = 1280, shortest = 720 }: { longest?: number; shortest?: number } = {}
): Promise<{ uri: string; width: number; height: number }> {
  if (!native)
    throw new BackdropError('ERR_BACKDROP_UNSUPPORTED', 'This build has no backdrop module')
  try {
    return await native.preparePicture(source, target, longest, shortest)
  } catch (err: any) {
    throw new BackdropError(
      'ERR_BACKDROP_PICTURE',
      String(err?.message || 'Couldn’t read that picture')
    )
  }
}

// The bundled pictures, with a small thumbnail each for a picker (288 × 180, Metro assets): the
// full pictures the engine draws ship inside the native module, never through JavaScript
/* eslint-disable @typescript-eslint/no-require-imports */
const THUMBNAILS: Record<BundledPicture, number> = {
  mist: require('../assets/thumbnails/mist.webp'),
  linen: require('../assets/thumbnails/linen.webp'),
  lamp: require('../assets/thumbnails/lamp.webp'),
  dusk: require('../assets/thumbnails/dusk.webp')
}
/* eslint-enable @typescript-eslint/no-require-imports */

export const pictures: { id: BundledPicture; thumbnail: number }[] = BUNDLED.map((id) => ({
  id,
  thumbnail: THUMBNAILS[id]
}))
