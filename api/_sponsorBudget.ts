import { Wallet } from "@anchor-lang/core";
import { ComputeBudgetProgram, Ed25519Program, PublicKey, SystemProgram, Transaction, VersionedTransaction, type Connection, type Keypair } from "@solana/web3.js";
import { ASSOCIATED_TOKEN_PROGRAM_ID, TOKEN_PROGRAM_ID } from "@solana/spl-token";
import { IDL, matchPda, PROGRAM_ID } from "../src/chain/escrow.js";
import { dbRpc, dbSelect } from "./_db.js";

/** No transaction leaves the API unless its worst-case SOL cost is reserved. */
export class SponsorBudgetError extends Error {
  constructor() { super("Transaction sponsorship is temporarily unavailable. Try again shortly."); }
}
const deny = (): never => { throw new SponsorBudgetError(); };
const MEMO = "MemoSq4gqABAXKb96qnH8TysNcWxMyWCqXgDLGmfcHr";
function signature58(bytes: Uint8Array): string {
  const alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz";
  let value = BigInt(`0x${Buffer.from(bytes).toString("hex")}`);
  let out = "";
  while (value > 0n) { out = alphabet[Number(value % 58n)] + out; value /= 58n; }
  for (const byte of bytes) { if (byte !== 0) break; out = "1" + out; }
  return out;
}
const recoveryActions = new Set(["leave", "cancel", "evict", "claim_refund", "close_match", "settle_signed"]);
const feeOnlyActions = new Set(["join", "leave", "cancel", "evict", "claim_refund", "close_match", "settle_signed", "collect", "start", "update_config", "accept_authority", "propose_authority"]);

function setting(name: string, fallback?: number): number {
  const raw = process.env[name];
  const value = raw === undefined ? fallback : /^[0-9]+$/.test(raw) ? Number(raw) : undefined;
  if (value === undefined || !Number.isSafeInteger(value) || value < 0) return deny();
  return value;
}
function config() {
  const network = process.env.SOLANA_CLUSTER ?? process.env.VITE_SOLANA_CLUSTER ?? "devnet";
  if (!["devnet", "mainnet-beta", "localnet"].includes(network)) return deny();
  if (process.env.SOLANA_CLUSTER && process.env.VITE_SOLANA_CLUSTER && process.env.SOLANA_CLUSTER !== process.env.VITE_SOLANA_CLUSTER) return deny();
  const cap = setting("SPONSOR_DAILY_BUDGET_LAMPORTS", network === "devnet" || network === "localnet" ? 2_000_000_000 : undefined);
  const recovery = setting("SPONSOR_RECOVERY_ALLOWANCE_LAMPORTS", 50_000_000);
  if (cap <= 0 || recovery > cap) return deny();
  return { scope: `${network}:${PROGRAM_ID}`, cap, recovery };
}

type SponsorPurpose = "standard" | "payout-accounts";
type MatchSpend = { address: string; bucket: "payout" | "refund" };

/** Bind protected spend to the match account in the signed instruction. */
function matchSpend(tx: Transaction, recovery: boolean, payoutMatch?: bigint): MatchSpend | undefined {
  if (payoutMatch !== undefined) return { address: matchPda(payoutMatch).toBase58(), bucket: "payout" };
  if (!recovery) return;
  let spend: MatchSpend | undefined;
  for (const ix of tx.instructions) {
    if (!ix.programId.equals(PROGRAM_ID)) continue;
    const def = IDL.instructions.find((item) => Buffer.from(item.discriminator).equals(ix.data.subarray(0, 8)));
    if (!def || ["leave", "evict"].includes(def.name)) continue;
    // The bundled IDL contains Rust names. Anchor normalizes them when it
    // constructs the Program client, whose generated types are camel case.
    const account = ix.keys[def.accounts.findIndex((key) => String(key.name) === "match_account")]?.pubkey;
    if (!account || ix.data.length < 16 || !account.equals(matchPda(ix.data.readBigUInt64LE(8)))) return deny();
    const next: MatchSpend = { address: account.toBase58(), bucket: String(def.name) === "settle_signed" ? "payout" : "refund" };
    if (spend && (spend.address !== next.address || spend.bucket !== next.bucket)) return deny();
    spend = next;
  }
  return spend;
}

