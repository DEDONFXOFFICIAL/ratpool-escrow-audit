import { getAccount, createAssociatedTokenAccountIdempotentInstruction, createMintToInstruction } from "@solana/spl-token";
import { Transaction } from "@solana/web3.js";
import { withinLimit, withinSharedLimit } from "./_db.js";
import { requireFeeFunds, preflight, ata, authority, connection, endpoint, faucetAuthority, HttpError, ipKey, mint, parsePubkey, requireWalletProof, USDC_DECIMALS } from "./_lib.js";
import { FAUCET_DETAIL } from "../src/chain/walletRequest.js";
import { signSponsoredTransaction } from "./_sponsorBudget.js";
import { FAUCET_CLAIM as CLAIM, FAUCET_REFILL_BELOW as REFILL_BELOW } from "../src/chain/faucetRules.js";

/**
 * POST /api/faucet  { wallet, proof }  →  { signature, balance }
 *
 * Test USDC for testers, inside the app. Claim limits keep repeated requests
 * from draining the platform's SOL. Eligibility follows the shared refill
 * threshold. Only an explicitly configured devnet environment may mint.
 */
/** Devnet confirmations can crawl; a function cut off mid-transaction is the worst outcome. */
export const maxDuration = 60;

export const POST = endpoint(async (body, req) => {
  // Devnet named outright: with neither set it used to mint wherever the
  // RPC pointed (outside report, 2026-10-18).
  const clusters = [process.env.VITE_SOLANA_CLUSTER, process.env.SOLANA_CLUSTER];
  if (!clusters.includes("devnet") || clusters.some((cluster) => cluster !== undefined && cluster !== "devnet")) {
    throw new HttpError(403, "The faucet is for the test network only.");
  }
  const wallet = parsePubkey(body.wallet);
  const key = wallet.toBase58();
  // Asks per network, before the signature is checked and its one-time
  // number stored, and before the chain is read: a refused ask used to cost
  // both, unlimited (security review, 2026-10-13).
  if (!await withinLimit(`faucet:ask:ip:${ipKey(req!)}`, 120, 3600)) throw new HttpError(429, "Too many claims — try again later.");
  // Only the wallet itself can claim: naming someone else's spent their claims.
  await requireWalletProof(body, wallet, "faucet", FAUCET_DETAIL);
  // Whether the wallet needs a refill, read before any allowance is counted:
  // naming a full wallet used to spend its claims and the network's for
  // nothing (review 2026-10-06).
  const before = await getAccount(connection(), ata(wallet)).catch(() => null);
  // An account that cannot take the claim (handed over, frozen) is refused
  // before any allowance is counted (security review, round two).
  if (before && (!before.owner.equals(wallet) || before.isFrozen)) throw new HttpError(400, "This wallet's USDC account can't take a claim.");
  if (before && Number(before.amount) / 10 ** USDC_DECIMALS >= REFILL_BELOW) {
    throw new HttpError(429, `You still have ${(Number(before.amount) / 10 ** USDC_DECIMALS).toFixed(2)} test USDC — stake some first`);
  }
  if (
    !await withinLimit(`faucet:w:${key}`, 1, 600)
    || !await withinLimit(`faucet:wd:${key}`, 6, 86400)
    || !await withinLimit(`faucet:ip:${ipKey(req!)}`, 10, 3600)
  ) {
    throw new HttpError(429, "Too many claims — try again later.");
  }
  const conn = connection();
  await requireFeeFunds(conn, authority().publicKey);
  // The overall count last, once the claim can be paid.
  if (!await withinSharedLimit("faucet:all", 400, 86400)) throw new HttpError(429, "Too many claims — try again later.");
  const m = mint();

  // The authority pays the rent for a first-time token account; the faucet
  // key only mints.
  const address = ata(wallet);
  const account = await getAccount(conn, address).catch(() => null);
  if (account && (!account.owner.equals(wallet) || account.isFrozen)) throw new HttpError(400, "This wallet's USDC account can't take a claim.");
  const held = Number(account?.amount ?? 0n) / 10 ** USDC_DECIMALS;
  if (held >= REFILL_BELOW) {
    throw new HttpError(429, `You still have ${held.toFixed(2)} test USDC — stake some first`);
  }

  const units = BigInt(CLAIM * 10 ** USDC_DECIMALS);
  const payer = authority();
  const minter = faucetAuthority();
  const latest = await conn.getLatestBlockhash("confirmed");
  const tx = new Transaction({ feePayer: payer.publicKey, ...latest }).add(
    createAssociatedTokenAccountIdempotentInstruction(payer.publicKey, address, wallet, m),
    createMintToInstruction(m, address, minter.publicKey, units),
  );
  // Both instructions are atomic, with their rent and fee reserved together.
  await signSponsoredTransaction(conn, tx, payer);
  tx.partialSign(minter);
  const signature = await conn.sendRawTransaction(tx.serialize());
  const result = await conn.confirmTransaction({ signature, ...latest }, "confirmed");
  if (result.value.err) throw new HttpError(503, "The claim did not complete. Try again shortly.");
  return { signature, balance: held + CLAIM };
});

/** The Android app asks before it posts; see preflight in _lib. */
export const OPTIONS = preflight;
