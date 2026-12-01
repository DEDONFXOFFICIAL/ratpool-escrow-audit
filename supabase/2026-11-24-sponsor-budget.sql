-- Apply before enabling api/_sponsorBudget.ts in production.
-- All instances and fee-payer keys share a single network/program daily cap.
-- Pending signed transactions remain liabilities across midnight.
begin;

create table if not exists public.sponsor_days (
  scope text not null,
  day date not null,
  charged bigint not null default 0 check (charged >= 0),
  normal_charged bigint not null default 0 check (normal_charged >= 0),
  primary key (scope, day)
);
create table if not exists public.sponsor_transactions (
  scope text not null,
  signature text not null,
  payer text not null,
  day date not null,
  quoted bigint not null check (quoted > 0),
  charged bigint not null check (charged >= 0),
  blockhash text not null,
  last_valid_height bigint not null check (last_valid_height > 0),
  recovery boolean not null,
  state text not null default 'pending' check (state in ('pending', 'spent', 'expired')),
  created_at timestamptz not null default now(),
  primary key (scope, signature)
);
create index if not exists sponsor_pending on public.sponsor_transactions (scope, payer, created_at) where state = 'pending';
alter table public.sponsor_transactions add column if not exists settled_slot bigint check (settled_slot > 0);
alter table public.sponsor_days enable row level security;
alter table public.sponsor_transactions enable row level security;
revoke all on public.sponsor_days, public.sponsor_transactions from public, anon, authenticated;
grant select on public.sponsor_days, public.sponsor_transactions to service_role;

drop function if exists public.reserve_sponsor_spend(text,text,text,bigint,bigint,text,bigint,boolean,bigint,bigint,bigint);
drop function if exists public.finish_sponsor_spend(text,text,bigint);
create or replace function public.reserve_sponsor_spend(
  p_scope text, p_signature text, p_payer text, p_cost bigint,
  p_balance bigint, p_balance_slot bigint, p_blockhash text, p_last_valid_height bigint,
  p_recovery boolean, p_daily_cap bigint, p_recovery_allowance bigint,
  p_floor bigint
) returns jsonb language plpgsql security definer set search_path = pg_catalog, public as $$
declare
  today date := (now() at time zone 'UTC')::date;
  prior public.sponsor_transactions%rowtype;
  daily public.sponsor_days%rowtype;
  pending numeric;
  settled_at bigint;
begin
  if p_scope is null or length(p_scope) not between 1 and 160
    or p_signature is null or p_signature !~ '^[1-9A-HJ-NP-Za-km-z]{64,90}$'
    or p_payer is null or p_payer !~ '^[1-9A-HJ-NP-Za-km-z]{32,44}$'
    or p_blockhash is null or p_blockhash !~ '^[1-9A-HJ-NP-Za-km-z]{32,44}$'
    or p_cost is null or p_cost <= 0 or p_balance is null or p_balance < 0
    or p_balance_slot is null or p_balance_slot <= 0
    or p_last_valid_height is null or p_last_valid_height <= 0
    or p_recovery is null or p_daily_cap is null or p_daily_cap <= 0
    or p_recovery_allowance is null or p_recovery_allowance < 0 or p_recovery_allowance > p_daily_cap
    or p_floor is null or p_floor < 0 then
    raise exception 'invalid sponsor reservation';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_scope, 0));
  select * into prior from public.sponsor_transactions where scope = p_scope and signature = p_signature;
  if found then
    -- A retry never spends another slot. A spent/expired tx cannot be renewed.
    return jsonb_build_object('ok', prior.state = 'pending' and prior.payer = p_payer
      and prior.quoted = p_cost and prior.blockhash = p_blockhash
      and prior.last_valid_height = p_last_valid_height and prior.recovery = p_recovery,
      'reason', 'existing');
  end if;
  insert into public.sponsor_days (scope, day) values (p_scope, today) on conflict do nothing;
  select * into daily from public.sponsor_days where scope = p_scope and day = today for update;
  select coalesce(sum(quoted), 0) into pending from public.sponsor_transactions
    where scope = p_scope and payer = p_payer and state = 'pending';
  select coalesce(max(settled_slot), 0) into settled_at from public.sponsor_transactions
    where scope = p_scope and payer = p_payer;
  -- Another instance may have reconciled a finalized spend after this
  -- caller read its balance. Never reuse a balance from before that spend.
  if p_balance_slot < settled_at then
    return jsonb_build_object('ok', false, 'reason', 'stale_balance');
  end if;
  if p_balance::numeric < pending + p_cost + p_floor then
    return jsonb_build_object('ok', false, 'reason', 'balance');
  end if;
  if daily.charged::numeric + p_cost > p_daily_cap
    or (not p_recovery and daily.normal_charged::numeric + p_cost > p_daily_cap - p_recovery_allowance) then
    return jsonb_build_object('ok', false, 'reason', 'daily');
  end if;
  insert into public.sponsor_transactions
    (scope, signature, payer, day, quoted, charged, blockhash, last_valid_height, recovery)
    values (p_scope, p_signature, p_payer, today, p_cost, p_cost, p_blockhash, p_last_valid_height, p_recovery);
  update public.sponsor_days set charged = charged + p_cost,
    normal_charged = normal_charged + case when p_recovery then 0 else p_cost end
    where scope = p_scope and day = today;
  return jsonb_build_object('ok', true, 'reason', 'reserved');
end $$;

create or replace function public.finish_sponsor_spend(p_scope text, p_signature text, p_actual bigint, p_finalized_slot bigint)
returns boolean language plpgsql security definer set search_path = pg_catalog, public as $$
declare prior public.sponsor_transactions%rowtype;
begin
  if p_actual is not null and p_actual < 0 then raise exception 'negative spend'; end if;
  if p_finalized_slot is null or p_finalized_slot <= 0 then raise exception 'missing finalized slot'; end if;
  perform pg_advisory_xact_lock(hashtextextended(p_scope, 0));
  select * into prior from public.sponsor_transactions where scope = p_scope and signature = p_signature for update;
  if not found then return false; end if;
  if prior.state <> 'pending' then return true; end if;
  -- Unknown history after blockhash expiry frees the pending balance hold,
  -- but retains the worst-case daily charge. Absence is not proof of no spend.
  if p_actual is not null then
    update public.sponsor_days set charged = charged + p_actual - prior.charged,
      normal_charged = normal_charged + case when prior.recovery then 0 else p_actual - prior.charged end
      where scope = prior.scope and day = prior.day;
  end if;
  update public.sponsor_transactions set
    state = case when p_actual is null then 'expired' else 'spent' end,
    charged = coalesce(p_actual, charged), settled_slot = p_finalized_slot
    where scope = p_scope and signature = p_signature;
  return true;
end $$;

revoke all on function public.reserve_sponsor_spend(text,text,text,bigint,bigint,bigint,text,bigint,boolean,bigint,bigint,bigint) from public, anon, authenticated;
revoke all on function public.finish_sponsor_spend(text,text,bigint,bigint) from public, anon, authenticated;
grant execute on function public.reserve_sponsor_spend(text,text,text,bigint,bigint,bigint,text,bigint,boolean,bigint,bigint,bigint) to service_role;
grant execute on function public.finish_sponsor_spend(text,text,bigint,bigint) to service_role;
notify pgrst, 'reload schema';
commit;