/** Quotes every supported rent allocation, including CPI-created accounts. */
export async function quoteSponsoredTransaction(conn: Connection, tx: Transaction, purpose: SponsorPurpose = "standard"): Promise<{ cost: number; recovery: boolean }> {
  if (!tx.feePayer || !tx.instructions.length) return deny();
  if (purpose !== "standard" && purpose !== "payout-accounts") return deny();
  // Server-only intent after verifying a room-signed payout. Transfers,
  // purchases and joins can never enter recovery through this path.
  if (purpose === "payout-accounts" && !tx.instructions.every((ix) => ix.programId.equals(ASSOCIATED_TOKEN_PROGRAM_ID))) return deny();
  const fee = (await conn.getFeeForMessage(tx.compileMessage(), "confirmed")).value;
  if (fee === null || !Number.isSafeInteger(fee) || fee <= 0) return deny();
  const atas = new Map<string, PublicKey>();
  let extra = 0;
  let recovery = true;
  let hasRecovery = false;
  for (const ix of tx.instructions) {
    if (ix.programId.equals(ASSOCIATED_TOKEN_PROGRAM_ID)) {
      if (!ix.keys[0]?.pubkey.equals(tx.feePayer) || !ix.keys[1] || ix.data.length !== 1 || ix.data[0] !== 1) return deny();
      atas.set(ix.keys[1].pubkey.toBase58(), ix.keys[1].pubkey);
    } else if (ix.programId.equals(PROGRAM_ID)) {
      const name = IDL.instructions.find((def) => Buffer.from(def.discriminator).equals(ix.data.subarray(0, 8)))?.name as string | undefined;
      if (!name) return deny();
      hasRecovery ||= recoveryActions.has(name);
      recovery &&= recoveryActions.has(name);
      if (name === "create_match") {
        extra += await conn.getMinimumBalanceForRentExemption(4096) + await conn.getMinimumBalanceForRentExemption(165);
      } else if (name === "set_referrer" || name === "record_referral") {
        extra += await conn.getMinimumBalanceForRentExemption(41);
      } else if (name === "set_room_key") {
        extra += await conn.getMinimumBalanceForRentExemption(41);
      } else if (!feeOnlyActions.has(name)) return deny();
    } else if (ix.programId.equals(TOKEN_PROGRAM_ID)) {
      // Only checked USDC transfers and the devnet faucet's MintTo.
      if (![12, 7].includes(ix.data[0])) return deny();
      recovery = false;
    } else if (ix.programId.toBase58() === MEMO) {
      recovery = false;
    } else if (!ix.programId.equals(Ed25519Program.programId) && !ix.programId.equals(ComputeBudgetProgram.programId)) {
      // New instruction families require an explicit cost review, including
      // SystemProgram transfers/account creation. Never silently quote fee-only.
      return deny();
    }
  }
  if (atas.size) {
    // Always reserve the full rent, even when the ATA exists now: its owner
    // can close it before a partially signed transaction is submitted.
    extra += atas.size * await conn.getMinimumBalanceForRentExemption(165);
  }
  const cost = fee + extra;
  if (!Number.isSafeInteger(cost) || cost <= 0) return deny();
  return { cost, recovery: purpose === "payout-accounts" || (recovery && hasRecovery) };
}

