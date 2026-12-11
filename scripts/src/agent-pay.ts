/**
 * Agent payer: an autonomous payer with hard spend limits, for paying invoices from a script.
 *
 *   INVOICE_ID=0x… MAX_SPEND=50 pnpm agent-pay
 *
 * The agent holds its own key and pays gaslessly (EIP-3009): it signs an authorization and
 * either submits `payWithAuthorization` itself or hands the signature to a relayer
 * (RELAYER_URL). It needs no native gas for the payment itself when a relayer is used.
 *
 * Safety rails — the agent refuses BEFORE signing if any check fails:
 *   1. The invoice must exist, be open, unexpired, and payable by this agent
 *      (designated payer is the agent or anyone).
 *   2. The amount is read from the contract, never from a prompt, a file, or the caller.
 *   3. The amount must fit MAX_SPEND (this run's budget, whole tUSD8) — a prompt-injected
 *      or mistyped instruction cannot move more than the budget.
 *   4. The agent's on-chain lifetime spending cap (setSpendingCap) must also allow it —
 *      that cap lives in the contract, so even a compromised script cannot exceed it.
 *   5. The payee's registered name is printed for the audit log (Confirmation of Payee).
 *   6. The payment call is simulated before anything is submitted.
 *
 * Env: RPC_URL, PAYSURE_ADDRESS, AGENT_KEY, MAX_SPEND (whole tUSD8),
 *      RELAYER_URL (optional), RELAYER_KEY (optional; submits directly when no RELAYER_URL).
 */
import { createWalletClient, formatUnits, http, parseSignature, parseUnits } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import {
  authorizationWindow, erc20Abi, invoiceTypedData, InvoiceStatus, paysureAbi, txUrl,
} from "@paysure/shared";
import { connect, optionalKey, required, requiredAddress, requiredKey } from "./env";

const { client, chain, rpcUrl } = await connect();
const paysure = requiredAddress("PAYSURE_ADDRESS");
const invoiceId = required("INVOICE_ID") as `0x${string}`;
const agent = privateKeyToAccount(requiredKey("AGENT_KEY"));

function refuse(reason: string): never {
  console.error(`REFUSED: ${reason}`);
  process.exit(1);
}

// 1–2. Read the invoice from the contract; the amount comes from chain state only.
const inv = await client.readContract({ address: paysure, abi: paysureAbi, functionName: "invoiceOf", args: [invoiceId] });
if (inv.createdAt === 0n) refuse(`invoice ${invoiceId} does not exist`);
if (inv.status !== InvoiceStatus.Open) refuse(`invoice is not open (status ${inv.status})`);
if (inv.dueDate !== 0n && BigInt(Math.floor(Date.now() / 1000)) > inv.dueDate) refuse("invoice is past its due date");
if (inv.payer !== "0x0000000000000000000000000000000000000000" && inv.payer !== agent.address) {
  refuse(`invoice is designated for ${inv.payer}, not this agent (${agent.address})`);
}
const token = await client.readContract({ address: paysure, abi: paysureAbi, functionName: "token" });
const decimals = await client.readContract({ address: token, abi: erc20Abi, functionName: "decimals" });
const amount = inv.amount;

// 5. Confirmation of Payee, for the audit log.
const payeeName = await client.readContract({ address: paysure, abi: paysureAbi, functionName: "payeeNameOf", args: [inv.merchant] });
console.log(`Invoice ${invoiceId}: pay ${formatUnits(amount, decimals)} tUSD8 to ${inv.merchant}${payeeName ? ` ("${payeeName}")` : " (no registered name)"}`);

// 3. This run's budget.
const maxSpend = parseUnits(process.env.MAX_SPEND ?? "0", decimals);
if (maxSpend === 0n) refuse("MAX_SPEND is not set — the agent never pays without an explicit budget");
if (amount > maxSpend) refuse(`amount ${formatUnits(amount, decimals)} exceeds this run's MAX_SPEND ${formatUnits(maxSpend, decimals)}`);

// 4. The on-chain lifetime cap, if the agent's owner set one.
const [cap, spent] = await Promise.all([
  client.readContract({ address: paysure, abi: paysureAbi, functionName: "spendingCapOf", args: [agent.address] }),
  client.readContract({ address: paysure, abi: paysureAbi, functionName: "spentOf", args: [agent.address] }),
]);
if (cap !== 0n && spent + amount > cap) {
  refuse(`on-chain spending cap would be exceeded (cap ${formatUnits(cap, decimals)}, already spent ${formatUnits(spent, decimals)})`);
}

const balance = await client.readContract({ address: token, abi: erc20Abi, functionName: "balanceOf", args: [agent.address] });
if (balance < amount) refuse(`insufficient tUSD8 balance (${formatUnits(balance, decimals)})`);

// Sign the EIP-3009 authorization. The nonce binds it to this one invoice.
const nonce = await client.readContract({ address: paysure, abi: paysureAbi, functionName: "authorizationNonce", args: [invoiceId] });
const { validAfter, validBefore } = authorizationWindow(600);
const signature = await agent.signTypedData(
  invoiceTypedData(chain.id, token, { from: agent.address, to: paysure, value: amount, validAfter, validBefore, nonce }),
);
const { v, r, s, yParity } = parseSignature(signature);
const vNum = v !== undefined ? Number(v) : 27 + (yParity ?? 0);
console.log("Signed EIP-3009 authorization (valid 10 minutes, bound to this invoice).");

// 6. Submit: via the relayer if configured, else directly with RELAYER_KEY/AGENT_KEY.
const relayerUrl = process.env.RELAYER_URL?.trim();
if (relayerUrl) {
  const res = await fetch(`${relayerUrl.replace(/\/$/, "")}/relay`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({
      invoiceId, from: agent.address,
      validAfter: validAfter.toString(), validBefore: validBefore.toString(), signature,
    }),
  });
  const body = (await res.json().catch(() => ({}))) as { hash?: string; error?: string };
  if (!res.ok || !body.hash) refuse(`relayer rejected the payment: ${body.error ?? res.statusText}`);
  const receipt = await client.waitForTransactionReceipt({ hash: body.hash as `0x${string}` });
  console.log(`PAID via relayer: ${receipt.status} in block ${receipt.blockNumber} — ${txUrl(chain.id, body.hash)}`);
} else {
  const submitter = privateKeyToAccount(optionalKey("RELAYER_KEY") ?? requiredKey("AGENT_KEY"));
  const wallet = createWalletClient({ account: submitter, chain, transport: http(rpcUrl) });
  const call = {
    account: submitter, address: paysure, abi: paysureAbi, functionName: "payWithAuthorization",
    args: [invoiceId, agent.address, validAfter, validBefore, vNum, r, s],
  } as const;
  await client.simulateContract(call);
  const hash = await wallet.writeContract({ ...call, type: "legacy" });
  const receipt = await client.waitForTransactionReceipt({ hash });
  console.log(`PAID: ${receipt.status} in block ${receipt.blockNumber} — ${txUrl(chain.id, hash)}`);
}
