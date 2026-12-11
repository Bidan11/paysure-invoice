// PaySure Invoice — static web scaffold (no build step; viem via CDN import map).
// Mirrors shared/paysure.ts (chains, ABI, EIP-3009 typed data) for the browser.
// The polished app is a later phase; this scaffold already runs the full flow:
// register payee name → create invoice → verify payee → pay (standard or gasless) → receipt.
import {
  createPublicClient, createWalletClient, custom, formatUnits, http, keccak256,
  parseAbi, parseSignature, parseUnits, toHex, zeroAddress,
} from "viem";
import { CONFIG } from "./config.js";

const abi = parseAbi([
  "function token() view returns (address)",
  "function registerPayeeName(string name)",
  "function addressOfName(string name) view returns (address)",
  "function payeeNameOf(address account) view returns (string)",
  "function createInvoice(bytes32 salt, address payer, uint256 amount, uint64 dueDate, string memo) returns (bytes32 invoiceId)",
  "function invoiceIdFor(address merchant, bytes32 salt) view returns (bytes32)",
  "function pay(bytes32 invoiceId)",
  "function payWithAuthorization(bytes32 invoiceId, address from, uint256 validAfter, uint256 validBefore, uint8 v, bytes32 r, bytes32 s)",
  "function authorizationNonce(bytes32 invoiceId) view returns (bytes32)",
  "function invoiceOf(bytes32 invoiceId) view returns ((address merchant, address payer, uint256 amount, uint64 dueDate, uint64 createdAt, uint8 status, address paidBy, uint64 paidAt))",
  "function isPayable(bytes32 invoiceId) view returns (bool)",
]);
const erc20 = parseAbi([
  "function decimals() view returns (uint8)",
  "function balanceOf(address) view returns (uint256)",
  "function approve(address spender, uint256 amount) returns (bool)",
]);

const $ = (id) => document.getElementById(id);
const reader = createPublicClient({ transport: http(CONFIG.rpcUrl) });
let wallet = null;
let account = null;
let token = null;
let decimals = 6;

async function paysureRead(functionName, args = []) {
  return reader.readContract({ address: CONFIG.paysureAddress, abi, functionName, args });
}

$("connect").onclick = async () => {
  if (!window.ethereum) return alert("No wallet found. Install MetaMask or another EVM wallet.");
  const [addr] = await window.ethereum.request({ method: "eth_requestAccounts" });
  account = addr;
  wallet = createWalletClient({ account, transport: custom(window.ethereum) });
  $("account").textContent = `Connected: ${addr}`;
  token = await paysureRead("token");
  decimals = await reader.readContract({ address: token, abi: erc20, functionName: "decimals" });
  const name = await paysureRead("payeeNameOf", [account]);
  $("reg-status").textContent = name ? `Your registered payee name: "${name}"` : "You have no payee name yet.";
};

$("register").onclick = async () => {
  if (!wallet) return alert("Connect your wallet first.");
  const hash = await wallet.writeContract({
    address: CONFIG.paysureAddress, abi, functionName: "registerPayeeName", args: [$("reg-name").value.trim()],
  });
  $("reg-status").innerHTML = `Registered in tx <a href="${CONFIG.explorer}/tx/${hash}" target="_blank">${hash}</a>`;
};

$("create").onclick = async () => {
  if (!wallet) return alert("Connect your wallet first.");
  const amount = parseUnits($("inv-amount").value || "0", decimals);
  const payer = $("inv-payer").value.trim() || zeroAddress;
  const dueHours = Number($("inv-due").value || 0);
  const dueDate = dueHours > 0 ? BigInt(Math.floor(Date.now() / 1000) + dueHours * 3600) : 0n;
  const salt = keccak256(toHex(`paysure-${account}-${Date.now()}-${Math.random()}`));
  const invoiceId = await paysureRead("invoiceIdFor", [account, salt]);
  const hash = await wallet.writeContract({
    address: CONFIG.paysureAddress, abi, functionName: "createInvoice",
    args: [salt, payer, amount, dueDate, $("inv-memo").value],
  });
  $("create-out").textContent =
    `Invoice id: ${invoiceId}\nTx: ${CONFIG.explorer}/tx/${hash}\nShare the invoice id with your payer.`;
};

let loaded = null;
$("load").onclick = async () => {
  const id = $("pay-id").value.trim();
  const inv = await paysureRead("invoiceOf", [id]);
  if (inv.createdAt === 0n) { $("pay-info").textContent = "Invoice not found."; loaded = null; return; }
  const name = await paysureRead("payeeNameOf", [inv.merchant]);
  const payable = await paysureRead("isPayable", [id]);
  loaded = { id, inv };
  // Confirmation of Payee: the payer sees WHO they are paying before signing anything.
  $("pay-info").innerHTML =
    `Payee: ${inv.merchant}${name ? ` — registered name "${name}"` : ' — <span class="warn">NO registered name</span>'}\n` +
    `Amount: ${formatUnits(inv.amount, decimals)} tUSD8 (exact)\n` +
    `Status: ${["OPEN", "PAID", "CANCELLED"][inv.status]} · Payable now: ${payable}`;
};

$("pay-standard").onclick = async () => {
  if (!wallet || !loaded) return alert("Connect your wallet and load an invoice first.");
  const approveHash = await wallet.writeContract({
    address: token, abi: erc20, functionName: "approve", args: [CONFIG.paysureAddress, loaded.inv.amount],
  });
  await reader.waitForTransactionReceipt({ hash: approveHash });
  const hash = await wallet.writeContract({
    address: CONFIG.paysureAddress, abi, functionName: "pay", args: [loaded.id],
  });
  $("pay-out").innerHTML = `Paid. Receipt: <a href="${CONFIG.explorer}/tx/${hash}" target="_blank">${hash}</a>`;
};

$("pay-gasless").onclick = async () => {
  if (!wallet || !loaded) return alert("Connect your wallet and load an invoice first.");
  if (!CONFIG.relayerUrl) return alert("Gasless mode is off (no relayer configured). Use Standard mode.");
  const nonce = await paysureRead("authorizationNonce", [loaded.id]);
  const now = BigInt(Math.floor(Date.now() / 1000));
  const signature = await wallet.signTypedData({
    account,
    domain: { name: "tUSD8", version: "2", chainId: CONFIG.chainId, verifyingContract: token },
    types: {
      ReceiveWithAuthorization: [
        { name: "from", type: "address" }, { name: "to", type: "address" }, { name: "value", type: "uint256" },
        { name: "validAfter", type: "uint256" }, { name: "validBefore", type: "uint256" }, { name: "nonce", type: "bytes32" },
      ],
    },
    primaryType: "ReceiveWithAuthorization",
    message: { from: account, to: CONFIG.paysureAddress, value: loaded.inv.amount, validAfter: 0n, validBefore: now + 600n, nonce },
  });
  const { v, r, s, yParity } = parseSignature(signature);
  const res = await fetch(`${CONFIG.relayerUrl.replace(/\/$/, "")}/relay`, {
    method: "POST", headers: { "content-type": "application/json" },
    body: JSON.stringify({
      invoiceId: loaded.id, from: account, validAfter: "0", validBefore: (now + 600n).toString(), signature,
      v: v !== undefined ? Number(v) : 27 + (yParity ?? 0), r, s,
    }),
  });
  const body = await res.json().catch(() => ({}));
  if (!res.ok) return alert(`Relayer: ${body.error ?? res.statusText}`);
  $("pay-out").innerHTML = `Paid gaslessly. Receipt: <a href="${CONFIG.explorer}/tx/${body.hash}" target="_blank">${body.hash}</a>`;
};
