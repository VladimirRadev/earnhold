// Copies each Coinbase NAV round from Base mainnet to its testnet mirror oracle, only when it changed.
import { abi, send } from './chain.mjs'
import { feedAbi } from './research.mjs'

export async function runKeeper(c, d, log = console.log) {
  const receipts = []
  // A round can carry a mainnet timestamp a few seconds ahead of the testnet clock; the oracle rejects
  // rounds from the future, so such a round waits for the next cycle.
  const now = (await c.pub.getBlock()).timestamp
  for (const s of d.stockList) {
    try {
      const [roundId, answer, , updatedAt] = await c.mainnet.readContract({ address: s.mainnetFeed, abi: feedAbi, functionName: 'latestRoundData' })
      const mirrored = await c.pub.readContract({ address: s.oracle, abi: abi.oracle, functionName: 'updatedAt' })
      if (updatedAt <= mirrored) continue
      if (updatedAt > now) { log(`keeper: ${s.ticker} round is ${updatedAt - now}s ahead of the testnet clock, next cycle`); continue }
      receipts.push(await send(c, { address: s.oracle, abi: abi.oracle, functionName: 'push', args: [roundId, answer, updatedAt] }))
    } catch (e) {
      log(`keeper: ${s.ticker} not mirrored: ${e.shortMessage ?? e.message}`)
    }
  }
  return receipts
}