interface Pending { signature: string; blockhash: string; last_valid_height: number | string; }
/** Unknown/pruned status never refunds a daily charge. Finality avoids forks. */
async function reconcile(conn: Connection, scope: string, payer: PublicKey): Promise<void> {
  const rows = await dbSelect<Pending>(`sponsor_transactions?scope=eq.${encodeURIComponent(scope)}&payer=eq.${payer.toBase58()}&state=eq.pending&select=signature,blockhash,last_valid_height&order=created_at.asc&limit=16`);
  if (!Array.isArray(rows)) return deny();
  if (!rows.length) return;
  try {
    const statuses = (await conn.getSignatureStatuses(rows.map((r) => r.signature), { searchTransactionHistory: true })).value;
    const height = await conn.getBlockHeight("finalized");
    for (let i = 0; i < rows.length; i++) {
      const row = rows[i];
      if (statuses[i]?.confirmationStatus === "finalized") {
        const settled = await conn.getTransaction(row.signature, { commitment: "finalized", maxSupportedTransactionVersion: 0 });
        if (settled?.meta) {
          const meta = settled.meta;
          const actual = Math.max(meta.fee, meta.preBalances[0] - meta.postBalances[0], 0);
          if (Number.isSafeInteger(actual)) await dbRpc("finish_sponsor_lifecycle_spend", { p_scope: scope, p_signature: row.signature, p_actual: actual, p_finalized_slot: settled.slot });
          continue;
        }
      }
      if (height > Number(row.last_valid_height)) {
        const validity = await conn.isBlockhashValid(row.blockhash, { commitment: "finalized" });
        if (!validity.value) await dbRpc("finish_sponsor_lifecycle_spend", { p_scope: scope, p_signature: row.signature, p_actual: null, p_finalized_slot: validity.context.slot });
      }
    }
  } catch {
    // Leave holds intact. The atomic reservation still decides using them.
  }
}

export async function signSponsoredTransaction(conn: Connection, tx: Transaction, payer: Keypair, purpose: SponsorPurpose = "standard", payoutMatch?: bigint): Promise<void> {
  const cfg = config();
  if (!tx.feePayer?.equals(payer.publicKey) || (purpose === "payout-accounts") !== (payoutMatch !== undefined)) return deny();
  if (!tx.lastValidBlockHeight) {
    // Anchor supplies a blockhash without its expiry. Refresh only before any
    // other signer signs, so the stored expiry always belongs to this hash.
    if (tx.signatures.some((s) => s.signature && !s.publicKey.equals(payer.publicKey))) return deny();
    const latest = await conn.getLatestBlockhash("confirmed");
    tx.recentBlockhash = latest.blockhash;
    tx.lastValidBlockHeight = latest.lastValidBlockHeight;
  }
  await reconcile(conn, cfg.scope, payer.publicKey);
  const quote = await quoteSponsoredTransaction(conn, tx, purpose);
  const spend = matchSpend(tx, quote.recovery, payoutMatch);
  const balance = await conn.getBalanceAndContext(payer.publicKey, "confirmed");
  if (!Number.isSafeInteger(balance.value) || !Number.isSafeInteger(balance.context.slot)) return deny();
  let reserved = false;
  try {
    tx.partialSign(payer);
    const signature = tx.signatures[0]?.signature;
    if (!signature) return deny();
    const result = await dbRpc<{ ok?: unknown }>("reserve_sponsor_lifecycle_spend", {
      p_scope: cfg.scope, p_signature: signature58(signature), p_payer: payer.publicKey.toBase58(),
      p_cost: quote.cost, p_balance: balance.value, p_balance_slot: balance.context.slot, p_blockhash: tx.recentBlockhash,
      p_last_valid_height: tx.lastValidBlockHeight, p_recovery: quote.recovery,
      p_daily_cap: cfg.cap, p_recovery_allowance: cfg.recovery,
      p_floor: quote.recovery ? 0 : 3_000_000,
      p_match: spend?.address ?? null, p_bucket: spend?.bucket ?? null,
    });
    if (result?.ok !== true) return deny();
    reserved = true;
  } finally {
    // Nothing is serialized, returned or broadcast on refusal or an exception.
    if (!reserved) tx.signatures.forEach((s) => { if (s.publicKey.equals(payer.publicKey)) s.signature = null; });
  }
}

