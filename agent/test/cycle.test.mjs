import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtempSync, readFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { ContractFunctionRevertedError, encodeErrorResult } from 'viem'
import { abi } from '../lib/chain.mjs'
import { runTreasurer } from '../lib/treasurer.mjs'
import { runCycle } from '../lib/cycle.mjs'

const a = (n) => `0x${n.toString(16).padStart(40, '0')}`
const hash = (n) => `0x${n.toString(16).padStart(64, '0')}`
const d = {
  chainId: 84532, vault: a(0xaa), usdc: a(0xbb), desk: a(0xcc), vendor: a(0xdd), creditPool: a(0xee), deployedAtBlock: 100,
  stocks: { NVDA: { token: a(1), oracle: a(2) } },
  stockList: [{ ticker: 'NVDA', mirrorToken: a(1), oracle: a(2) }],
}
const note = { ticker: 'NVDA', hash: hash(9), opinion: { score: 1, label: 'accumulate within cap', tradeable: true } }

/** A chain double: reads come from a table (an Error value throws), writes get sequential hashes. */
function fakeChain({ reads = {}, simulateFails = {}, sendFails = {} } = {}) {
  let n = 0
  const sent = []
  return {
    sent,
    pub: {
      readContract: async ({ functionName }) => {
        const v = reads[functionName]
        if (v === undefined) throw new Error(`RPC down (${functionName})`)
        if (v instanceof Error) throw v
        return v
      },
      simulateContract: async ({ functionName }) => { if (simulateFails[functionName]) throw simulateFails[functionName]() },
      waitForTransactionReceipt: async ({ hash: h }) => ({ status: 'success', transactionHash: h, blockNumber: 7n, logs: [] }),
      getBlock: async () => ({ timestamp: 1_800_000_000n }),
    },
    wallet: {
      account: { address: a(0x1c) },
      writeContract: async ({ functionName }) => {
        if (sendFails[functionName]) throw new Error(`send ${functionName}: nonce too low`)
        sent.push(functionName)
        return hash(++n)
      },
    },
  }
}

const reads = {
  balanceOf: 1_000_000n, booked: 0n, collateralValue: 1_000_000n, ltvBps: 0n,
  mandate: { reserveFloor: 600_000n, reserveTarget: 1_000_000n, maxBorrowLtvBps: 3000, deleverageLtvBps: 4500, maxTradeUsdc: 500_000n },
  buckets: [100_000n, 200_000n, 0n, 0n],
  checkInvest: [true, `0x${'00'.repeat(32)}`],
  quoteBuy: [1000n, 0n],
}
const noLiquidity = () => new ContractFunctionRevertedError({
  abi: abi.pool, functionName: 'borrow', data: encodeErrorResult({ abi: abi.pool, errorName: 'NoLiquidity', args: [0n, 297_000n] }),
})

test('an empty credit pool (NoLiquidity) is recorded and the treasurer goes on to invest', async () => {
  const c = fakeChain({ reads, simulateFails: { borrow: noLiquidity } })
  const t = await runTreasurer(c, d, { notes: [note], notesSold: 1 })
  assert.deepEqual(c.sent, ['sync', 'payExpense', 'invest'])
  assert.equal(t.receipts.length, 3)
  const failed = t.decisions.find((x) => x.type === 'Failed')
  assert.match(failed.action, /^borrow/)
  assert.match(failed.error, /NoLiquidity/)
  assert.ok(t.decisions.some((x) => x.type === 'Invested'))
})

test('a failed send is recorded and the treasurer goes on', async () => {
  const c = fakeChain({ reads: { ...reads, buckets: [700_000n, 200_000n, 0n, 0n] }, sendFails: { payExpense: true } })
  const t = await runTreasurer(c, d, { notes: [note], notesSold: 1 })
  assert.deepEqual(c.sent, ['sync', 'invest'])
  assert.match(t.decisions.find((x) => x.type === 'Failed').error, /nonce too low/)
})

test('an unexpected failure ends the treasurer cleanly and keeps the transactions already sent', async () => {
  const c = fakeChain({ reads: { ...reads, mandate: new Error('RPC down') } })
  const receipts = []
  const t = await runTreasurer(c, d, { notes: [note], notesSold: 0, receipts })
  assert.deepEqual(c.sent, ['sync'])
  assert.equal(receipts.length, 1) // the caller's array holds it even if the treasurer had thrown
  assert.deepEqual(t.decisions.at(-1), { type: 'Failed', action: 'treasurer', error: 'RPC down' })
})

