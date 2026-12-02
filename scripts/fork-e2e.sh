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

for who in deployer agent; do cast rpc anvil_setBalance "$(key $who address)" 0xDE0B6B3A7640000 --rpc-url $RPC >/dev/null; done
# Fork only: give the customer 20 test USDC by writing FiatToken's balance slot (mapping at slot 9).
BUYER=$(key buyer address)
cast rpc anvil_setStorageAt $USDC "$(cast index address "$BUYER" 9)" "$(cast to-uint256 20000000)" --rpc-url $RPC >/dev/null
echo "buyer USDC on fork: $(cast call $USDC 'balanceOf(address)(uint256)' "$BUYER" --rpc-url $RPC)"

FOUNDRY_BROADCAST="$OUT/broadcast" DEPLOY_OUT=deployments/fork.json AGENT=$(key agent address) VENDOR=$(key vendor address) \
  forge script script/Deploy.s.sol --rpc-url $RPC --private-key "$(key deployer private_key)" --broadcast --slow --non-interactive >"$OUT/deploy.log" 2>&1 \
  || { tail -20 "$OUT/deploy.log"; exit 1; }
cp deployments/fork.json "$OUT/deployment.json"
VAULT=$(python3 -c "import json; print(json.load(open('$OUT/deployment.json'))['vault'])")
cast send "$VAULT" 'attestEligibleNonUS()' --private-key "$(key deployer private_key)" --rpc-url $RPC >/dev/null
echo "deployed on fork: vault $VAULT (attested)"

for n in $(seq 1 "$CYCLES"); do
  echo "--- cycle $n"
  RPC_URL=$RPC DEPLOYMENT="$OUT/deployment.json" FACILITATOR=local ACTIVITY_OUT="$OUT/activity.json" node agent/run.mjs
done
echo "vault USDC: $(cast call $USDC 'balanceOf(address)(uint256)' "$VAULT" --rpc-url $RPC)"
echo "buckets (reserve, investable, retained, debt): $(cast call "$VAULT" 'buckets()(uint256,uint256,uint256,uint256)' --rpc-url $RPC | tr '\n' ' ')"
echo "output: $OUT"
