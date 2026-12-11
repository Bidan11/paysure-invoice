/**
 * Read one invoice and verify the payee before paying — the Confirmation-of-Payee check.
 *
 *   INVOICE_ID=0x… pnpm read-invoice
 *
 * Env: RPC_URL, PAYSURE_ADDRESS.
 */
import { formatUnits } from "viem";
import { erc20Abi, InvoiceStatus, paysureAbi } from "@paysure/shared";
import { connect, required, requiredAddress } from "./env";

const { client } = await connect();
const paysure = requiredAddress("PAYSURE_ADDRESS");
const invoiceId = required("INVOICE_ID") as `0x${string}`;

const inv = await client.readContract({ address: paysure, abi: paysureAbi, functionName: "invoiceOf", args: [invoiceId] });
if (inv.createdAt === 0n) {
  console.log(`Invoice ${invoiceId} does not exist on ${paysure}.`);
  process.exit(0);
}
const token = await client.readContract({ address: paysure, abi: paysureAbi, functionName: "token" });
const decimals = await client.readContract({ address: token, abi: erc20Abi, functionName: "decimals" });
const payeeName = await client.readContract({ address: paysure, abi: paysureAbi, functionName: "payeeNameOf", args: [inv.merchant] });
const payable = await client.readContract({ address: paysure, abi: paysureAbi, functionName: "isPayable", args: [invoiceId] });

const statusName = inv.status === InvoiceStatus.Paid ? "PAID" : inv.status === InvoiceStatus.Cancelled ? "CANCELLED" : "OPEN";
console.log(`Invoice ${invoiceId}`);
console.log(`  Payee:    ${inv.merchant}${payeeName ? ` — registered name "${payeeName}"` : " — NO registered name"}`);
console.log(`  Amount:   ${formatUnits(inv.amount, decimals)} tUSD8 (exact, fixed at creation)`);
console.log(`  Payer:    ${inv.payer === "0x0000000000000000000000000000000000000000" ? "anyone" : inv.payer}`);
console.log(`  Due:      ${inv.dueDate === 0n ? "no deadline" : new Date(Number(inv.dueDate) * 1000).toISOString()}`);
console.log(`  Status:   ${statusName}${inv.status === InvoiceStatus.Paid ? ` by ${inv.paidBy}` : ""}`);
console.log(`  Payable now: ${payable}`);
