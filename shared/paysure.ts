import { defineChain, parseAbi, type Address, type Hex } from "viem";

/**
 * Shared PaySure Invoice constants: chains, the tUSD8 token, the contract ABI and the
 * EIP-3009 typed-data shape. Used by the CLI scripts, the relayer and (mirrored) the web app.
 *
 * Chain facts that will bite you (from the Aevum Starter Kit, MIT, PQA Labs):
 *  - Aevum's EVM is Shanghai. Contracts must be compiled with evm_version = "shanghai".
 *  - eth_getLogs returns at most 1,000 blocks per call on Aevum. Chunk your reads.
 *  - No WebSocket RPC. Poll over HTTPS.
 *  - Legacy (type 0) transactions are the safest choice for scripts.
 */
export const aevumTestnet = defineChain({
  id: 44005,
  name: "QDay Aevum Testnet",
  nativeCurrency: { name: "Test QDAY", symbol: "tQDAY", decimals: 18 },
  rpcUrls: { default: { http: ["https://rpc-test.qday.info"] } },
  blockExplorers: { default: { name: "Aevum Explorer", url: "https://explorer-test.qday.info" } },
  testnet: true,
});

export const localAnvil = defineChain({
  id: 31337,
  name: "Local (anvil)",
  nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
  rpcUrls: { default: { http: ["http://127.0.0.1:8545"] } },
  testnet: true,
});

/** tUSD8 on Aevum testnet: USDC-style, 6 decimals, EIP-2612 + EIP-3009. */
export const TUSD8_ADDRESS: Address = "0x456569838f1d43009A91ebA4263147Afd7233483";
export const TUSD8_DECIMALS = 6;

/** EIP-712 domain of tUSD8. MockUSD8 (local) uses the same name and version. */
export function tusd8Domain(chainId: number, verifyingContract: Address) {
  return { name: "tUSD8", version: "2", chainId, verifyingContract } as const;
}

export const erc20Abi = parseAbi([
  "function name() view returns (string)",
  "function symbol() view returns (string)",
  "function decimals() view returns (uint8)",
  "function balanceOf(address) view returns (uint256)",
  "function allowance(address owner, address spender) view returns (uint256)",
  "function approve(address spender, uint256 amount) returns (bool)",
  "function transfer(address to, uint256 amount) returns (bool)",
  "event Transfer(address indexed from, address indexed to, uint256 value)",
]);

/** ABI of contracts/src/PaySureInvoice.sol. */
export const paysureAbi = parseAbi([
  "function token() view returns (address)",
  "function registerPayeeName(string name)",
  "function addressOfName(string name) view returns (address)",
  "function payeeNameOf(address account) view returns (string)",
  "function createInvoice(bytes32 salt, address payer, uint256 amount, uint64 dueDate, string memo) returns (bytes32 invoiceId)",
  "function invoiceIdFor(address merchant, bytes32 salt) view returns (bytes32)",
  "function pay(bytes32 invoiceId)",
  "function payWithAuthorization(bytes32 invoiceId, address from, uint256 validAfter, uint256 validBefore, uint8 v, bytes32 r, bytes32 s)",
  "function cancelInvoice(bytes32 invoiceId)",
  "function authorizationNonce(bytes32 invoiceId) view returns (bytes32)",
  "function invoiceOf(bytes32 invoiceId) view returns ((address merchant, address payer, uint256 amount, uint64 dueDate, uint64 createdAt, uint8 status, address paidBy, uint64 paidAt))",
  "function isPayable(bytes32 invoiceId) view returns (bool)",
  "function setSpendingCap(uint256 cap)",
  "function spendingCapOf(address payer) view returns (uint256)",
  "function spentOf(address payer) view returns (uint256)",
  "event PayeeRegistered(address indexed account, string name)",
  "event InvoiceCreated(bytes32 indexed invoiceId, address indexed merchant, address indexed payer, uint256 amount, uint64 dueDate, string memo)",
  "event Paid(bytes32 indexed invoiceId, address indexed payer, address indexed merchant, uint256 amount)",
  "event InvoiceCancelled(bytes32 indexed invoiceId, address indexed merchant)",
  "event SpendingCapSet(address indexed payer, uint256 cap)",
]);

export const InvoiceStatus = { Open: 0, Paid: 1, Cancelled: 2 } as const;

/** EIP-712 types for the message a payer signs to pay via `payWithAuthorization`. */
export const receiveWithAuthorizationTypes = {
  ReceiveWithAuthorization: [
    { name: "from", type: "address" },
    { name: "to", type: "address" },
    { name: "value", type: "uint256" },
    { name: "validAfter", type: "uint256" },
    { name: "validBefore", type: "uint256" },
    { name: "nonce", type: "bytes32" },
  ],
} as const;

export interface InvoiceAuthorization {
  from: Address;
  /** Must be the PaySureInvoice contract. */
  to: Address;
  value: bigint;
  validAfter: bigint;
  validBefore: bigint;
  /** Must be `PaySureInvoice.authorizationNonce(invoiceId)`. */
  nonce: Hex;
}

/** Typed data for `signTypedData` (viem / wagmi). */
export function invoiceTypedData(chainId: number, token: Address, message: InvoiceAuthorization) {
  return {
    domain: tusd8Domain(chainId, token),
    types: receiveWithAuthorizationTypes,
    primaryType: "ReceiveWithAuthorization" as const,
    message,
  };
}

/** A signature window that is valid at once (validAfter = 0) and lasts `seconds`. */
export function authorizationWindow(seconds = 600, nowMs = Date.now()) {
  const now = BigInt(Math.floor(nowMs / 1000));
  return { validAfter: 0n, validBefore: now + BigInt(seconds) };
}

export function txUrl(chainId: number, hash: string): string {
  return chainId === aevumTestnet.id ? `https://explorer-test.qday.info/tx/${hash}` : `tx ${hash}`;
}
