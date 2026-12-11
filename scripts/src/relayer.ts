/**
 * Guarded relayer for gasless invoice payments (standalone HTTP service).
 *
 *   RELAYER_KEY=0x… PAYSURE_ADDRESS=0x… pnpm relayer        # listens on PORT (default 8787)
 *   POST /relay { invoiceId, from, validAfter, validBefore, signature }
 *   GET  /relay → { enabled, relayer }
 *
 * The payer only signs an EIP-3009 authorization; this service submits
 * PaySureInvoice.payWithAuthorization and pays the gas from RELAYER_KEY.
 *
 * Anyone on the internet can call this, and every transaction costs the relayer gas.
 * The rails, in the order they run (adapted from the Aevum Starter Kit's relay route):
 *  1. Only OUR PaySureInvoice contract, only payWithAuthorization. Never arbitrary calls.
 *  2. The amount is NEVER taken from the request — it is read from the invoice on-chain,
 *     so a caller cannot get the relayer to submit a payment for a different amount.
 *  3. The invoice must be payable and `from` must be its designated payer (or anyone).
 *  4. Signature window at most 1 hour; not already paid; not already being submitted.
 *  5. Simulated first, so a bad or expired signature costs nothing.
 *  6. Rate limits per IP and per payer, and a daily cap on transactions.
 *  7. Anvil's public keys are refused on non-local chains (bots would drain the relayer).
 *
 * The limits live in this process's memory — fine for one small server. Move them to a
 * shared store before running multiple instances.
 */
import { createServer } from "node:http";
import {
  BaseError, createPublicClient, createWalletClient, http, isAddress, isHex, parseSignature,
  type Address, type Hex,
} from "viem";
import { nonceManager, privateKeyToAccount, type PrivateKeyAccount } from "viem/accounts";
import { aevumTestnet, InvoiceStatus, localAnvil, paysureAbi } from "@paysure/shared";
import { requiredAddress, requiredKey } from "./env";

const MAX_WINDOW_SECONDS = 3600n;
const PER_IP_PER_MINUTE = 10;
const PER_PAYER_PER_MINUTE = 3;
const DAILY_TX_LIMIT = Number(process.env.RELAYER_DAILY_TX_LIMIT ?? 500);
const IN_FLIGHT_MS = 120_000;
const PORT = Number(process.env.PORT ?? 8787);

const paysure = requiredAddress("PAYSURE_ADDRESS");
const account: PrivateKeyAccount = privateKeyToAccount(requiredKey("RELAYER_KEY"), { nonceManager });

const rpcUrl = process.env.RPC_URL?.trim() || aevumTestnet.rpcUrls.default.http[0];
const probe = createPublicClient({ transport: http(rpcUrl) });
const chainId = await probe.getChainId();
const chain = chainId === aevumTestnet.id ? aevumTestnet : { ...localAnvil, id: chainId };
const client = createPublicClient({ chain, transport: http(rpcUrl) });
const wallet = createWalletClient({ account, chain, transport: http(rpcUrl) });

const ANVIL_FIRST = "0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266".toLowerCase();
if (chainId !== localAnvil.id && account.address.toLowerCase() === ANVIL_FIRST) {
  console.error("Refusing to run: RELAYER_KEY is anvil's public first account on a non-local chain.");
  process.exit(1);
}

// ---- in-memory limits ----
const hits = new Map<string, number[]>();
function limited(bucket: string, max: number): boolean {
  const now = Date.now();
  const recent = (hits.get(bucket) ?? []).filter((t) => now - t < 60_000);
  recent.push(now);
  hits.set(bucket, recent);
  if (hits.size > 10_000) for (const [k, times] of hits) if (times.every((t) => now - t >= 60_000)) hits.delete(k);
  return recent.length > max;
}
let day = "";
let sentToday = 0;
function overDailyLimit(): boolean {
  const today = new Date().toISOString().slice(0, 10);
  if (today !== day) { day = today; sentToday = 0; }
  return sentToday >= DAILY_TX_LIMIT;
}
const inFlight = new Map<string, number>();
function claimInFlight(key: string): boolean {
  const now = Date.now();
  for (const [k, t] of inFlight) if (now - t > IN_FLIGHT_MS) inFlight.delete(k);
  if (inFlight.has(key)) return false;
  inFlight.set(key, now);
  return true;
}

const isUint = (v: unknown): v is string => typeof v === "string" && /^\d{1,78}$/.test(v);