/** Collect only after funding both paths. A payout attempt can spend SOL before a refund is needed. */
export async function fundMatchRecovery(conn: Connection, payer: PublicKey, address: PublicKey, observedSlot: number, seats: number, winners: number) {
  if (!Number.isInteger(seats) || seats < 1 || seats > 50 || !Number.isInteger(winners) || winners < 1 || winners > 12) return deny();
  const cfg = config();
  await reconcile(conn, cfg.scope, payer);
  const latest = await conn.getLatestBlockhash("confirmed");
  const message = new Transaction({ feePayer: payer, ...latest })
    .add(ComputeBudgetProgram.setComputeUnitLimit({ units: 400_000 })).compileMessage();
  const [{ value: fee }, rent, balance] = await Promise.all([
    conn.getFeeForMessage(message, "confirmed"),
    conn.getMinimumBalanceForRentExemption(165),
    conn.getBalanceAndContext(payer, "confirmed"),
  ]);
  if (fee === null || !Number.isSafeInteger(fee) || fee <= 0 || !Number.isSafeInteger(rent) || rent <= 0) return deny();
  // A signed payout has one additional Ed25519 verification. Give payout prep
  // three attempts and refund each seat enough fees for two failed attempts.
  const payout = 3 * ((winners + 1) * rent + (Math.ceil((winners + 1) / 3) + 2) * fee);
  const refund = (seats + 1) * rent + (3 * seats + 6) * fee;
  if (![payout, refund, balance.value, balance.context.slot, observedSlot].every(Number.isSafeInteger)) return deny();
  const reserved = await dbRpc<{ ok?: unknown }>("fund_sponsor_match", {
    p_scope: cfg.scope, p_payer: payer.toBase58(), p_match: address.toBase58(), p_observed_slot: observedSlot,
    p_payout: payout, p_refund: refund, p_balance: balance.value, p_balance_slot: balance.context.slot,
  });
  if (reserved?.ok !== true) return deny();
}

export async function hasMatchRecovery(payer: PublicKey, id: bigint): Promise<boolean> {
  const { scope } = config();
  const data = await dbSelect<{ match_address: string }>(
    `sponsor_match_holds?scope=eq.${encodeURIComponent(scope)}&payer=eq.${payer.toBase58()}&match_address=eq.${matchPda(id).toBase58()}&closed_at=is.null&select=match_address&limit=1`,
  );
  if (!Array.isArray(data)) return deny();
  return data.length === 1;
}

/** Recover orphaned holds after a confirmed close even if the close caller crashed. */
export async function reconcileClosedMatches(conn: Connection, payer: PublicKey) {
  const { scope } = config();
  const rows = await dbSelect<{ match_address: string }>(
    `sponsor_match_holds?scope=eq.${encodeURIComponent(scope)}&payer=eq.${payer.toBase58()}&closed_at=is.null&select=match_address&order=checked_at.asc,match_address.asc&limit=40`,
  );
  if (!Array.isArray(rows)) return deny();
  if (!rows.length) return;
  const addresses = rows.map((row) => new PublicKey(row.match_address));
  const { value, context } = await conn.getMultipleAccountsInfoAndContext(addresses, "finalized");
  if (value.length !== rows.length) return deny();
  // A transfer can leave plain SOL at a closed PDA. It does not reopen escrow.
  const missing = value.map((info) => info === null || (info.owner.equals(SystemProgram.programId) && info.data.length === 0));
  const result = await dbRpc("observe_sponsor_matches", {
    p_scope: scope, p_payer: payer.toBase58(), p_finalized_slot: context.slot,
    p_checked: rows.map((row) => row.match_address),
    p_missing: rows.filter((_, i) => missing[i]).map((row) => row.match_address),
  });
  if (result !== true) return deny();
}

export class BudgetWallet extends Wallet {
  constructor(payer: Keypair, private readonly conn: Connection) { super(payer); }
  override async signTransaction<T extends Transaction | VersionedTransaction>(tx: T): Promise<T> {
    if (!(tx instanceof Transaction)) return deny();
    await signSponsoredTransaction(this.conn, tx, this.payer);
    return tx;
  }
  override async signAllTransactions<T extends Transaction | VersionedTransaction>(txs: T[]): Promise<T[]> {
    for (const tx of txs) await this.signTransaction(tx);
    return txs;
  }
}
