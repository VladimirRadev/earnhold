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

/** A short reason for the record: the decoded custom error (e.g. NoLiquidity(0, 297000)) or the message. */
export function reasonOf(err) {
  const r = err?.walk?.((e) => e instanceof ContractFunctionRevertedError)
  if (r?.data?.errorName) return `${r.data.errorName}(${(r.data.args ?? []).join(', ')})`
  return err?.shortMessage ?? err?.message ?? String(err)
}

// Errors of the contracts the vault calls, so their reverts decode by name.
const calleeErrors = [...abi.pool, ...abi.desk].filter((x) => x.type === 'error')

/** Pass `receipts` / `decisions` arrays to keep everything already sent even if this function fails.
 *  Demo settings, disclosed on every decision they cause: `invoice` (a one-off bill that drains the reserve) and
 *  `minScore` below 1 (buys stocks the research rates below +1). */
export async function runTreasurer(c, d, { notes, notesSold, invoice = 0n, minScore = 1, receipts = [], decisions = [] }) {
  const V = { address: d.vault, abi: abi.vault }
  const read = (functionName, args = []) => c.pub.readContract({ ...V, functionName, args })
  // Every revert or send failure is recorded and the treasurer moves on to its next step.
  const attempt = async (action, request) => {
    try {
      await c.pub.simulateContract({ ...request, abi: [...request.abi, ...calleeErrors], account: c.wallet.account })
    } catch (e) {
      const r = ruleOf(e)
      decisions.push(r ? { type: 'Refused', action, rule: r } : { type: 'Failed', action, error: reasonOf(e) })
      return null
    }
    try {
      const receipt = await send(c, request)
      receipts.push(receipt)
      return receipt
    } catch (e) {
      decisions.push({ type: 'Failed', action, error: reasonOf(e), ...(e.txHash && { tx: e.txHash }) })
      return null
    }
  }
  try {
    await steps()
  } catch (e) {
    decisions.push({ type: 'Failed', action: 'treasurer', error: reasonOf(e) })
  }
  return { receipts, decisions }

  async function steps() {
    // 1. Book new revenue through the waterfall.
    const balance = await c.pub.readContract({ address: d.usdc, abi: abi.erc20, functionName: 'balanceOf', args: [d.vault] })
    if (balance > (await read('booked'))) await attempt('sync', { ...V, functionName: 'sync' })

    // 2. Operating costs come first: the compute bill for the notes just sold (and any invoice), from the reserve.
    const bills = [
      ['compute', COST_PER_NOTE * BigInt(notesSold)],
      ['invoice', invoice],
    ].filter(([, amount]) => amount > 0n)
    for (const [memo, bill] of bills) {
      const r = await attempt(`pay ${usd(bill)} USDC ${memo} bill`, {
        ...V, functionName: 'payExpense', args: [d.vendor, bill, stringToHex(memo, { size: 32 })],
      })
      if (r) decisions.push({ type: 'Expense', usdc: usd(bill), memo, payee: d.vendor, ...(memo === 'invoice' && { demo: 'INVOICE_USDC: a one-off bill that drains the reserve' }) })
    }

    const m = await read('mandate')
    let deleveraged = false
    if (d.creditPool) {
      // 3. Working capital: a reserve below its floor is refilled on credit, inside the borrow LTV.
      const [reserve, , , debt] = await read('buckets')
      if (reserve < m.reserveFloor) {
        const collateral = await read('collateralValue')
        const room = (collateral * BigInt(m.maxBorrowLtvBps)) / 10_000n - debt
        let amount = m.reserveTarget - reserve
        if (room < amount) amount = room > 0n ? (room * 99n) / 100n : 0n
        if (amount >= 10_000n) {
          const r = await attempt(`borrow ${usd(amount)} USDC against the stocks`, { ...V, functionName: 'borrow', args: [amount] })
          if (r) decisions.push({ type: 'Borrowed', usdc: usd(amount), reason: `reserve ${usd(reserve)} below the ${usd(m.reserveFloor)} floor` })
        } else {
          decisions.push({ type: 'Hold', reason: `reserve ${usd(reserve)} is below the floor but the stocks support no more credit` })
        }
      }

      // 4. Collateral drop: above the deleverage LTV, sell the largest holding just enough to get back under it.
      const ltv = await read('ltvBps')
      if (ltv > BigInt(m.deleverageLtvBps)) {
        const [, , , debtNow] = await read('buckets')
        const collateral = await read('collateralValue')
        const target = BigInt(m.deleverageLtvBps) - 500n
        const need = (debtNow * 10_000n - target * collateral) / (10_000n - target) // repay R: (D-R)/(C-R) = target
        const held = await Promise.all(d.stockList.map(async (s) => ({ s, h: await read('holding', [s.mirrorToken]) })))
        const big = held.sort((a, b) => (b.h[2] > a.h[2] ? 1 : -1))[0]
        const [perToken] = await c.pub.readContract({ address: d.desk, abi: abi.desk, functionName: 'quoteSell', args: [big.s.mirrorToken, 100_000_000n] })
        let units = (need * 100_000_000n) / perToken + 1n
        if (units > big.h[0]) units = big.h[0]
        const [out] = await c.pub.readContract({ address: d.desk, abi: abi.desk, functionName: 'quoteSell', args: [big.s.mirrorToken, units] })
        const r = await attempt(`sell ${big.s.ticker} to repay debt`, { ...V, functionName: 'divest', args: [big.s.mirrorToken, units, (out * 995n) / 1000n] })
        deleveraged = Boolean(r)
        if (r) decisions.push({ type: 'Deleveraged', ticker: big.s.ticker, usdc: usd(out), reason: `LTV ${Number(ltv) / 100} % above the ${m.deleverageLtvBps / 100} % level` })
      }
      // Debt is repaid by the revenue waterfall and by stock sales; the investable bucket stays earmarked for stocks.
    }

    // 5. Invest the investable bucket by research score, inside the mandate.
    // After a forced reduction the agent waits a cycle instead of buying back at the same price.
    const ranked = deleveraged ? [] : notes.filter((n) => n.opinion.tradeable && n.opinion.score >= minScore).sort((a, b) => b.opinion.score - a.opinion.score)
    const demo = minScore < 1 ? { demo: `MIN_SCORE=${minScore}: buys stocks the research rates below +1` } : {}
    if (deleveraged) decisions.push({ type: 'Hold', reason: 'deleveraged this cycle: no new purchases until the next cycle' })
    else if (!ranked.length) decisions.push({ type: 'Hold', reason: `no stock scores ${minScore > 0 ? '+' : ''}${minScore} or more with a fresh price` })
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
      if (r) decisions.push({ type: 'Invested', ticker: n.ticker, usdc: usd(amount), score: n.opinion.score, noteHash: n.hash, ...demo })
    }
  }
}
