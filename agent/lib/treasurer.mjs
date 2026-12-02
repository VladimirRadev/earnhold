// The agent's money decisions, always inside the vault mandate. Every refusal is recorded with its rule.
import { ContractFunctionRevertedError, formatUnits, hexToString, stringToHex } from 'viem'
import { abi, send } from './chain.mjs'

const MIN_TICKET = 50_000n // 0.05 USDC
const COST_PER_NOTE = 20_000n // 0.02 USDC compute bill per note sold
const usd = (x) => formatUnits(x, 6)
const rule = (b32) => hexToString(b32, { size: 32 }).replace(/\0+$/, '')

export function ruleOf(err) {
  const r = err?.walk?.((e) => e instanceof ContractFunctionRevertedError)
  return r?.data?.errorName === 'MandateViolation' ? rule(r.data.args[0]) : null
}

export async function runTreasurer(c, d, { notes, notesSold }) {
  const V = { address: d.vault, abi: abi.vault }
  const read = (functionName, args = []) => c.pub.readContract({ ...V, functionName, args })
  const receipts = []
  const decisions = []
  const attempt = async (action, request) => {
    try {
      await c.pub.simulateContract({ ...request, account: c.wallet.account })
    } catch (e) {
      const r = ruleOf(e)
      if (!r) throw e
      decisions.push({ type: 'Refused', action, rule: r })
      return null
    }
    const receipt = await send(c, request)
    receipts.push(receipt)
    return receipt
  }

  // 1. Book new revenue through the waterfall.
  const balance = await c.pub.readContract({ address: d.usdc, abi: abi.erc20, functionName: 'balanceOf', args: [d.vault] })
  if (balance > (await read('booked'))) await attempt('sync', { ...V, functionName: 'sync' })

  // 2. Operating costs come first: the compute bill for the notes just sold, paid from the reserve.
  if (notesSold > 0) {
    const bill = COST_PER_NOTE * BigInt(notesSold)
    const r = await attempt(`pay ${usd(bill)} USDC compute bill`, {
      ...V, functionName: 'payExpense', args: [d.vendor, bill, stringToHex('compute', { size: 32 })],
    })
    if (r) decisions.push({ type: 'Expense', usdc: usd(bill), payee: d.vendor })
  }

  // 3. Invest the investable bucket by research score, inside the mandate.
  const m = await read('mandate')
  const ranked = notes.filter((n) => n.opinion.tradeable && n.opinion.score >= 1).sort((a, b) => b.opinion.score - a.opinion.score)
  if (!ranked.length) decisions.push({ type: 'Hold', reason: 'no stock scores +1 or more with a fresh price' })
  for (const n of ranked) {
    const stock = d.stockList.find((s) => s.ticker === n.ticker)
    const [, investable] = await read('buckets')
    if (investable < MIN_TICKET) { decisions.push({ type: 'Hold', reason: `investable ${usd(investable)} USDC is below the 0.05 minimum ticket` }); break }
    // First wish: a full-size trade into this idea. The contract decides whether it is allowed.
    let amount = investable < m.maxTradeUsdc ? investable : m.maxTradeUsdc
    const [ok, why] = await read('checkInvest', [stock.mirrorToken, amount])
    if (!ok) {
      decisions.push({ type: 'Refused', action: `invest ${usd(amount)} USDC in ${n.ticker}`, rule: rule(why), source: 'checkInvest' })
      const [portfolio, value, cfg] = await Promise.all([read('portfolioValue'), read('valueOf', [stock.mirrorToken]), read('stockConfig', [stock.mirrorToken])])
      const room = (portfolio * BigInt(cfg[1])) / 10_000n - value
      amount = room > 0n ? (room * 99n) / 100n : 0n
      if (amount > investable) amount = investable
      if (amount > m.maxTradeUsdc) amount = m.maxTradeUsdc
      if (amount < MIN_TICKET) { decisions.push({ type: 'Skip', ticker: n.ticker, reason: 'no room under the weight cap' }); continue }
      const [ok2, why2] = await read('checkInvest', [stock.mirrorToken, amount])
      if (!ok2) { decisions.push({ type: 'Refused', action: `invest ${usd(amount)} USDC in ${n.ticker}`, rule: rule(why2), source: 'checkInvest' }); continue }
    }
    const [units] = await c.pub.readContract({ address: d.desk, abi: abi.desk, functionName: 'quoteBuy', args: [stock.mirrorToken, amount] })
    const r = await attempt(`invest ${usd(amount)} USDC in ${n.ticker}`, { ...V, functionName: 'invest', args: [stock.mirrorToken, amount, (units * 995n) / 1000n] })
    if (r) decisions.push({ type: 'Invested', ticker: n.ticker, usdc: usd(amount), score: n.opinion.score, noteHash: n.hash })
  }
  return { receipts, decisions }
}
