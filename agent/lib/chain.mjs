// Shared chain setup: deployment addresses, keys, viem clients, ABIs.
import { readFileSync, existsSync } from 'node:fs'
import { homedir } from 'node:os'
import { join, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'
import { createPublicClient, createWalletClient, http, erc20Abi } from 'viem'
import { privateKeyToAccount } from 'viem/accounts'
import { base, baseSepolia } from 'viem/chains'
import { Attribution } from 'ox/erc8021'

export const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..', '..')
const json = (p) => JSON.parse(readFileSync(p, 'utf8'))

export const abi = {
  vault: json(join(ROOT, 'agent/abi/EarnholdVault.json')),
  desk: json(join(ROOT, 'agent/abi/MockStockDesk.json')),
  oracle: json(join(ROOT, 'agent/abi/NavMirrorOracle.json')),
  pool: json(join(ROOT, 'agent/abi/CreditPool.json')),
  erc20: erc20Abi,
}

export const env = {
  rpcUrl: process.env.RPC_URL ?? 'https://sepolia.base.org',
  // eth_getLogs: sepolia.base.org allows only 200-block ranges (0.2 s blocks), this one 50,000; a fork serves its own.
  logsRpcUrl: process.env.LOGS_RPC_URL ?? process.env.RPC_URL ?? 'https://base-sepolia-rpc.publicnode.com',
  mainnetRpcUrl: process.env.MAINNET_RPC_URL ?? 'https://mainnet.base.org',
  deployment: process.env.DEPLOYMENT ?? join(ROOT, 'deployments/base-sepolia.json'),
  activityOut: process.env.ACTIVITY_OUT ?? join(ROOT, 'docs/activity.json'),
  // "local": the seller verifies and settles in-process, the agent key pays the gas. A URL (https://x402.org/facilitator)
  // uses a public facilitator; on 3 Dec 2026 that one had no Base Sepolia ETH and every settlement failed.
  facilitator: process.env.FACILITATOR ?? 'local',
  port: Number(process.env.PORT ?? 4021),
  priceUsd: process.env.NOTE_PRICE ?? '$0.25',
}

/** Deployment JSON plus the stock config, joined by ticker. */
export function loadDeployment(path = env.deployment) {
  const d = json(path)
  const cfg = json(join(ROOT, 'config/stocks.json')).stocks
  d.stockList = cfg.map((s) => ({ ...s, mirrorToken: d.stocks[s.ticker].token, oracle: d.stocks[s.ticker].oracle }))
  return d
}

/** A key from env (CI secrets: AGENT_KEY, BUYER_KEY, ...) or ~/.config/hackathons/base-stocks-<name>.json (0600). */
export function loadAccount(name) {
  const fromEnv = process.env[`${name.toUpperCase()}_KEY`]
  if (fromEnv) return privateKeyToAccount(fromEnv)
  const file = join(homedir(), '.config/hackathons', `base-stocks-${name}.json`)
  if (!existsSync(file)) throw new Error(`no key for ${name}: set ${name.toUpperCase()}_KEY or create ${file}`)
  return privateKeyToAccount(json(file).private_key)
}

export function clients(account) {
  const transport = http(env.rpcUrl)
  const chain = baseSepolia
  return {
    pub: createPublicClient({ chain, transport }),
    wallet: account ? createWalletClient({ chain, transport, account }) : null,
    mainnet: createPublicClient({ chain: base, transport: http(env.mainnetRpcUrl), batch: { multicall: true } }),
    logs: createPublicClient({ chain, transport: http(env.logsRpcUrl) }),
  }
}

// ERC-8021 attribution: every agent transaction carries its Base Builder Code (config/builder-code.json).
const codeFile = join(ROOT, 'config/builder-code.json')
export const builderCode = existsSync(codeFile) ? json(codeFile).builderCode : null
export const builderSuffix = builderCode ? Attribution.toDataSuffix({ codes: [builderCode] }) : undefined

/** Sends a contract write with the Builder Code suffix, waits for the receipt, throws on revert.
 *  An error after broadcast carries `txHash`, so the caller can still record the transaction. */
export async function send(c, request) {
  const dataSuffix = builderSuffix
  const hash = await c.wallet.writeContract({ ...request, dataSuffix })
  let receipt
  try {
    receipt = await c.pub.waitForTransactionReceipt({ hash })
  } catch (e) {
    throw Object.assign(e, { txHash: hash })
  }
  if (receipt.status !== 'success') throw Object.assign(new Error(`reverted: ${hash}`), { txHash: hash })
  return receipt
}
