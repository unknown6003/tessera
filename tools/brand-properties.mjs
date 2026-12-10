// Geometry and SVG invariants for the shared brand mark. Zero dependencies.
// Run: node --test tools/brand-properties.mjs
// Kept outside web/ so the site's eslint, prettier and vitest runs do not pick it up.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import {
  PALETTE,
  PROPORTIONS,
  brandMark,
  buildWedges,
  markSVG,
  appIconSVG,
} from '../web/src/lib/brand.js'

const SEED = 20261210
const HEX = /^#[0-9a-f]{6}$/
const PATH =
  /^M(-?\d+\.\d{2}) (-?\d+\.\d{2}) A(\d+) (\d+) 0 ([01]) 1 (-?\d+\.\d{2}) (-?\d+\.\d{2}) L(-?\d+\.\d{2}) (-?\d+\.\d{2}) A(\d+) (\d+) 0 ([01]) 0 (-?\d+\.\d{2}) (-?\d+\.\d{2}) Z$/
const GAP = 6

function mulberry32(seed) {
  let a = seed >>> 0
  return () => {
    a = (a + 0x6d2b79f5) >>> 0
    let t = a
    t = Math.imul(t ^ (t >>> 15), t | 1)
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61)
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296
  }
}

const radius = (x, y) => Math.hypot(Number(x), Number(y))
// Inverse of the generator's polar mapping: 0 degrees points up, clockwise.
const degrees = (x, y) => {
  const value = (Math.atan2(Number(y), Number(x)) * 180) / Math.PI + 90
  return (value + 360) % 360
}

test('proportions are positive, descending, and fill the ring exactly', () => {
  assert.equal(PROPORTIONS.length, 4)
  assert.ok(Math.abs(PROPORTIONS.reduce((a, b) => a + b, 0) - 1) < 1e-9)
  for (let i = 0; i < PROPORTIONS.length; i++) {
    assert.ok(PROPORTIONS[i] > 0)
    if (i) assert.ok(PROPORTIONS[i] < PROPORTIONS[i - 1], 'unequal and descending')
  }
})

test('palette has one distinct valid color per wedge', () => {
  assert.match(PALETTE.bg, HEX)
  assert.equal(PALETTE.wedges.length, PROPORTIONS.length)
  for (const color of PALETTE.wedges) assert.match(color, HEX)
  assert.equal(new Set(PALETTE.wedges).size, PALETTE.wedges.length)
  assert.ok(!PALETTE.wedges.includes(PALETTE.bg))
})

test('each wedge path is a closed ring sector with the expected angles and radii', () => {
  const wedges = buildWedges()
  assert.equal(wedges.length, PROPORTIONS.length)
  let start = 0
  const edges = []
  wedges.forEach((wedge, index) => {
    const m = PATH.exec(wedge.d)
    assert.ok(m, `unexpected path shape: ${wedge.d}`)
    assert.equal(wedge.fill, PALETTE.wedges[index])
    const [x0, y0, ro1, ro2, large1, x1, y1, x2, y2, ri1, ri2, large2, x3, y3] = m.slice(1)
    assert.equal(Number(ro1), brandMark.rOut)
    assert.equal(Number(ro2), brandMark.rOut)
    assert.equal(Number(ri1), brandMark.rIn)
    assert.equal(Number(ri2), brandMark.rIn)
    for (const [x, y] of [[x0, y0], [x1, y1]]) assert.ok(Math.abs(radius(x, y) - brandMark.rOut) < 0.02)
    for (const [x, y] of [[x2, y2], [x3, y3]]) assert.ok(Math.abs(radius(x, y) - brandMark.rIn) < 0.02)
    const span = PROPORTIONS[index] * 360 - GAP
    const a0 = degrees(x0, y0)
    const a1 = degrees(x1, y1)
    assert.ok(Math.abs(a0 - ((start + GAP / 2) % 360)) < 0.2, `wedge ${index} start`)
    assert.ok(Math.abs(((a1 - a0 + 360) % 360) - span) < 0.2, `wedge ${index} span`)
    assert.ok(Math.abs(degrees(x3, y3) - a0) < 0.3 && Math.abs(degrees(x2, y2) - a1) < 0.3, 'inner edge matches outer edge')
    assert.equal(large1, large2)
    assert.equal(Number(large1), span > 180 ? 1 : 0)
    edges.push([a0, a1])
    start += PROPORTIONS[index] * 360
  })
  edges.forEach(([, end], index) => {
    const next = edges[(index + 1) % edges.length][0]
    assert.ok(Math.abs(((next - end + 360) % 360) - GAP) < 0.3, 'consistent gap between wedges')
  })
})

test('brandMark is the same data buildWedges produces', () => {
  assert.deepEqual(brandMark.wedges, buildWedges())
  assert.ok(brandMark.rIn > 0 && brandMark.rIn < brandMark.rOut && brandMark.rOut < 100)
})

test('markSVG honors any size and stays well-formed', () => {
  const rng = mulberry32(SEED)
  for (let i = 0; i < 100; i++) {
    const size = 1 + Math.floor(rng() * 4096)
    const svg = markSVG(size)
    assert.ok(svg.startsWith('<svg ') && svg.endsWith('</svg>'))
    assert.ok(svg.includes(`width="${size}" height="${size}"`))
    assert.equal(svg.match(/<path /g).length, PROPORTIONS.length)
    assert.ok(!/NaN|undefined|Infinity/.test(svg))
    for (const color of PALETTE.wedges) assert.ok(svg.includes(`fill="${color}"`))
  }
  assert.ok(markSVG().includes('width="512"'))
})

test('appIconSVG draws a centered mark on the tile at any size', () => {
  const rng = mulberry32(SEED + 1)
  for (let i = 0; i < 50; i++) {
    const size = 16 + Math.floor(rng() * 2048)
    const svg = appIconSVG(size)
    assert.ok(svg.includes(`width="${size}" height="${size}"`))
    assert.ok(svg.includes('viewBox="0 0 1024 1024"'))
    assert.ok(svg.includes(`fill="${PALETTE.bg}"`))
    assert.equal(svg.match(/<path /g).length, PROPORTIONS.length)
    assert.equal(svg.match(/<svg/g).length, 1)
    assert.equal(svg.match(/<\/svg>/g).length, 1)
    assert.ok(!/NaN|undefined|Infinity/.test(svg))
    const scale = Number(/scale\(([\d.]+)\)/.exec(svg)[1])
    assert.ok(scale > 0 && scale * brandMark.rOut * 2 < 824, 'mark fits inside the tile')
  }
})
