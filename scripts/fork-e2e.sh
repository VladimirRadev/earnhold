#!/usr/bin/env bash
# End-to-end run on a local fork of Base Sepolia: deploy, attest, then N agent cycles with real x402 payments
# settled by an in-process facilitator. Nothing touches the live chain. Usage: scripts/fork-e2e.sh [cycles] [outdir]
set -euo pipefail
cd "$(dirname "$0")/.."
CYCLES=${1:-2}
OUT=${2:-$(mktemp -d)}
RPC=http://127.0.0.1:8545
USDC=0x036CbD53842c5426634e7929541eC2318f3dCF7e
key() { python3 -c "import json,os; print(json.load(open(os.path.expanduser('~/.config/hackathons/base-stocks-$1.json')))['$2'])"; }

anvil --fork-url https://sepolia.base.org --hardfork base:Denim --port 8545 --silent &
ANVIL=$!
trap 'kill $ANVIL 2>/dev/null' EXIT
for i in $(seq 1 60); do cast chain-id --rpc-url $RPC >/dev/null 2>&1 && break; sleep 1; done

for who in deployer agent keeper; do cast rpc anvil_setBalance "$(key $who address)" 0xDE0B6B3A7640000 --rpc-url $RPC >/dev/null; done
# Fork only: give the customer 20 test USDC by writing FiatToken's balance slot (mapping at slot 9).
BUYER=$(key buyer address)
cast rpc anvil_setStorageAt $USDC "$(cast index address "$BUYER" 9)" "$(cast to-uint256 20000000)" --rpc-url $RPC >/dev/null
echo "buyer USDC on fork: $(cast call $USDC 'balanceOf(address)(uint256)' "$BUYER" --rpc-url $RPC)"

# The live desk, oracles and B20 mirrors exist on the fork already: exercise the same upgrade path used live.
cp deployments/base-sepolia.json deployments/fork.json
FOUNDRY_BROADCAST="$OUT/broadcast" DEPLOY_OUT=deployments/fork.json AGENT=$(key agent address) KEEPER=$(key keeper address) VENDOR=$(key vendor address) \
  forge script script/Deploy.s.sol --sig "upgradeVault()" --rpc-url $RPC --private-key "$(key deployer private_key)" --broadcast --slow --non-interactive >"$OUT/deploy.log" 2>&1 \
  || { tail -20 "$OUT/deploy.log"; exit 1; }
cp deployments/fork.json "$OUT/deployment.json"
POOL=$(python3 -c "import json; print(json.load(open('$OUT/deployment.json'))['creditPool'])")
cast rpc anvil_setStorageAt $USDC "$(cast index address "$POOL" 9)" "$(cast to-uint256 10000000)" --rpc-url $RPC >/dev/null
VAULT=$(python3 -c "import json; print(json.load(open('$OUT/deployment.json'))['vault'])")
cast send "$VAULT" 'attestEligibleNonUS()' --private-key "$(key deployer private_key)" --rpc-url $RPC >/dev/null
echo "deployed on fork: vault $VAULT (attested)"

for n in $(seq 1 "$CYCLES"); do
  echo "--- cycle $n"
  RPC_URL=$RPC DEPLOYMENT="$OUT/deployment.json" FACILITATOR=local ACTIVITY_OUT="$OUT/activity.json" node agent/run.mjs
done
if [ "${STRESS:-0}" = 1 ]; then
  run() { RPC_URL=$RPC DEPLOYMENT="$OUT/deployment.json" FACILITATOR=local ACTIVITY_OUT="$OUT/activity.json" node agent/run.mjs; }
  echo "--- stress 1: no customers, a 0.45 USDC invoice drains the reserve below its floor"
  NOTES_PER_CYCLE=0 INVOICE_USDC=0.45 run
  echo "--- stress 2: disclosed price shock of -40 % on held stocks"
  scripts/shock.sh 40 $RPC "$OUT/deployment.json"
  NOTES_PER_CYCLE=0 run
  scripts/shock.sh clear $RPC "$OUT/deployment.json"
fi
echo "vault USDC: $(cast call $USDC 'balanceOf(address)(uint256)' "$VAULT" --rpc-url $RPC)"
echo "buckets (reserve, investable, retained, debt): $(cast call "$VAULT" 'buckets()(uint256,uint256,uint256,uint256)' --rpc-url $RPC | tr '\n' ' ')"
echo "output: $OUT"
