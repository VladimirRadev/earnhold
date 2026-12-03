#!/usr/bin/env bash
# DISCLOSED DEMO STRESS. Sets a flagged simulated price (pushSimulated, emits Simulated) on the oracle of every stock
# the vault holds, or clears it. Owner key only.
#   scripts/shock.sh <drop-percent|clear> [rpc] [deployment.json] [command...]
# The rpc defaults to the local fork (http://127.0.0.1:8545, as started by fork-e2e.sh). The live testnet needs LIVE=1.
# With a command, the shock is set, the command runs, and the shock is cleared afterwards even if the command fails.
# Without one, a shock stays active and the script says so loudly.
set -euo pipefail
cd "$(dirname "$0")/.."
ACTION=$1; RPC=${2:-http://127.0.0.1:8545}; DEP=${3:-deployments/base-sepolia.json}
shift $(( $# < 3 ? $# : 3 ))
case "$RPC" in
  http://127.0.0.1:*|http://localhost:*) ;;
  *) [ "${LIVE:-0}" = 1 ] || { echo "refusing: $RPC is not a local fork. Set LIVE=1 to shock the live testnet (disclosed demo only)." >&2; exit 1; } ;;
esac
PK=$(python3 -c "import json,os; print(json.load(open(os.path.expanduser('~/.config/hackathons/base-stocks-deployer.json')))['private_key'])")
VAULT=$(python3 -c "import json; print(json.load(open('$DEP'))['vault'])")
stocks() { python3 -c "import json; [print(t, v['token'], v['oracle']) for t, v in json.load(open('$DEP'))['stocks'].items()]"; }
txof() { python3 -c "import json,sys; print(json.load(sys.stdin)['transactionHash'])"; }

clear_all() {
  stocks | while read -r T TOKEN ORACLE; do
    [ "$(cast call "$ORACLE" 'simulated()(bool)' --rpc-url "$RPC")" = true ] || continue
    echo "$T cleared $(cast send "$ORACLE" 'clearSimulated()' --private-key "$PK" --rpc-url "$RPC" --json | txof)"
  done
}

if [ "$ACTION" = clear ]; then clear_all; exit 0; fi

SHOCKED=$(stocks | while read -r T TOKEN ORACLE; do
  [ "$(cast call "$TOKEN" 'balanceOf(address)(uint256)' "$VAULT" --rpc-url "$RPC" | cut -d' ' -f1)" != 0 ] || continue
  A=$(cast call "$ORACLE" 'answer()(int256)' --rpc-url "$RPC" | cut -d' ' -f1)
  P=$(( A * (100 - ACTION) / 100 ))
  echo "$T simulated $A -> $P (-$ACTION %) $(cast send "$ORACLE" 'pushSimulated(int256)' "$P" --private-key "$PK" --rpc-url "$RPC" --json | txof)" >&2
  echo "$T"
done)
[ -n "$SHOCKED" ] || { echo "the vault holds no stock: nothing shocked" >&2; exit 0; }

if [ $# -gt 0 ]; then
  trap clear_all EXIT
  "$@"
else
  cat >&2 <<EOF
!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
!! DEMO SHOCK ACTIVE on $RPC for: $(echo $SHOCKED)
!! These oracles now report a simulated price (flagged onchain: Simulated event).
!! Clear it now:  scripts/shock.sh clear $RPC $DEP
!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!
EOF
fi