test('a cycle whose every step fails still writes its record with every transaction already sent', async () => {
  const out = join(mkdtempSync(join(tmpdir(), 'earnhold-')), 'activity.json')
  const c = fakeChain() // every read fails: no snapshot, but the file is still written
  await runCycle({
    d, c, kc: c, buyer: { address: a(0xb0) }, activityOut: out, perCycle: 1, log: () => {},
    logs: { getBlockNumber: async () => { throw new Error('logs RPC down') } },
    keeper: async (_c, _d, _log, receipts) => { receipts.push({ transactionHash: hash(1), blockNumber: 5n, logs: [] }) },
    research: async () => { throw new Error('Coinbase API down') },
    sell: async () => { throw new Error('facilitator down') },
    treasurer: async (_c, _d, { receipts }) => {
      receipts.push({ transactionHash: hash(2), blockNumber: 6n, logs: [] })
      throw new Error('boom')
    },
  })
  const cycle = JSON.parse(readFileSync(out, 'utf8')).cycles.at(-1)
  assert.deepEqual(cycle.txs, [hash(1), hash(2)])
  assert.deepEqual(cycle.decisions.filter((x) => x.type === 'Failed').map((x) => x.action), ['research', 'sales', 'treasurer', 'demo shock scan'])
  assert.equal(cycle.buckets, null)
})

test('prices are copied with the separate keeper key, money moves with the agent key', async () => {
  const out = join(mkdtempSync(join(tmpdir(), 'earnhold-')), 'activity.json')
  const c = fakeChain({ reads })
  const kc = { wallet: { account: { address: a(0x7c) } } }
  const seen = {}
  await runCycle({
    d, c, kc, buyer: { address: a(0xb0) }, activityOut: out, perCycle: 0, log: () => {},
    logs: { getBlockNumber: async () => 0n },
    keeper: async (k) => { seen.keeper = k },
    research: async () => [],
    treasurer: async (t) => { seen.treasurer = t },
  })
  assert.equal(seen.keeper, kc)
  assert.equal(seen.treasurer, c)
  const { contracts } = JSON.parse(readFileSync(out, 'utf8'))
  assert.equal(contracts.keeper, a(0x7c))
})

test('demo shocks sent by the owner are read from the chain logs, once, so the dashboard labels them', async () => {
  const out = join(mkdtempSync(join(tmpdir(), 'earnhold-')), 'activity.json')
  const c = fakeChain({ reads })
  const shock = { eventName: 'Simulated', address: a(2), transactionHash: hash(0x51), blockNumber: 60_000n, logIndex: 0, args: { answer: 9_000_000_000n, at: 1_800_000_000n } }
  const ranges = []
  const logs = {
    getBlockNumber: async () => 120_000n,
    getLogs: async ({ address, fromBlock, toBlock }) => {
      assert.deepEqual(address, [a(2)]) // only the stock oracles
      ranges.push([fromBlock, toBlock])
      return fromBlock <= shock.blockNumber && shock.blockNumber <= toBlock ? [shock] : []
    },
  }
  const cycle = () => runCycle({
    d, c, kc: c, logs, buyer: { address: a(0xb0) }, activityOut: out, perCycle: 0, log: () => {},
    keeper: async () => {}, research: async () => [], treasurer: async () => {},
  })
  await cycle()
  assert.deepEqual(ranges, [[101n, 50_100n], [50_101n, 100_100n], [100_101n, 120_000n]]) // from deployment, 50,000-block pages
  await cycle() // the next cycle starts where this one stopped
  assert.equal(ranges.length, 3)
  const act = JSON.parse(readFileSync(out, 'utf8'))
  const ev = act.events.filter((e) => e.type === 'Simulated')
  assert.equal(ev.length, 1)
  assert.deepEqual({ tx: ev[0].tx, block: ev[0].block, contract: ev[0].contract, answer: ev[0].data.answer }, { tx: hash(0x51), block: 60_000, contract: a(2), answer: '9000000000' })
  assert.equal(act.shockLogsScannedTo, 120_000)
})

test('demo settings are disclosed in the record: MIN_SCORE buys hold-rated stocks, INVOICE_USDC drains the reserve', async () => {
  const hold = { ...note, opinion: { ...note.opinion, score: 0, label: 'hold' } }
  const quiet = { ...reads, buckets: [700_000n, 200_000n, 0n, 0n] }
  const normal = fakeChain({ reads: quiet })
  await runTreasurer(normal, d, { notes: [hold], notesSold: 0 })
  assert.ok(!normal.sent.includes('invest')) // the rule: only +1 or better
  const demo = fakeChain({ reads: quiet })
  const t = await runTreasurer(demo, d, { notes: [hold], notesSold: 0, minScore: 0, invoice: 450_000n })
  assert.ok(demo.sent.includes('invest'))
  assert.match(t.decisions.find((x) => x.type === 'Invested').demo, /MIN_SCORE=0/)
  assert.match(t.decisions.find((x) => x.memo === 'invoice').demo, /INVOICE_USDC/)
})
