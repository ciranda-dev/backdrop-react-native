// What the published package declares, in plain Node
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync, readdirSync } from 'node:fs'

const root = new URL('../', import.meta.url)
const read = (path: string) => readFileSync(new URL(path, root), 'utf8')
const pkg = JSON.parse(read('package.json'))

test('every package src imports is a peer dependency', () => {
  const peers = Object.keys(pkg.peerDependencies)
  for (const name of readdirSync(new URL('src/', root))) {
    for (const [, from] of read('src/' + name).matchAll(/from '([^'.][^']*)'/g)) {
      assert.ok(peers.includes(from), name + ' imports ' + from)
    }
  }
})

test('the native builds take their version from package.json', () => {
  assert.doesNotMatch(read('android/build.gradle'), /^\s*(version|versionName)\b.*\d'/m)
  assert.match(read('CirandaBackdrop.podspec'), /package\['version'\]/)
})
