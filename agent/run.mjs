// Runs one Earnhold cycle on Base Sepolia (or the chain at RPC_URL). See lib/cycle.mjs.
import { clients, env, loadAccount, loadDeployment } from './lib/chain.mjs'
import { runCycle } from './lib/cycle.mjs'

const agent = loadAccount('agent')
const c = clients(agent)
const { decisions } = await runCycle({
  d: loadDeployment(),
  c,
  kc: c,
  buyer: loadAccount('buyer'),
  activityOut: env.activityOut,
  perCycle: Number(process.env.NOTES_PER_CYCLE ?? 2),
  invoice: BigInt(Math.round(Number(process.env.INVOICE_USDC ?? 0) * 1e6)), // demo: a one-off bill that drains the reserve
  log: (...a) => console.log(new Date().toISOString(), ...a),
})
const failed = decisions.filter((x) => x.type === 'Failed').length
if (failed) console.log(`::warning::${failed} step(s) of this cycle failed; see the decisions in activity.json`)
