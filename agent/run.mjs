// One Earnhold cycle: mirror prices, research, sell notes over x402, then let the treasurer act.
// Appends everything it did to the public history file (docs/activity.json) that the dashboard reads.
import { readFileSync, writeFileSync, existsSync, mkdirSync } from 'node:fs'
import { dirname } from 'node:path'
import { formatUnits, hexToString, parseEventLogs } from 'viem'
import { abi, builderCode, clients, env, loadAccount, loadDeployment } from './lib/chain.mjs'
import { runKeeper } from './lib/keeper.mjs'
import { startSeller } from './lib/seller.mjs'
import { buyNotes } from './lib/buyer.mjs'
import { runTreasurer } from './lib/treasurer.mjs'
import { buildNote, fetchCoinbaseList, fetchInputs } from './lib/research.mjs'

const d = loadDeployment()
const agent = loadAccount('agent')
const buyer = loadAccount('buyer')
const c = clients(agent)
const activity = existsSync(env.activityOut)
  ? JSON.parse(readFileSync(env.activityOut, 'utf8'))
  : { events: [], notes: [], cycles: [] }
const receipts = []
const decisions = []
const log = (...a) => console.log(new Date().toISOString(), ...a)

// 1. Keeper: copy fresh mainnet NAV rounds to the testnet mirrors.
receipts.push(...(await runKeeper(c, d)))
log(`keeper: ${receipts.length} price update(s)`)

// 2. Research every stock (the agent's own view; free sources, no LLM).
const coinbaseList = await fetchCoinbaseList()
const notes = []
for (const s of d.stockList) notes.push(buildNote(s, await fetchInputs(s, { mainnet: c.mainnet, coinbaseList })))
log('research:', notes.map((n) => `${n.ticker} ${n.opinion.score >= 0 ? '+' : ''}${n.opinion.score}`).join(', '))

// 3. A customer agent buys notes over x402; each payment settles USDC straight into the vault.
const perCycle = Number(process.env.NOTES_PER_CYCLE ?? 2)
const tickers = Array.from({ length: perCycle }, (_, i) => d.stockList[(activity.cycles.length * perCycle + i) % d.stockList.length].ticker)
const seller = await startSeller({ deployment: d, mainnet: c.mainnet, facilitatorAccount: agent })
let sold = []
try {
  const r = await buyNotes({ baseUrl: seller.url, tickers, account: buyer, payTo: d.vault })
  sold = r.bought
  if (r.error) decisions.push({ type: 'SaleStopped', reason: r.error })
} finally {
  await seller.close()
}
const sales = []
for (const s of sold) {
  const r = await c.pub.waitForTransactionReceipt({ hash: s.paymentTx })
  const [paid] = parseEventLogs({ abi: abi.erc20, eventName: 'Transfer', logs: r.logs }).filter((e) => e.args.to.toLowerCase() === d.vault.toLowerCase())
  sales.push({ ticker: s.ticker, r, amount: paid?.args.value ?? 0n, note: s.note })
}
log(`sales: ${sales.map((s) => `${s.ticker} ${formatUnits(s.amount, 6)} USDC ${s.r.transactionHash}`).join(', ') || 'none'}`)

// 4. Treasurer: book revenue, pay costs, invest inside the mandate.
const invoice = BigInt(Math.round(Number(process.env.INVOICE_USDC ?? 0) * 1e6)) // demo: a one-off bill that drains the reserve
const t = await runTreasurer(c, d, { notes, notesSold: sales.length, invoice })
receipts.push(...t.receipts)
decisions.push(...t.decisions)
for (const x of decisions) log('decision:', JSON.stringify(x))

// 5. History for the dashboard.
const times = new Map()
const timeOf = async (bn) => {
  if (!times.has(bn)) times.set(bn, new Date(Number((await c.pub.getBlock({ blockNumber: bn })).timestamp) * 1000).toISOString())
  return times.get(bn)
}
const plain = (v) => {
  if (typeof v === 'bigint') return v.toString()
  if (typeof v === 'string' && /^0x[0-9a-f]{64}$/i.test(v) && /^0x(?:[2-7][0-9a-f])+0+$/i.test(v)) return hexToString(v, { size: 32 }).replace(/\0+$/, '')
  if (Array.isArray(v)) return v.map(plain)
  if (v && typeof v === 'object') return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, plain(x)]))
  return v
}
const eventAbi = [...abi.vault, ...abi.desk, ...abi.oracle].filter((x) => x.type === 'event')
for (const r of receipts) {
  for (const ev of parseEventLogs({ abi: eventAbi, logs: r.logs })) {
    activity.events.push({ type: ev.eventName, tx: r.transactionHash, block: Number(r.blockNumber), time: await timeOf(r.blockNumber), contract: ev.address, data: plain(ev.args) })
  }
}
for (const s of sales) {
  const base = { tx: s.r.transactionHash, block: Number(s.r.blockNumber), time: await timeOf(s.r.blockNumber) }
  activity.events.push({ type: 'Payment', ...base, contract: d.usdc, data: { ticker: s.ticker, usdc: formatUnits(s.amount, 6), payer: buyer.address, noteHash: s.note.hash } })
  activity.notes.push({ id: s.note.id, ticker: s.ticker, hash: s.note.hash, score: s.note.opinion.score, label: s.note.opinion.label, priceUsdc: formatUnits(s.amount, 6), buyer: buyer.address, paymentTx: s.r.transactionHash })
}
const [reserve, investable, retained, debt] = await c.pub.readContract({ address: d.vault, abi: abi.vault, functionName: 'buckets' })
const ltv = await c.pub.readContract({ address: d.vault, abi: abi.vault, functionName: 'ltvBps' })
const portfolio = await c.pub.readContract({ address: d.vault, abi: abi.vault, functionName: 'portfolioValue' })
activity.cycles.push({
  at: new Date().toISOString(),
  vault: d.vault,
  sold: sales.map((s) => s.ticker),
  research: notes.map((n) => ({ ticker: n.ticker, score: n.opinion.score, label: n.opinion.label, tradeable: n.opinion.tradeable, hash: n.hash })),
  decisions,
  buckets: { reserve: formatUnits(reserve, 6), investable: formatUnits(investable, 6), retained: formatUnits(retained, 6), debt: formatUnits(debt, 6) },
  portfolioValue: formatUnits(portfolio, 6),
  ltvPct: ltv > 10n ** 18n ? null : Number(ltv) / 100,
})
activity.updatedAt = new Date().toISOString()
activity.chainId = d.chainId
activity.contracts = { vault: d.vault, desk: d.desk, creditPool: d.creditPool, usdc: d.usdc, owner: d.owner, agent: d.agent, vendor: d.vendor, builderCode, stocks: d.stocks }
activity.events = activity.events.slice(-500)
activity.notes = activity.notes.slice(-200)
activity.cycles = activity.cycles.slice(-200)
mkdirSync(dirname(env.activityOut), { recursive: true })
writeFileSync(env.activityOut, JSON.stringify(activity, null, 1))
log(`history: ${activity.events.length} events, ${activity.notes.length} notes, ${activity.cycles.length} cycles -> ${env.activityOut}`)
