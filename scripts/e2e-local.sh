#!/usr/bin/env bash
# PaySure Invoice — local end-to-end run against anvil (Shanghai hardfork).
#
# Covers: deploy → merchant registers payee name → invoice #1 paid the standard way
# (approve + pay) → invoice #2 paid gaslessly (agent signs EIP-3009, relayer submits)
# → invoice #3 refused by the agent (over its MAX_SPEND budget) → invoice #4 refused
# by the on-chain spending cap.
#
# Uses anvil's PUBLIC test accounts only. Never point this at a real network.
set -u
export PATH="$PATH:/home/hatch/.foundry/bin:/usr/local/bin"

RPC=http://127.0.0.1:8545
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# anvil's well-known public test accounts (local chains only).
DEPLOYER=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
MERCHANT=0x70997970C51812dc3A010C7d01b50e0d17dc79C8
# Local anvil only: export these from anvil's printed test accounts before running.
# NEVER put a real key in this file or in the repo.
MERCHANT_KEY=${MERCHANT_KEY:-}
PAYER=0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC
PAYER_KEY=${PAYER_KEY:-}
RELAYER_KEY=${RELAYER_KEY:-}

PASS=0; FAIL=0
ok()   { echo "  PASS: $1"; PASS=$((PASS+1)); }
bad()  { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
step() { echo; echo "== $1"; }

# --- anvil ---
ANVIL_PID=""
if ! cast chain-id --rpc-url $RPC >/dev/null 2>&1; then
  anvil --hardfork shanghai --port 8545 >/tmp/paysure-anvil.log 2>&1 &
  ANVIL_PID=$!
  for i in $(seq 1 20); do cast chain-id --rpc-url $RPC >/dev/null 2>&1 && break; sleep 0.5; done
fi
trap '[ -n "$ANVIL_PID" ] && kill $ANVIL_PID 2>/dev/null; [ -n "${RELAYER_PID:-}" ] && kill $RELAYER_PID 2>/dev/null' EXIT

step "Deploy MockUSD8 + PaySureInvoice"
cd "$ROOT/contracts"
forge script script/DeployLocal.s.sol --rpc-url $RPC --broadcast --unlocked --sender $DEPLOYER >/tmp/paysure-deploy.log 2>&1
TOKEN=$(python3 -c "import json;d=json.load(open('broadcast/DeployLocal.s.sol/31337/run-latest.json'));print([t['contractAddress'] for t in d['transactions'] if t['contractName']=='MockUSD8'][0])")
PAYSURE=$(python3 -c "import json;d=json.load(open('broadcast/DeployLocal.s.sol/31337/run-latest.json'));print([t['contractAddress'] for t in d['transactions'] if t['contractName']=='PaySureInvoice'][0])")
echo "  MockUSD8=$TOKEN PaySureInvoice=$PAYSURE"
[ -n "$TOKEN" ] && [ -n "$PAYSURE" ] && ok "deployed" || bad "deploy failed (see /tmp/paysure-deploy.log)"

cd "$ROOT/scripts"
cat > .env <<EOF
RPC_URL=$RPC
PAYSURE_ADDRESS=$PAYSURE
MERCHANT_KEY=$MERCHANT_KEY
AGENT_KEY=$PAYER_KEY
RELAYER_KEY=$RELAYER_KEY
PORT=8787
EOF

step "Fund the payer with 1,000 mock tUSD8"
cast send $TOKEN "mint(address,uint256)" $PAYER 1000000000 --private-key $PAYER_KEY --rpc-url $RPC >/dev/null
BAL=$(cast call $TOKEN "balanceOf(address)(uint256)" $PAYER --rpc-url $RPC)
[ "$BAL" = "1000000000 [1e9]" ] && ok "payer funded" || bad "funding: $BAL"

step "Invoice #1 (25.5 tUSD8) — merchant registers name + creates"
OUT=$(NAME="Alice Freelance" AMOUNT=25.5 MEMO="Logo design" pnpm --silent create-invoice 2>/dev/null)
INV1=$(echo "$OUT" | grep '^INVOICE_ID=' | cut -d= -f2)
echo "$OUT" | grep -E "Registered|INVOICE_ID" | sed 's/^/  /'
[ -n "$INV1" ] && ok "invoice #1 created: $INV1" || bad "invoice #1 creation"

step "Read invoice #1 (Confirmation of Payee)"
INVOICE_ID=$INV1 pnpm --silent read-invoice 2>/dev/null | sed 's/^/  /'
INVOICE_ID=$INV1 pnpm --silent read-invoice 2>/dev/null | grep -q 'registered name "Alice Freelance"' \
  && ok "payee name verified on-chain" || bad "payee name check"

step "Pay invoice #1 the standard way (approve + pay)"
cast send $TOKEN "approve(address,uint256)" $PAYSURE 25500000 --private-key $PAYER_KEY --rpc-url $RPC >/dev/null
cast send $PAYSURE "pay(bytes32)" $INV1 --private-key $PAYER_KEY --rpc-url $RPC >/dev/null
MBAL=$(cast call $TOKEN "balanceOf(address)(uint256)" $MERCHANT --rpc-url $RPC)
[ "$MBAL" = "25500000 [2.55e7]" ] && ok "merchant received exactly 25.5" || bad "merchant balance: $MBAL"
INVOICE_ID=$INV1 pnpm --silent read-invoice 2>/dev/null | grep -q "Status:   PAID" && ok "invoice #1 marked PAID" || bad "invoice #1 status"

step "Invoice #2 (10 tUSD8, designated payer = agent) — gasless via relayer"
OUT=$(AMOUNT=10 PAYER=$PAYER MEMO="Consulting" pnpm --silent create-invoice 2>/dev/null)
INV2=$(echo "$OUT" | grep '^INVOICE_ID=' | cut -d= -f2)
[ -n "$INV2" ] && ok "invoice #2 created: $INV2" || bad "invoice #2 creation"
(PORT=8787 pnpm --silent relayer >/tmp/paysure-relayer.log 2>&1 & echo $! > /tmp/paysure-relayer.pid)
RELAYER_PID=$(cat /tmp/paysure-relayer.pid)
for i in $(seq 1 30); do curl -s http://127.0.0.1:8787/relay >/dev/null 2>&1 && break; sleep 0.5; done
curl -s http://127.0.0.1:8787/relay | sed 's/^/  relayer: /'
PAYER_GAS_BEFORE=$(cast balance $PAYER --rpc-url $RPC)
OUT=$(INVOICE_ID=$INV2 MAX_SPEND=50 RELAYER_URL=http://127.0.0.1:8787 pnpm --silent agent-pay 2>&1)
echo "$OUT" | sed 's/^/  /'
echo "$OUT" | grep -q "PAID via relayer" && ok "gasless payment submitted by relayer" || bad "gasless payment"
MBAL=$(cast call $TOKEN "balanceOf(address)(uint256)" $MERCHANT --rpc-url $RPC)
[ "$MBAL" = "35500000 [3.55e7]" ] && ok "merchant balance now 35.5 (25.5 + 10)" || bad "merchant balance: $MBAL"
PAYER_GAS_AFTER=$(cast balance $PAYER --rpc-url $RPC)
[ "$PAYER_GAS_BEFORE" = "$PAYER_GAS_AFTER" ] && ok "payer spent 0 native gas (gasless)" || bad "payer gas changed"

step "Invoice #3 (75 tUSD8) — agent must refuse: over MAX_SPEND=50"
OUT=$(AMOUNT=75 pnpm --silent create-invoice 2>/dev/null)
INV3=$(echo "$OUT" | grep '^INVOICE_ID=' | cut -d= -f2)
OUT=$(INVOICE_ID=$INV3 MAX_SPEND=50 RELAYER_URL=http://127.0.0.1:8787 pnpm --silent agent-pay 2>&1)
echo "$OUT" | grep REFUSED | sed 's/^/  /'
echo "$OUT" | grep -q "REFUSED: amount 75 exceeds this run's MAX_SPEND 50" && ok "agent refused over-budget payment" || bad "agent budget refusal"

step "Invoice #4 (10 tUSD8) — agent must refuse: on-chain cap (spent 35.5, cap 40)"
cast send $PAYSURE "setSpendingCap(uint256)" 40000000 --private-key $PAYER_KEY --rpc-url $RPC >/dev/null
OUT=$(AMOUNT=10 pnpm --silent create-invoice 2>/dev/null)
INV4=$(echo "$OUT" | grep '^INVOICE_ID=' | cut -d= -f2)
OUT=$(INVOICE_ID=$INV4 MAX_SPEND=50 pnpm --silent agent-pay 2>&1)
echo "$OUT" | grep REFUSED | sed 's/^/  /'
echo "$OUT" | grep -q "REFUSED: on-chain spending cap would be exceeded" && ok "agent refused over-cap payment" || bad "agent cap refusal"

echo
echo "== E2E summary: $PASS passed, $FAIL failed"
[ "$FAIL" = "0" ]
