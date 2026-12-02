// Earnhold research: a stock note built by fixed rules from free public sources. No LLM.
// Same inputs give the same note and the same hash, so a buyer can audit what they paid for.
import { keccak256, toBytes } from 'viem'

export const COINBASE_API = 'https://api.coinbase.com/v1/tokenized-stocks?page_size=500'
export const DEX_API = 'https://api.dexscreener.com/latest/dex/tokens/'
const ROUNDS = 24 // NAV feed history window (rounds)

export const feedAbi = [
  { type: 'function', name: 'latestRoundData', stateMutability: 'view', inputs: [], outputs: [
    { name: 'roundId', type: 'uint80' }, { name: 'answer', type: 'int256' }, { name: 'startedAt', type: 'uint256' },
    { name: 'updatedAt', type: 'uint256' }, { name: 'answeredInRound', type: 'uint80' }] },
  { type: 'function', name: 'getRoundData', stateMutability: 'view', inputs: [{ name: 'roundId', type: 'uint80' }], outputs: [
    { name: 'roundId', type: 'uint80' }, { name: 'answer', type: 'int256' }, { name: 'startedAt', type: 'uint256' },
    { name: 'updatedAt', type: 'uint256' }, { name: 'answeredInRound', type: 'uint80' }] },
]

/** Fetches every input for one stock. `coinbaseList` may be passed to share one API call across stocks. */
export async function fetchInputs(stock, { mainnet, coinbaseList, fetchFn = fetch, now = new Date() }) {
  const list = coinbaseList ?? (await fetchCoinbaseList(fetchFn))
  const coinbase = list.find((t) => t.contract_address.toLowerCase() === stock.mainnetToken.toLowerCase()) ?? null

  const latest = await mainnet.readContract({ address: stock.mainnetFeed, abi: feedAbi, functionName: 'latestRoundData' })
  const ids = Array.from({ length: ROUNDS }, (_, k) => latest[0] - BigInt(k + 1)).filter((id) => id > 0n)
  const past = await mainnet.multicall({
    allowFailure: true,
    contracts: ids.map((id) => ({ address: stock.mainnetFeed, abi: feedAbi, functionName: 'getRoundData', args: [id] })),
  })
  const rounds = [latest, ...past.filter((r) => r.status === 'success').map((r) => r.result)]
    .map((r) => ({ roundId: r[0].toString(), answer: Number(r[1]) / 1e8, updatedAt: Number(r[3]) }))
    .filter((r) => r.answer > 0)

  const dexRes = await fetchFn(DEX_API + stock.mainnetToken)
  const dex = dexRes.ok ? await dexRes.json() : { pairs: [] }
  return { coinbase, rounds, dexPairs: dex.pairs ?? [], fetchedAt: now.toISOString() }
}

export async function fetchCoinbaseList(fetchFn = fetch) {
  const res = await fetchFn(COINBASE_API)
  if (!res.ok) throw new Error(`Coinbase tokenized-stocks API ${res.status}`)
  return (await res.json()).tokens
}

