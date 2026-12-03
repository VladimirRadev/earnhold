// One Earnhold cycle: mirror prices, research, sell notes over x402, then let the treasurer act.
// Appends everything it did to the public history file (docs/activity.json) that the dashboard reads.
// A failing step is recorded and the cycle goes on; the history is written in every case, with every
// transaction already sent.
import { readFileSync, writeFileSync, existsSync, mkdirSync } from 'node:fs'
import { dirname } from 'node:path'
import { formatUnits, hexToString, parseEventLogs } from 'viem'
import { abi, builderCode } from './chain.mjs'
import { runKeeper } from './keeper.mjs'
import { startSeller } from './seller.mjs'
import { buyNotes } from './buyer.mjs'
import { runTreasurer, reasonOf } from './treasurer.mjs'
import { buildNote, fetchCoinbaseList, fetchInputs } from './research.mjs'

/** The agent's own view of every stock (free sources, no LLM). */
export async function researchAll(c, d) {
  const coinbaseList = await fetchCoinbaseList()
  const notes = []
  for (const s of d.stockList) notes.push(buildNote(s, await fetchInputs(s, { mainnet: c.mainnet, coinbaseList })))
  return notes
}

/** A customer agent buys notes over x402 from a seller started for this cycle; each payment settles into the vault. */
export async function sellNotes({ c, d, tickers, buyer, facilitatorAccount }) {
  const seller = await startSeller({ deployment: d, mainnet: c.mainnet, facilitatorAccount })
  try {
    return await buyNotes({ baseUrl: seller.url, tickers, account: buyer, payTo: d.vault })
  } finally {
    await seller.close()
  }
}

const SHOCK_PAGE = 50_000n // blocks per eth_getLogs call (env.logsRpcUrl's limit)
const shockEvents = abi.oracle.filter((x) => x.type === 'event' && (x.name === 'Simulated' || x.name === 'SimulationCleared'))

/** Demo shocks are sent by the owner (scripts/shock.sh), not by the agent, so they are read from the chain logs.
 *  `scan.from` advances page by page, so a failure keeps what was read and the next cycle resumes there. */
export async function scanShocks(logs, d, scan) {
  const latest = await logs.getBlockNumber()
  while (scan.from <= latest) {
    const to = scan.from + SHOCK_PAGE - 1n < latest ? scan.from + SHOCK_PAGE - 1n : latest
    scan.found.push(...(await logs.getLogs({ address: d.stockList.map((s) => s.oracle), events: shockEvents, fromBlock: scan.from, toBlock: to })))
    scan.from = to + 1n
  }
}

const plain = (v) => {
  if (typeof v === 'bigint') return v.toString()
  if (typeof v === 'string' && /^0x[0-9a-f]{64}$/i.test(v) && /^0x(?:[2-7][0-9a-f])+0+$/i.test(v)) return hexToString(v, { size: 32 }).replace(/\0+$/, '')
  if (Array.isArray(v)) return v.map(plain)
  if (v && typeof v === 'object') return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, plain(x)]))
  return v
}

/**
 * c: agent clients (treasurer, facilitator for fork runs); kc: keeper clients (price copies only).
 * keeper / research / sell / treasurer are injectable for tests.
 */
