import { test } from 'node:test'
import assert from 'node:assert/strict'
import { buildNote, hashNote } from '../lib/research.mjs'

const stock = { ticker: 'NVDA', mainnetToken: '0xb20000000000000000000078ee7ce2fE4908108C', mainnetFeed: '0x04689a41629776563E6822F76f2e57D148d28513' }
const t0 = Date.parse('2026-12-03T15:00:00Z') / 1000
const rounds = (prices, ageSec = 600) => prices.map((p, i) => ({ roundId: String(100 - i), answer: p, updatedAt: t0 - ageSec - i * 3600 }))
const pair = (price, liq) => ({ chainId: 'base', dexId: 'aerodrome', baseToken: { address: stock.mainnetToken, symbol: 'NVDAc' }, quoteToken: { symbol: 'USDC' }, priceUsd: String(price), liquidity: { usd: liq }, volume: { h24: 1e6 } })
const inputs = (over) => ({ coinbase: { multiplier: 1.0005, total_supply: 1234.5 }, rounds: rounds([153, 152, 151, 150]), dexPairs: [pair(153.1, 400_000)], fetchedAt: '2026-12-03T15:00:00.000Z', ...over })

test('momentum up and DEX at NAV: accumulate within cap', () => {
  const n = buildNote(stock, inputs())
  assert.equal(n.opinion.score, 1)
  assert.equal(n.opinion.label, 'accumulate within cap')
  assert.equal(n.opinion.tradeable, true)
  assert.deepEqual(n.cannotMeet, [])
  assert.ok(n.facts.every((f) => Number.isInteger(f.source)))
})

test('DEX premium cancels momentum', () => {
  const n = buildNote(stock, inputs({ dexPairs: [pair(155, 400_000)] }))
  assert.equal(n.opinion.score, 0)
  assert.match(n.opinion.reasons.join(' '), /above NAV/)
})

test('thin pool cannot be recommended', () => {
  const n = buildNote(stock, inputs({ dexPairs: [pair(140, 10_000)] })) // discount would be +1, guardrail clamps to 0
  assert.equal(n.opinion.score, 0)
  assert.match(n.cannotMeet[0], /below the 50,000 USD guardrail/)
})

test('frozen feed is flagged as not tradeable', () => {
  const n = buildNote(stock, inputs({ rounds: rounds([150, 150, 150], 30 * 3600) }))
  assert.equal(n.opinion.tradeable, false)
  assert.match(n.risks.join(' '), /frozen/)
})

test('deterministic hash over the canonical note', () => {
  const a = buildNote(stock, inputs())
  const b = buildNote(stock, inputs())
  assert.equal(a.hash, b.hash)
  assert.equal(hashNote(a), a.hash)
  assert.notEqual(buildNote(stock, inputs({ dexPairs: [pair(150, 400_000)] })).hash, a.hash)
})
