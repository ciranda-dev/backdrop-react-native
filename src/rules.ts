// The pure part of the API: what a mode, a picture and a status may be, checked the same way on
// every platform before anything reaches the native engine. No React Native import, so the tests
// run it in plain Node (test/rules.test.ts).

export const MODES = ['off', 'light', 'strong', 'image'] as const
export type BackdropMode = (typeof MODES)[number]

// The pictures this package ships (assets/backgrounds), named for screen readers by the host
export const BUNDLED = ['mist', 'linen', 'lamp', 'dusk'] as const
export type BundledPicture = (typeof BUNDLED)[number]

// A picture to draw behind the person in 'image' mode: one of the bundled ones, or a still on this
// device (a file:// URI or an absolute path the app can read; the engine reads it once, at the pick)
export type BackdropPicture = { bundled: BundledPicture } | { uri: string }

// What the engine is doing, as it says it (the `onStatus` event):
// - off: nothing is drawn; the host's frames are its own
// - starting: an effect is picked and no frame has been processed yet (nothing may be sent)
// - checking: the first 2 s of processed frames after a pick, measured to decide whether this
//   device keeps up with that mode (only once a session per mode that passed)
// - on: processed frames flow
// - lower: the engine stepped down to keep up (every other frame segmented, a rougher blur)
// - stopped: the engine refuses every frame until the next setEffect (fail closed); `reason` says
//   why: 'broken' (the engine failed), 'slow' (under 12 frames a second for 5 s), 'hot' (the
//   system's thermal state serious for 10 s), 'too-slow' (the check after the pick failed: p95Ms)
export const STATES = ['off', 'starting', 'checking', 'on', 'lower', 'stopped'] as const
export type BackdropState = (typeof STATES)[number]
export const REASONS = ['broken', 'slow', 'hot', 'too-slow'] as const
export type BackdropStopReason = (typeof REASONS)[number]

export type BackdropStatus = {
  state: BackdropState
  mode: BackdropMode
  reason: BackdropStopReason | null
  p95Ms: number | null // the measured p95 of the frames behind the verdict, when there is one
  level: number // 0 full quality … 3 the roughest the engine draws
}

// Counts and milliseconds only, never a picture: what a call log may carry
export type BackdropStats = BackdropStatus & {
  engine: 'vision' | 'litert' | 'none'
  frames: number // processed since the last pick
  refused: number // frames the engine refused (nothing went out for them)
  p50Ms: number | null
  lastMs: number | null
  thermal: string | null // the system's thermal state as it names it
}

export function isMode(value: unknown): value is BackdropMode {
  return typeof value === 'string' && (MODES as readonly string[]).includes(value)
}

export function isBundled(value: unknown): value is BundledPicture {
  return typeof value === 'string' && (BUNDLED as readonly string[]).includes(value)
}

// The picture as the native side takes it: 'bundled:<id>', a file:// URI, or an absolute path.
// Anything else (a web address, a content:// or ph:// handle the engine can't read once and keep)
// is refused here, before the pick, so a bad picture never turns an effect on half way
export function pictureRef(picture: BackdropPicture | null | undefined): string | null {
  if (!picture) return null
  if ('bundled' in picture) {
    if (!isBundled(picture.bundled))
      throw new BackdropError('ERR_BACKDROP_PICTURE', 'No such picture')
    return 'bundled:' + picture.bundled
  }
  const uri = typeof picture.uri === 'string' ? picture.uri.trim() : ''
  if (uri.startsWith('file://') || uri.startsWith('/')) return uri
  throw new BackdropError('ERR_BACKDROP_PICTURE', 'A picture must be a file on this device')
}

// Checks a pick before it goes native: a mode, and a picture exactly when the mode is 'image'
export function checkPick(mode: unknown, picture?: BackdropPicture | null) {
  if (!isMode(mode)) throw new BackdropError('ERR_BACKDROP_MODE', 'Unknown mode: ' + String(mode))
  if (mode === 'image') {
    const ref = pictureRef(picture)
    if (!ref) throw new BackdropError('ERR_BACKDROP_PICTURE', "The 'image' mode needs a picture")
    return { mode, ref }
  }
  return { mode, ref: null }
}

// A status as the native side sent it, made safe to read (an unknown state reads as 'stopped' with
// 'broken': a host that can't tell what the engine does must not send frames)
export function statusOf(raw: any): BackdropStatus {
  const mode = isMode(raw?.mode) ? raw.mode : 'off'
  const known = typeof raw?.state === 'string' && (STATES as readonly string[]).includes(raw.state)
  const state: BackdropState = known ? raw.state : mode === 'off' ? 'off' : 'stopped'
  const reasonKnown =
    typeof raw?.reason === 'string' && (REASONS as readonly string[]).includes(raw.reason)
  const reason: BackdropStopReason | null =
    state === 'stopped' ? (reasonKnown ? raw.reason : 'broken') : null
  const p95 = Number(raw?.p95Ms)
  const level = Number(raw?.level)
  return {
    state,
    mode,
    reason,
    p95Ms: Number.isFinite(p95) && p95 > 0 ? Math.round(p95) : null,
    level: Number.isInteger(level) && level >= 0 && level <= 3 ? level : 0
  }
}

// Whether a host may send frames now: never while an effect is picked and not drawing
export function sends(status: BackdropStatus) {
  return (
    status.state === 'off' ||
    status.state === 'checking' ||
    status.state === 'on' ||
    status.state === 'lower'
  )
}

export class BackdropError extends Error {
  code: string
  constructor(code: string, message: string) {
    super(message)
    this.name = 'BackdropError'
    this.code = code
  }
}
