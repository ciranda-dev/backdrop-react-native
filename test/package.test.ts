/// <reference types="node" />
// What the published package declares, in plain Node
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync, readdirSync } from 'node:fs'

const root = new URL('../', import.meta.url)
const read = (path: string) => readFileSync(new URL(path, root), 'utf8')
const pkg = JSON.parse(read('package.json'))

test('every package src imports is a peer dependency', () => {
  const peers = Object.keys(pkg.peerDependencies)
  const files = readdirSync(new URL('src/', root), { withFileTypes: true }).filter((f) =>
    f.isFile()
  )
  for (const { name } of files) {
    for (const [, from] of read('src/' + name).matchAll(
      /(?:from|import|require\()\s*'([^'.][^']*)'/g
    )) {
      const bare = from
        .split('/')
        .slice(0, from.startsWith('@') ? 2 : 1)
        .join('/')
      assert.ok(peers.includes(bare), name + ' imports ' + from)
    }
  }
})

test('the native builds take their version from package.json', () => {
  const gradle = read('android/build.gradle')
  assert.doesNotMatch(gradle, /^\s*(version|versionName)\b.*\d['"]/m)
  assert.match(gradle, /^version = packageJson\.version$/m)
  assert.match(gradle, /^\s*versionName packageJson\.version$/m)
  assert.match(read('CirandaBackdrop.podspec'), /package\['version'\]/)
})

test('the repository is the one npm provenance checks', () => {
  assert.equal(pkg.repository.url, 'git+https://github.com/ciranda-dev/backdrop-react-native.git')
})