function sendJson(res: import("node:http").ServerResponse, status: number, body: unknown) {
  res.writeHead(status, { "content-type": "application/json" });
  res.end(JSON.stringify(body));
}

const server = createServer(async (req, res) => {
  const ip = req.socket.remoteAddress ?? "unknown";
  if (req.method === "GET" && req.url?.startsWith("/relay")) {
    return sendJson(res, 200, { enabled: true, relayer: account.address, paysure, chainId });
  }
  if (req.method !== "POST" || !req.url?.startsWith("/relay")) return sendJson(res, 404, { error: "Not found." });
  if (limited(`ip:${ip}`, PER_IP_PER_MINUTE)) return sendJson(res, 429, { error: "Too many requests. Wait a minute." });

  let raw = "";
  for await (const chunk of req) raw += chunk;
  let body: Record<string, unknown>;
  try { body = JSON.parse(raw); } catch { return sendJson(res, 400, { error: "Invalid JSON." }); }

  const { invoiceId, from, validAfter, validBefore, signature } = body;
  if (
    !(typeof invoiceId === "string" && isHex(invoiceId) && invoiceId.length === 66) ||
    !(typeof from === "string" && isAddress(from)) ||
    !isUint(validAfter) || !isUint(validBefore) ||
    !(typeof signature === "string" && isHex(signature))
  ) {
    return sendJson(res, 400, { error: "Malformed payment request." });
  }
  const now = BigInt(Math.floor(Date.now() / 1000));
  if (BigInt(validBefore) > now + MAX_WINDOW_SECONDS) return sendJson(res, 400, { error: "Signature window is too long (max 1 hour)." });
  if (BigInt(validBefore) <= now) return sendJson(res, 400, { error: "Signature has expired." });
  if (limited(`payer:${(from as string).toLowerCase()}`, PER_PAYER_PER_MINUTE)) {
    return sendJson(res, 429, { error: "Too many payments from this address. Wait a minute." });
  }

  let vNum: number, r: Hex, s: Hex;
  try {
    const { v, r: rr, s: ss, yParity } = parseSignature(signature as Hex);
    vNum = v !== undefined ? Number(v) : 27 + (yParity ?? 0);
    r = rr; s = ss;
  } catch { return sendJson(res, 400, { error: "Invalid signature." }); }

  const flightKey = `${chainId}:${(invoiceId as string).toLowerCase()}`;
  if (!claimInFlight(flightKey)) return sendJson(res, 409, { error: "This invoice is already being submitted." });
  try {
    // The amount and the payer designation come from the chain, never from the request.
    const inv = await client.readContract({ address: paysure, abi: paysureAbi, functionName: "invoiceOf", args: [invoiceId as Hex] });
    if (inv.createdAt === 0n) { inFlight.delete(flightKey); return sendJson(res, 404, { error: "Invoice not found." }); }
    if (inv.status !== InvoiceStatus.Open) { inFlight.delete(flightKey); return sendJson(res, 409, { error: "Invoice is not open." }); }
    if (inv.payer !== "0x0000000000000000000000000000000000000000" && inv.payer.toLowerCase() !== (from as string).toLowerCase()) {
      inFlight.delete(flightKey);
      return sendJson(res, 400, { error: "This invoice is designated for a different payer." });
    }
    if (overDailyLimit()) { inFlight.delete(flightKey); return sendJson(res, 503, { error: "The relayer reached its daily limit." }); }

    const call = {
      account, address: paysure, abi: paysureAbi, functionName: "payWithAuthorization",
      args: [invoiceId as Hex, from as Address, BigInt(validAfter), BigInt(validBefore), vNum, r, s],
    } as const;
    await client.simulateContract(call);
    const hash = await wallet.writeContract({ ...call, type: "legacy" });
    sentToday++;
    return sendJson(res, 200, { hash });
  } catch (e) {
    inFlight.delete(flightKey);
    if (e instanceof BaseError && /insufficient funds/i.test(e.message)) {
      console.error("[relay] relayer is out of gas", account.address);
      return sendJson(res, 503, { error: "The relayer is out of gas." });
    }
    return sendJson(res, 400, { error: e instanceof Error ? e.message.split("\n")[0] : "Submission failed." });
  }
});

server.listen(PORT, () => {
  console.log(`PaySure relayer on http://127.0.0.1:${PORT}/relay · chain ${chainId} · relayer ${account.address} · contract ${paysure}`);
});
