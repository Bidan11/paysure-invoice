# PaySure Invoice

On-chain invoices for **tUSD8 on Aevum Testnet (chain 44005)** — built for the
Aevum Builder Challenge #1 (QDay), Invoice Payments track, with a Confirmation-of-Payee
element and a capped agent payer (Native AI Assistants element).

An invoice fixes its payee and its **exact amount** on-chain at creation. Payment always
moves exactly that amount, in full, exactly once — closing the "pay any amount" hole of a
plain checkout contract. Payers can pay two ways: standard (approve + pay) or **gasless**
(EIP-3009 signed authorization submitted by a guarded relayer — the payer needs no tQDAY).

Safety controls: invoices expire at their due date; merchants can cancel unpaid invoices;
payers can set an on-chain lifetime spending cap that both payment paths enforce; the CLI
agent payer adds a per-run budget on top, so an agent can never overspend.

## Layout

- `contracts/` — Foundry project (Shanghai EVM target). `src/PaySureInvoice.sol`,
  unit tests in `test/`, deploy scripts in `script/` (local anvil + Aevum testnet).
- `shared/` — `@paysure/shared`: chain/token constants, contract ABI, EIP-3009 helpers.
- `scripts/` — TypeScript CLIs: `create-invoice`, `read-invoice`, the capped
  `agent-pay`, the guarded `relayer` service, and `e2e-local.sh` (full local run).
- `web/` — static web scaffold (no build step): connect wallet, register payee name,
  create invoices, verify the payee, pay standard or gasless, receipt links.

## Local end-to-end

```sh
cd scripts && pnpm install
./e2e-local.sh   # starts anvil (Shanghai), deploys, runs the full flow incl. gasless + refusals
```

## Status

Deployed on Aevum Testnet (chain 44005) on 2026-11-21 and tested end-to-end on-chain.
Contract: `0x6aB3Dd43757e10aD0fbd3e00e5a537a1557a6578`
([explorer](https://explorer-test.qday.info/address/0x6aB3Dd43757e10aD0fbd3e00e5a537a1557a6578)).
Invoice #1 (1.25 tUSD8) paid standard; invoice #2 (0.75 tUSD8) paid gaslessly via the
relayer (payer spent 0 tQDAY); merchant ended at exactly 4.0 tUSD8. Full record:
`../phase4-deployment.md` in the goal workspace. Contract verification on the Aevum
explorer is not available yet.

## License

MIT. Builds on the Aevum Starter Kit (MIT, © PQA Labs) — see NOTICE in the final repo.
