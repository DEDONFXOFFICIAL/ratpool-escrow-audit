-- Requires the shared ledger in supabase/2026-11-24-sponsor-budget.sql.
begin;

create table public.sponsor_match_holds (
  scope text not null,
  match_address text not null,
  payer text not null,
  opened_slot bigint not null check (opened_slot > 0),
  payout_limit bigint not null check (payout_limit > 0),
  refund_limit bigint not null check (refund_limit > 0),
  payout_remaining bigint not null check (payout_remaining between 0 and payout_limit),
  refund_remaining bigint not null check (refund_remaining between 0 and refund_limit),
  checked_at timestamptz not null default clock_timestamp(),
  closed_at timestamptz,
  primary key (scope, match_address)
);
create index sponsor_open_match_holds on public.sponsor_match_holds (scope, payer, checked_at, match_address)
  where closed_at is null;
create index sponsor_settled_slot on public.sponsor_transactions (scope, payer, settled_slot desc)
  where settled_slot is not null;
alter table public.sponsor_match_holds enable row level security;
revoke all on public.sponsor_match_holds from public, anon, authenticated;
grant select on public.sponsor_match_holds to service_role;

alter table public.sponsor_transactions
  add column match_address text,
  add column match_bucket text check (match_bucket in ('payout', 'refund')),
  add constraint sponsor_match_bucket_has_match check (match_bucket is null or match_address is not null);

create function public.fund_sponsor_match(
  p_scope text, p_payer text, p_match text, p_observed_slot bigint,
  p_payout bigint, p_refund bigint, p_balance bigint, p_balance_slot bigint
) returns jsonb language plpgsql security definer set search_path = pg_catalog as $$
declare
  hold public.sponsor_match_holds%rowtype;
  extra_payout bigint;
  extra_refund bigint;
  held numeric;
  pending numeric;
begin
  if p_scope is null or length(p_scope) not between 1 and 160
    or p_payer is null or p_payer !~ '^[1-9A-HJ-NP-Za-km-z]{32,44}$'
    or p_match is null or p_match !~ '^[1-9A-HJ-NP-Za-km-z]{32,44}$'
    or p_observed_slot is null or p_observed_slot <= 0
    or p_balance_slot is null or p_balance_slot <= 0 or p_balance is null or p_balance < 0
    or p_payout is null or p_payout <= 0 or p_refund is null or p_refund <= 0 then
    raise exception 'invalid match sponsorship';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_scope, 0));
  select * into hold from public.sponsor_match_holds where scope = p_scope and match_address = p_match;
  if found and (hold.payer <> p_payer or hold.closed_at is not null) then
    return jsonb_build_object('ok', false, 'reason', 'match_unavailable');
  end if;
  extra_payout := greatest(0, p_payout - coalesce(hold.payout_limit, 0));
  extra_refund := greatest(0, p_refund - coalesce(hold.refund_limit, 0));
  if extra_payout = 0 and extra_refund = 0 then
    return jsonb_build_object('ok', true, 'reason', 'existing');
  end if;
  if p_balance_slot < greatest(p_observed_slot, coalesce((
    select max(settled_slot) from public.sponsor_transactions where scope = p_scope and payer = p_payer
  ), 0)) then
    return jsonb_build_object('ok', false, 'reason', 'stale_balance');
  end if;
  select coalesce(sum(payout_remaining::numeric + refund_remaining), 0) into held
    from public.sponsor_match_holds where scope = p_scope and payer = p_payer and closed_at is null;
  select coalesce(sum(quoted), 0) into pending from public.sponsor_transactions
    where scope = p_scope and payer = p_payer and state = 'pending';
  if p_balance::numeric < held + pending + extra_payout + extra_refund + 3000000 then
    return jsonb_build_object('ok', false, 'reason', 'balance');
  end if;
  insert into public.sponsor_match_holds (
    scope, match_address, payer, opened_slot, payout_limit, refund_limit, payout_remaining, refund_remaining
  ) values (p_scope, p_match, p_payer, p_observed_slot, p_payout, p_refund, p_payout, p_refund)
  on conflict (scope, match_address) do update set
    opened_slot = greatest(sponsor_match_holds.opened_slot, excluded.opened_slot),
    payout_limit = sponsor_match_holds.payout_limit + extra_payout,
    refund_limit = sponsor_match_holds.refund_limit + extra_refund,
    payout_remaining = sponsor_match_holds.payout_remaining + extra_payout,
    refund_remaining = sponsor_match_holds.refund_remaining + extra_refund;
  return jsonb_build_object('ok', true, 'reason', 'funded');
end $$;

create function public.reserve_sponsor_lifecycle_spend(
  p_scope text, p_signature text, p_payer text, p_cost bigint,
  p_balance bigint, p_balance_slot bigint, p_blockhash text, p_last_valid_height bigint,
  p_recovery boolean, p_daily_cap bigint, p_recovery_allowance bigint, p_floor bigint,
  p_match text, p_bucket text
) returns jsonb language plpgsql security definer set search_path = pg_catalog as $$
declare
  hold public.sponsor_match_holds%rowtype;
  prior public.sponsor_transactions%rowtype;
  held numeric;
  funded boolean := false;
  result jsonb;
