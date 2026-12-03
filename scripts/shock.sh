#!/usr/bin/env bash
# DISCLOSED DEMO STRESS. Sets a flagged simulated price (pushSimulated, emits Simulated) on the oracle of every stock
# the vault holds, or clears it. Owner key only. Usage: scripts/shock.sh <drop-percent|clear> [rpc] [deployment.json]
set -euo pipefail
cd "$(dirname "$0")/.."
ACTION=$1; RPC=${2:-https://sepolia.base.org}; DEP=${3:-deployments/base-sepolia.json}
PK=$(python3 -c "import json,os; print(json.load(open(os.path.expanduser('~/.config/hackathons/base-stocks-deployer.json')))['private_key'])")
VAULT=$(python3 -c "import json; print(json.load(open('$DEP'))['vault'])")
python3 -c "import json; [print(t, v['token'], v['oracle']) for t, v in json.load(open('$DEP'))['stocks'].items()]" |
while read -r T TOKEN ORACLE; do
  if [ "$ACTION" = clear ]; then
    [ "$(cast call "$ORACLE" 'simulated()(bool)' --rpc-url "$RPC")" = true ] || continue
    TX=$(cast send "$ORACLE" 'clearSimulated()' --private-key "$PK" --rpc-url "$RPC" --json | python3 -c "import json,sys; print(json.load(sys.stdin)['transactionHash'])")
    echo "$T cleared $TX"
  else
    [ "$(cast call "$TOKEN" 'balanceOf(address)(uint256)' "$VAULT" --rpc-url "$RPC" | cut -d' ' -f1)" != 0 ] || continue
    A=$(cast call "$ORACLE" 'answer()(int256)' --rpc-url "$RPC" | cut -d' ' -f1)
    P=$(( A * (100 - ACTION) / 100 ))
    TX=$(cast send "$ORACLE" 'pushSimulated(int256)' "$P" --private-key "$PK" --rpc-url "$RPC" --json | python3 -c "import json,sys; print(json.load(sys.stdin)['transactionHash'])")
    echo "$T simulated $A -> $P (-$ACTION %) $TX"
  fi
done
