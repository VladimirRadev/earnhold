// A customer agent: pays for research over x402 with hard spend rules applied before anything is signed.
import { wrapFetchWithPayment, x402Client, decodePaymentResponseHeader } from '@x402/fetch'
import { ExactEvmScheme } from '@x402/evm/exact/client'
import { NETWORK } from './seller.mjs'

const USDC = '0x036CbD53842c5426634e7929541eC2318f3dCF7e'

export async function buyNotes({ baseUrl, tickers, account, payTo, sessionCap = 1_000_000n }) {
  let spent = 0n
  const client = x402Client.fromConfig({
    schemes: [{ network: NETWORK, client: new ExactEvmScheme(account) }],
    spendControls: { maxAmountPerPayment: '$0.50' },
    policies: [(_v, reqs) => reqs.filter((r) => r.payTo.toLowerCase() === payTo.toLowerCase())], // pay only the vault
  })
  client.onBeforePaymentCreation(async ({ selectedRequirements: r }) => {
    if (r.network !== NETWORK || r.asset.toLowerCase() !== USDC.toLowerCase()) return { abort: true, reason: 'wrong network or asset' }
    if (spent + BigInt(r.amount) > sessionCap) return { abort: true, reason: 'session spend cap' }
    spent += BigInt(r.amount)
  })
  const pay = wrapFetchWithPayment(fetch, client)
  const bought = []
  for (const ticker of tickers) {
    // Stop at the first refusal or failure, but keep what was already paid for.
    try {
      const res = await pay(`${baseUrl}/research/${ticker}`)
      if (!res.ok) {
        const pr = res.headers.get('PAYMENT-RESPONSE') // why a settlement failed, e.g. the facilitator has no gas
        throw new Error(`research ${ticker}: HTTP ${res.status} ${pr ? decodePaymentResponseHeader(pr).errorReason : await res.text()}`)
      }
      const note = await res.json()
      const settle = decodePaymentResponseHeader(res.headers.get('PAYMENT-RESPONSE'))
      bought.push({ ticker, note, paymentTx: settle.transaction, payer: settle.payer ?? account.address })
    } catch (e) {
      return { bought, error: `${ticker}: ${e.shortMessage ?? e.message}` }
    }
  }
  return { bought, error: null }
}
