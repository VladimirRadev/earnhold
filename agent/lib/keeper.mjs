// Copies each Coinbase NAV round from Base mainnet to its testnet mirror oracle, only when it changed.
import { abi, send } from './chain.mjs'
import { feedAbi } from './research.mjs'

export async function runKeeper(c, d) {
  const receipts = []
  for (const s of d.stockList) {
    const [roundId, answer, , updatedAt] = await c.mainnet.readContract({ address: s.mainnetFeed, abi: feedAbi, functionName: 'latestRoundData' })
    const mirrored = await c.pub.readContract({ address: s.oracle, abi: abi.oracle, functionName: 'updatedAt' })
    if (updatedAt > mirrored) {
      receipts.push(await send(c, { address: s.oracle, abi: abi.oracle, functionName: 'push', args: [roundId, answer, updatedAt] }))
    }
  }
  return receipts
}
