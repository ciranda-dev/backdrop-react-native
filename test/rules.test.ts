/// <reference types="node" />
// The pure rules of the API (src/rules.ts), in plain Node: node --test test/*.test.ts
import { test } from 'node:test'
import assert from 'node:assert/strict'
import {
  BUNDLED,
  BackdropError,
  MODES,
  checkPick,
  isBundled,
  isMode,
  pictureRef,
  sends,
  statusOf
} from '../src/rules.ts'

test('the four modes, in order', () => {
  assert.deepEqual([...MODES], ['off', 'light', 'strong', 'image'])
  for (const mode of MODES) assert.equal(isMode(mode), true)
  for (const bad of ['blur', 'Off', '', null, undefined, 1, {}]) assert.equal(isMode(bad), false)
})

test('the bundled pictures', () => {
  assert.deepEqual([...BUNDLED], ['mist', 'linen', 'lamp', 'dusk'])
  assert.equal(isBundled('mist'), true)
  assert.equal(isBundled('../mist'), false)
})

test('a picture is a bundled one or a file on the device, nothing else', () => {
  assert.equal(pictureRef(null), null)
  assert.equal(pictureRef({ bundled: 'dusk' }), 'bundled:dusk')
  assert.equal(pictureRef({ uri: 'file:///data/a.jpg' }), 'file:///data/a.jpg')
  assert.equal(pictureRef({ uri: '/var/mobile/a.jpg' }), '/var/mobile/a.jpg')
  for (const uri of [
    'https://example.com/a.jpg',
    'content://media/1',
    'ph://ABC',
    'data:image/png;base64,AA',
    ''
  ]) {
    assert.throws(
      () => pictureRef({ uri }),
      (err: any) => err instanceof BackdropError && err.code === 'ERR_BACKDROP_PICTURE'
    )
  }
  assert.throws(() => pictureRef({ bundled: 'nope' as any }), /No such picture/)
})

test('a pick: a mode, and a picture exactly for image', () => {
  assert.deepEqual(checkPick('off'), { mode: 'off', ref: null })
  assert.deepEqual(checkPick('light', { bundled: 'mist' }), { mode: 'light', ref: null })
  assert.deepEqual(checkPick('image', { bundled: 'lamp' }), { mode: 'image', ref: 'bundled:lamp' })
  assert.throws(
    () => checkPick('image'),
    (err: any) => err.code === 'ERR_BACKDROP_PICTURE'
  )
  assert.throws(
    () => checkPick('blur'),
    (err: any) => err.code === 'ERR_BACKDROP_MODE'
  )
})

test('a status the host can trust: unknown reads as stopped', () => {
  assert.deepEqual(statusOf({ state: 'on', mode: 'light', level: 1 }), {
    state: 'on',
    mode: 'light',
    reason: null,
    p95Ms: null,
    level: 1
  })
  assert.equal(statusOf({ state: 'weird', mode: 'strong' }).state, 'stopped')
  assert.equal(statusOf({ state: 'weird', mode: 'strong' }).reason, 'broken')
  assert.equal(statusOf({ state: 'weird', mode: 'off' }).state, 'off')
  assert.equal(statusOf(null).state, 'off')
  const slow = statusOf({
    state: 'stopped',
    mode: 'image',
    reason: 'too-slow',
    p95Ms: 71.6,
    level: 9
  })
  assert.equal(slow.reason, 'too-slow')
  assert.equal(slow.p95Ms, 72)
  assert.equal(slow.level, 0)
  assert.equal(statusOf({ state: 'on', reason: 'hot', mode: 'light' }).reason, null)
})

test('frames go only while off or drawing', () => {
  for (const state of ['off', 'checking', 'on', 'lower'] as const) {
    assert.equal(sends(statusOf({ state, mode: 'light' })), true)
  }
  assert.equal(sends(statusOf({ state: 'starting', mode: 'light' })), false)
  assert.equal(sends(statusOf({ state: 'stopped', mode: 'light' })), false)
})