begin
  if (p_match is null) <> (p_bucket is null)
    or (p_match is not null and (p_match !~ '^[1-9A-HJ-NP-Za-km-z]{32,44}$'
      or p_bucket not in ('payout', 'refund') or p_recovery is distinct from true)) then
    raise exception 'invalid match sponsorship binding';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_scope, 0));
  select * into hold from public.sponsor_match_holds where scope = p_scope and match_address = p_match;
  if found then
    if hold.payer <> p_payer or hold.closed_at is not null then
      return jsonb_build_object('ok', false, 'reason', 'match_unavailable');
    end if;
    funded := true;
  end if;
  select * into prior from public.sponsor_transactions where scope = p_scope and signature = p_signature;
  if found then
    if prior.match_address is distinct from p_match
      or prior.match_bucket is distinct from (case when funded then p_bucket end) then
      return jsonb_build_object('ok', false, 'reason', 'signature_binding');
    end if;
    return public.reserve_sponsor_spend(p_scope, p_signature, p_payer, p_cost,
      p_balance, p_balance_slot, p_blockhash, p_last_valid_height, p_recovery, p_daily_cap, p_recovery_allowance, p_floor);
  end if;
  select coalesce(sum(payout_remaining::numeric + refund_remaining), 0) into held
    from public.sponsor_match_holds where scope = p_scope and payer = p_payer and closed_at is null;
  if funded then
    if p_cost > (case when p_bucket = 'payout' then hold.payout_remaining else hold.refund_remaining end) then
      return jsonb_build_object('ok', false, 'reason', 'match_allowance');
    end if;
    -- Move this quote from the match to the pending transaction. The base
    -- ledger still enforces balance, blockhash, identity and total accounting.
    -- Previously funded recovery can proceed after the ordinary daily cap.
    held := held - p_cost;
  end if;
  if p_balance is not null and p_balance::numeric < held then
    return jsonb_build_object('ok', false, 'reason', 'balance');
  end if;
  result := public.reserve_sponsor_spend(p_scope, p_signature, p_payer, p_cost,
    (p_balance::numeric - held)::bigint, p_balance_slot, p_blockhash, p_last_valid_height, p_recovery,
    case when funded then 9223372036854775807::bigint else p_daily_cap end,
    p_recovery_allowance, p_floor);
  if result->>'ok' = 'true' then
    update public.sponsor_transactions set match_address = p_match, match_bucket = case when funded then p_bucket end
      where scope = p_scope and signature = p_signature;
    if funded then
      update public.sponsor_match_holds set
        payout_remaining = payout_remaining - case when p_bucket = 'payout' then p_cost else 0 end,
        refund_remaining = refund_remaining - case when p_bucket = 'refund' then p_cost else 0 end
        where scope = p_scope and match_address = p_match;
    end if;
  end if;
  return result;
end $$;

create function public.finish_sponsor_lifecycle_spend(
  p_scope text, p_signature text, p_actual bigint, p_finalized_slot bigint
) returns boolean language plpgsql security definer set search_path = pg_catalog as $$
declare prior public.sponsor_transactions%rowtype; adjustment bigint;
begin
  perform pg_advisory_xact_lock(hashtextextended(p_scope, 0));
  select * into prior from public.sponsor_transactions where scope = p_scope and signature = p_signature;
  if not public.finish_sponsor_spend(p_scope, p_signature, p_actual, p_finalized_slot) then return false; end if;
  if prior.state = 'pending' and prior.match_bucket is not null and p_actual is not null then
    adjustment := prior.quoted - p_actual;
    update public.sponsor_match_holds set
      payout_remaining = case when prior.match_bucket = 'payout'
        then greatest(0, payout_remaining + adjustment) else payout_remaining end,
      refund_remaining = case when prior.match_bucket = 'refund'
        then greatest(0, refund_remaining + adjustment) else refund_remaining end
      where scope = p_scope and match_address = prior.match_address and closed_at is null;
  end if;
  return true;
end $$;

-- Only after RPC finality establishes the match PDA is gone. In-flight
-- transactions still retain their independent pending quotes after closure.
create function public.observe_sponsor_matches(
  p_scope text, p_payer text, p_finalized_slot bigint, p_checked text[], p_missing text[]
) returns boolean language plpgsql security definer set search_path = pg_catalog as $$
begin
  if p_finalized_slot is null or p_finalized_slot <= 0 or p_checked is null
    or cardinality(p_checked) not between 1 and 40 or p_missing is null or not (p_missing <@ p_checked) then
    raise exception 'invalid match observation';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_scope, 0));
  update public.sponsor_match_holds set checked_at = clock_timestamp(),
    closed_at = case when match_address = any(p_missing) and opened_slot <= p_finalized_slot then clock_timestamp() end
    where scope = p_scope and payer = p_payer and closed_at is null and match_address = any(p_checked);
  return true;
end $$;

revoke execute on function public.reserve_sponsor_spend(text,text,text,bigint,bigint,bigint,text,bigint,boolean,bigint,bigint,bigint) from service_role;
revoke execute on function public.finish_sponsor_spend(text,text,bigint,bigint) from service_role;
revoke all on function public.fund_sponsor_match(text,text,text,bigint,bigint,bigint,bigint,bigint),
  public.reserve_sponsor_lifecycle_spend(text,text,text,bigint,bigint,bigint,text,bigint,boolean,bigint,bigint,bigint,text,text),
  public.finish_sponsor_lifecycle_spend(text,text,bigint,bigint),
  public.observe_sponsor_matches(text,text,bigint,text[],text[]) from public, anon, authenticated;
grant execute on function public.fund_sponsor_match(text,text,text,bigint,bigint,bigint,bigint,bigint),
  public.reserve_sponsor_lifecycle_spend(text,text,text,bigint,bigint,bigint,text,bigint,boolean,bigint,bigint,bigint,text,text),
  public.finish_sponsor_lifecycle_spend(text,text,bigint,bigint),
  public.observe_sponsor_matches(text,text,bigint,text[],text[]) to service_role;
notify pgrst, 'reload schema';
commit;
