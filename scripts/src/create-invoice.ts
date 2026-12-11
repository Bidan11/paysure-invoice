/**
 * Merchant helper: (optionally) register your payee name, then create an invoice.
 *
 *   NAME="Alice Freelance" AMOUNT=25.5 pnpm create-invoice
 *   PAYER=0x… DUE_IN_HOURS=48 MEMO="Logo design" AMOUNT=25.5 pnpm create-invoice
 *
 * Env: RPC_URL, PAYSURE_ADDRESS, MERCHANT_KEY. AMOUNT is in whole tUSD8.
 * Prints the invoice id — the payer needs it (it is the "invoice link" payload).
 */
import { createWalletClient, formatUnits, http, keccak256, parseUnits, toHex, zeroAddress } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { erc20Abi, paysureAbi, TUSD8_DECIMALS } from "@paysure/shared";
import { connect, requiredAddress, requiredKey } from "./env";

const { client, chain, rpcUrl } = await connect();
const paysure = requiredAddress("PAYSURE_ADDRESS");
const merchant = privateKeyToAccount(requiredKey("MERCHANT_KEY"));
const wallet = createWalletClient({ account: merchant, chain, transport: http(rpcUrl) });

const token = await client.readContract({ address: paysure, abi: paysureAbi, functionName: "token" });
const decimals = await client.readContract({ address: token, abi: erc20Abi, functionName: "decimals" });
if (decimals !== TUSD8_DECIMALS) console.warn(`Warning: token has ${decimals} decimals, expected ${TUSD8_DECIMALS}.`);

const name = process.env.NAME?.trim();
if (name) {
  const existing = await client.readContract({ address: paysure, abi: paysureAbi, functionName: "payeeNameOf", args: [merchant.address] });
  if (existing !== name) {
    const hash = await wallet.writeContract({
      address: paysure, abi: paysureAbi, functionName: "registerPayeeName", args: [name], type: "legacy",
    });
    await client.waitForTransactionReceipt({ hash });
    console.log(`Registered payee name "${name}" for ${merchant.address} (tx ${hash})`);
  }
}

const amount = parseUnits(process.env.AMOUNT ?? "1", decimals);
const payer = (process.env.PAYER?.trim() || zeroAddress) as typeof zeroAddress;
const dueInHours = Number(process.env.DUE_IN_HOURS ?? "0");
const dueDate = dueInHours > 0 ? BigInt(Math.floor(Date.now() / 1000) + dueInHours * 3600) : 0n;
const memo = process.env.MEMO ?? "";
const salt = keccak256(toHex(`paysure-${merchant.address}-${Date.now()}-${Math.random()}`));
const invoiceId = await client.readContract({
  address: paysure, abi: paysureAbi, functionName: "invoiceIdFor", args: [merchant.address, salt],
});

await client.simulateContract({
  account: merchant, address: paysure, abi: paysureAbi, functionName: "createInvoice",
  args: [salt, payer, amount, dueDate, memo],
});
const hash = await wallet.writeContract({
  address: paysure, abi: paysureAbi, functionName: "createInvoice",
  args: [salt, payer, amount, dueDate, memo], type: "legacy",
});
const receipt = await client.waitForTransactionReceipt({ hash });
console.log(`Invoice created in block ${receipt.blockNumber} (tx ${hash})`);
console.log(`INVOICE_ID=${invoiceId}`);
console.log(`Amount: ${formatUnits(amount, decimals)} tUSD8 · Payee: ${merchant.address}${name ? ` ("${name}")` : ""}`);
console.log(`Share with the payer: invoice ${invoiceId} on contract ${paysure}`);
