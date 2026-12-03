// The paid research API: GET /research/:ticker costs NOTE_PRICE in USDC over x402, paid straight into the vault.
import express from 'express'
import { createWalletClient, http, publicActions } from 'viem'
import { baseSepolia } from 'viem/chains'
import { paymentMiddleware, x402ResourceServer } from '@x402/express'
import { ExactEvmScheme } from '@x402/evm/exact/server'
import { HTTPFacilitatorClient } from '@x402/core/server'
import { x402Facilitator } from '@x402/core/facilitator'
import { registerExactEvmScheme } from '@x402/evm/exact/facilitator'
import { toFacilitatorEvmSigner } from '@x402/evm'
import { env } from './chain.mjs'
import { buildNote, fetchInputs } from './research.mjs'

export const NETWORK = 'eip155:84532'

/** In-process facilitator (official x402 packages): verifies the buyer's EIP-3009 signature and settles it onchain
 *  with `account` paying the gas. Used live and on forks. */
function localFacilitator(account) {
  const wallet = createWalletClient({ account, chain: baseSepolia, transport: http(env.rpcUrl) }).extend(publicActions)
  const f = registerExactEvmScheme(new x402Facilitator(), {
    signer: toFacilitatorEvmSigner(Object.assign(wallet, { address: account.address })),
    networks: NETWORK,
  })
  return { verify: (p, r) => f.verify(p, r), settle: (p, r) => f.settle(p, r), getSupported: async () => f.getSupported() }
}

export async function startSeller({ deployment, mainnet, facilitatorAccount, port = env.port, onSale = () => {} }) {
  const facilitator = env.facilitator === 'local' ? localFacilitator(facilitatorAccount) : new HTTPFacilitatorClient({ url: env.facilitator })
  const resourceServer = new x402ResourceServer(facilitator).register(NETWORK, new ExactEvmScheme())
  const stocks = Object.fromEntries(deployment.stockList.map((s) => [s.ticker, s]))
  const app = express()

  app.get('/catalog', (_req, res) => res.json({
    product: 'Earnhold research note: sourced facts, assumptions and a rule-based opinion. No LLM.',
    price: env.priceUsd, network: NETWORK, payTo: deployment.vault, tickers: Object.keys(stocks),
    disclaimer: 'Educational research, not investment advice. Not for US persons.',
  }))
  app.use(paymentMiddleware({
    'GET /research/:ticker': {
      accepts: [{ scheme: 'exact', price: env.priceUsd, network: NETWORK, payTo: deployment.vault, maxTimeoutSeconds: 120 }],
      description: 'Earnhold stock research note (fixed rules, sourced)',
      mimeType: 'application/json',
    },
  }, resourceServer))
  app.get('/research/:ticker', async (req, res) => {
    const stock = stocks[req.params.ticker.toUpperCase()]
    if (!stock) return res.status(404).json({ error: 'unknown ticker' }) // 4xx: the payment is not settled
    try {
      const note = buildNote(stock, await fetchInputs(stock, { mainnet }))
      onSale(note)
      res.json(note)
    } catch (e) {
      res.status(503).json({ error: `research sources unavailable: ${e.shortMessage ?? e.message}` })
    }
  })

  const server = await new Promise((resolve) => { const s = app.listen(port, '127.0.0.1', () => resolve(s)) })
  return { url: `http://127.0.0.1:${server.address().port}`, close: () => new Promise((r) => server.close(r)) }
}