export async function runCycle({
  d, c, kc, buyer, activityOut, perCycle = 1, invoice = 0n, minScore = 1, log = console.log, logs = c.logs,
  keeper = runKeeper, research = researchAll, sell = sellNotes, treasurer = runTreasurer,
}) {
  const activity = existsSync(activityOut) ? JSON.parse(readFileSync(activityOut, 'utf8')) : { events: [], notes: [], cycles: [] }
  const receipts = []
  const decisions = []
  const sales = []
  const scan = { from: BigInt(activity.shockLogsScannedTo ?? d.deployedAtBlock) + 1n, found: [] }
  let notes = []
  const step = async (action, fn) => {
    try {
      return await fn()
    } catch (e) {
      decisions.push({ type: 'Failed', action, error: reasonOf(e) })
      log(`${action} failed: ${reasonOf(e)}`)
    }
  }

  try {
    // 1. Keeper: copy fresh mainnet NAV rounds to the testnet mirrors.
    await step('keeper', () => keeper(kc, d, log, receipts))
    log(`keeper: ${receipts.length} price update(s)`)

    // 2. Research every stock.
    notes = (await step('research', () => research(c, d))) ?? []
    log('research:', notes.map((n) => `${n.ticker} ${n.opinion.score >= 0 ? '+' : ''}${n.opinion.score}`).join(', '))

    // 3. Sales: whatever was paid is kept even when a later purchase or confirmation fails.
    await step('sales', async () => {
      const tickers = Array.from({ length: perCycle }, (_, i) => d.stockList[(activity.cycles.length * perCycle + i) % d.stockList.length].ticker)
      if (!tickers.length) return
      const r = await sell({ c, d, tickers, buyer, facilitatorAccount: c.wallet.account })
      if (r.error) decisions.push({ type: 'SaleStopped', reason: r.error })
      for (const s of r.bought) {
        const sale = { ticker: s.ticker, tx: s.paymentTx, r: null, amount: null, note: s.note }
        sales.push(sale)
        try {
          sale.r = await c.pub.waitForTransactionReceipt({ hash: s.paymentTx })
          const [paid] = parseEventLogs({ abi: abi.erc20, eventName: 'Transfer', logs: sale.r.logs }).filter((e) => e.args.to.toLowerCase() === d.vault.toLowerCase())
          sale.amount = paid?.args.value ?? 0n
        } catch (e) {
          decisions.push({ type: 'Failed', action: `confirm ${s.ticker} payment`, error: reasonOf(e), tx: s.paymentTx })
        }
      }
    })
    log(`sales: ${sales.map((s) => `${s.ticker} ${s.amount == null ? '?' : formatUnits(s.amount, 6)} USDC ${s.tx}`).join(', ') || 'none'}`)

    // 4. Treasurer: book revenue, pay costs, invest inside the mandate.
    await step('treasurer', () => treasurer(c, d, { notes, notesSold: sales.length, invoice, minScore, receipts, decisions }))

    // 5. Demo shocks set by the owner since the last cycle, so the dashboard can label them.
    await step('demo shock scan', () => scanShocks(logs, d, scan))
    if (scan.found.length) log(`demo shock events: ${scan.found.map((l) => `${l.eventName} ${l.transactionHash}`).join(', ')}`)
  } finally {
    await record()
  }
  return { receipts, decisions, sales }

  // 6. History for the dashboard. Chain reads here are best effort; the file is written regardless.
  async function record() {
    for (const x of decisions) log('decision:', JSON.stringify(x))
    const times = new Map()
    const timeOf = async (bn) => {
      if (bn == null) return null
      if (!times.has(bn)) {
        times.set(bn, await c.pub.getBlock({ blockNumber: bn }).then((b) => new Date(Number(b.timestamp) * 1000).toISOString(), () => null))
      }
      return times.get(bn)
    }
    const eventAbi = [...abi.vault, ...abi.desk, ...abi.oracle].filter((x) => x.type === 'event')
    const fresh = []
    const add = async (ev, tx, bn) => fresh.push({ type: ev.eventName, tx, block: Number(bn), time: await timeOf(bn), contract: ev.address, data: plain(ev.args ?? {}) })
    for (const l of scan.found) await add(l, l.transactionHash, l.blockNumber)
    for (const r of receipts) {
      for (const ev of parseEventLogs({ abi: eventAbi, logs: r.logs })) await add(ev, r.transactionHash, r.blockNumber)
    }
    for (const s of sales) {
      const usdc = s.amount == null ? null : formatUnits(s.amount, 6)
      const block = s.r ? Number(s.r.blockNumber) : null
      fresh.push({ type: 'Payment', tx: s.tx, block, time: await timeOf(s.r?.blockNumber), contract: d.usdc, data: { ticker: s.ticker, usdc, payer: buyer.address, noteHash: s.note.hash } })
      activity.notes.push({ id: s.note.id, ticker: s.ticker, hash: s.note.hash, score: s.note.opinion.score, label: s.note.opinion.label, priceUsdc: usdc, buyer: buyer.address, paymentTx: s.tx })
    }
    activity.events.push(...fresh.sort((x, y) => (x.block ?? Infinity) - (y.block ?? Infinity)))
    activity.shockLogsScannedTo = Number(scan.from - 1n)
    const V = { address: d.vault, abi: abi.vault }
    const snapshot = await Promise.all(['buckets', 'ltvBps', 'portfolioValue'].map((functionName) => c.pub.readContract({ ...V, functionName })))
      .catch((e) => { log(`snapshot read failed: ${reasonOf(e)}`); return null })
    const [[reserve, investable, retained, debt], ltv, portfolio] = snapshot ?? [[]]
    const txs = [...new Set([...receipts.map((r) => r.transactionHash), ...sales.map((s) => s.tx), ...decisions.map((x) => x.tx)].filter(Boolean))]
    activity.cycles.push({
      at: new Date().toISOString(),
      vault: d.vault,
      sold: sales.map((s) => s.ticker),
      research: notes.map((n) => ({ ticker: n.ticker, score: n.opinion.score, label: n.opinion.label, tradeable: n.opinion.tradeable, hash: n.hash })),
      decisions,
      txs,
      buckets: snapshot ? { reserve: formatUnits(reserve, 6), investable: formatUnits(investable, 6), retained: formatUnits(retained, 6), debt: formatUnits(debt, 6) } : null,
      portfolioValue: snapshot ? formatUnits(portfolio, 6) : null,
      ltvPct: snapshot && ltv <= 10n ** 18n ? Number(ltv) / 100 : null,
    })
    activity.updatedAt = new Date().toISOString()
    activity.chainId = d.chainId
    activity.contracts = { vault: d.vault, desk: d.desk, creditPool: d.creditPool, usdc: d.usdc, owner: d.owner, agent: d.agent, keeper: kc.wallet?.account.address, vendor: d.vendor, builderCode, stocks: d.stocks }
    activity.events = activity.events.slice(-500)
    activity.notes = activity.notes.slice(-200)
    activity.cycles = activity.cycles.slice(-200)
    mkdirSync(dirname(activityOut), { recursive: true })
    writeFileSync(activityOut, JSON.stringify(activity, null, 1))
    log(`history: ${activity.events.length} events, ${activity.notes.length} notes, ${activity.cycles.length} cycles, ${txs.length} tx this cycle -> ${activityOut}`)
  }
}