/** Pure: turns fetched inputs into a note. Every number in it traces back to `inputs`. */
export function buildNote(stock, inputs) {
  const { coinbase, rounds, dexPairs, fetchedAt } = inputs
  const nowSec = Math.floor(Date.parse(fetchedAt) / 1000)
  const sources = [
    { source: 'coinbase-tokenized-stocks-api', url: COINBASE_API, fetchedAt },
    { source: 'chainlink-nav-feed-base-mainnet', url: `https://basescan.org/address/${stock.mainnetFeed}`, fetchedAt },
    { source: 'dexscreener', url: DEX_API + stock.mainnetToken, fetchedAt },
  ]
  const facts = []
  const risks = []
  const cannotMeet = []
  let score = 0
  const reasons = []

  const nav = rounds[0]
  const ageH = nav ? (nowSec - nav.updatedAt) / 3600 : Infinity
  if (nav) {
    facts.push({ text: `NAV ${nav.answer.toFixed(2)} USD per token, updated ${ageH.toFixed(1)} h before this note`, value: nav.answer, source: 1 })
  } else {
    cannotMeet.push('no NAV price available from the Chainlink feed')
  }
  if (coinbase) {
    facts.push({ text: `Multiplier ${coinbase.multiplier} share(s) per token`, value: Number(coinbase.multiplier), source: 0 })
    if (coinbase.total_supply) facts.push({ text: `Token supply ${Number(coinbase.total_supply).toFixed(2)}`, value: Number(coinbase.total_supply), source: 0 })
    if (coinbase.paused_features?.length) risks.push(`issuer has paused: ${coinbase.paused_features.join(', ')}`)
  }

  const tradeable = ageH <= 26
  if (!tradeable) risks.push('NAV feed is frozen (market closed or corporate action): no trades until it updates')

  if (rounds.length >= 3) {
    const oldest = rounds[rounds.length - 1]
    const change = nav.answer / oldest.answer - 1
    const spanH = (nav.updatedAt - oldest.updatedAt) / 3600
    facts.push({ text: `NAV change over the last ${rounds.length} feed updates (${spanH.toFixed(0)} h): ${pct(change)}`, value: round4(change), source: 1 })
    const moves = rounds.slice(0, -1).map((r, i) => Math.log(r.answer / rounds[i + 1].answer))
    const typical = Math.sqrt(moves.reduce((s, m) => s + m * m, 0) / moves.length)
    facts.push({ text: `Typical move per feed update: ${pct(typical)}`, value: round4(typical), source: 1 })
    if (change >= 0.02) { score += 1; reasons.push(`momentum: NAV up ${pct(change)} over the window`) }
    if (change <= -0.02) { score -= 1; reasons.push(`momentum: NAV down ${pct(change)} over the window`) }
    if (typical >= 0.015) risks.push(`volatile: typical move ${pct(typical)} per update`)
  }

  const pair = dexPairs
    .filter((p) => p.chainId === 'base' && p.baseToken?.address?.toLowerCase() === stock.mainnetToken.toLowerCase())
    .sort((a, b) => (b.liquidity?.usd ?? 0) - (a.liquidity?.usd ?? 0))[0]
  if (pair) {
    const dexPrice = Number(pair.priceUsd)
    const liq = pair.liquidity?.usd ?? 0
    facts.push({ text: `Deepest DEX pool: ${pair.dexId} ${pair.baseToken.symbol}/${pair.quoteToken.symbol}, price ${dexPrice.toFixed(2)} USD, liquidity ${usd(liq)}, 24 h volume ${usd(pair.volume?.h24 ?? 0)}`, value: dexPrice, source: 2 })
    if (nav) {
      const premium = dexPrice / nav.answer - 1
      facts.push({ text: `DEX price vs NAV: ${pct(premium)}`, value: round4(premium), source: 2 })
      if (premium >= 0.01) { score -= 1; reasons.push(`DEX trades ${pct(premium)} above NAV: buying there overpays`) }
      if (premium <= -0.01) { score += 1; reasons.push(`DEX trades ${pct(premium)} below NAV: a discount`) }
    }
    if (liq < 50_000) cannotMeet.push(`DEX liquidity ${usd(liq)} is below the 50,000 USD guardrail`)
  } else {
    cannotMeet.push('no DEX pool found on Base for this token')
  }

  if (cannotMeet.length) score = Math.min(score, 0)
  score = Math.max(-2, Math.min(2, score))
  if (!reasons.length) reasons.push('no rule fired: neutral')

  const note = {
    id: `${stock.ticker}-${fetchedAt}`,
    ticker: stock.ticker,
    token: { mainnet: stock.mainnetToken, testnetMirror: stock.mirrorToken ?? null },
    generatedAt: fetchedAt,
    method: 'Fixed rules, no LLM: momentum ±2 % over 24 NAV updates (±1), DEX premium ±1 % vs NAV (∓1), liquidity guardrail 50,000 USD, frozen feed after 26 h.',
    inputs: sources,
    facts,
    assumptions: [
      'NAV is Coinbase\'s total-return value per token (share price × multiplier), not a live bid or ask.',
      'DEX prices trade 24/7 and can drift from NAV outside US market hours.',
      'Past feed movement says nothing certain about future prices.',
    ],
    opinion: { score, label: LABELS[score], tradeable, reasons },
    risks,
    cannotMeet,
    disclaimer: 'Educational research, not investment advice. Not for US persons. Tokenized stocks give economic exposure only, no shareholder or voting rights.',
  }
  note.hash = hashNote(note)
  return note
}

const LABELS = { '-2': 'avoid', '-1': 'reduce', 0: 'hold', 1: 'accumulate within cap', 2: 'accumulate' }

export function hashNote(note) {
  const { hash, ...rest } = note
  return keccak256(toBytes(canonical(rest)))
}

function canonical(v) {
  if (Array.isArray(v)) return `[${v.map(canonical).join(',')}]`
  if (v && typeof v === 'object') return `{${Object.keys(v).sort().map((k) => `${JSON.stringify(k)}:${canonical(v[k])}`).join(',')}}`
  return JSON.stringify(v)
}

const pct = (x) => `${(x * 100).toFixed(2)} %`
const usd = (x) => `${Math.round(x).toLocaleString('en-US')} USD`
const round4 = (x) => Math.round(x * 1e4) / 1e4
