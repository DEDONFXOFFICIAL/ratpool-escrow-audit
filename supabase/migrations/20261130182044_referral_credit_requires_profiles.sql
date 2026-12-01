-- A verified invite can outlive the referred profile. Such an invite must
-- not abort all referral credits and leave a confirmed payout unrecorded.
begin;
create or replace function public.credit_referral_points(
  p_network text, p_program_id text, p_kind text, p_source_key text, p_friend text, p_started_at timestamptz
) returns integer language plpgsql security invoker set search_path = '' as $$
declare parent text; award integer; inserted integer;
begin
  if p_network is null or p_network not in ('devnet', 'mainnet-beta', 'localnet')
    or p_kind is null or p_kind not in ('paid', 'free') or p_started_at is null
    or p_source_key is null or length(p_source_key) not between 1 and 160
    or p_program_id is null or (p_kind = 'free' and p_program_id <> '')
    or (p_kind = 'paid' and length(p_program_id) not between 32 and 44) then
    raise exception 'Invalid referral point source';
  end if;
  select r.referrer_wallet into parent from public.referrals r
    join public.profiles referrer on referrer.wallet = r.referrer_wallet
    join public.profiles referred on referred.wallet = r.referred_wallet
    where r.referred_wallet = p_friend and r.referrer_wallet <> p_friend
      and r.verified_at is not null and r.created_at <= p_started_at
    for key share of referrer, referred;
  if not found then return 0; end if;
  award := case p_kind when 'paid' then 20 else 5 end;
  insert into public.referral_points_ledger(network, program_id, source_kind, source_key,
    referred_wallet, referrer_wallet, points)
    values(p_network, p_program_id, p_kind, p_source_key, p_friend, parent, award)
    on conflict do nothing;
  get diagnostics inserted = row_count;
  if inserted = 0 then return 0; end if;
  insert into public.referral_points_totals(network, wallet, points, paid_wins, free_wins)
    values(p_network, parent, award, case when p_kind = 'paid' then 1 else 0 end,
      case when p_kind = 'free' then 1 else 0 end)
    on conflict (network, wallet) do update set
      points = referral_points_totals.points + excluded.points,
      paid_wins = referral_points_totals.paid_wins + excluded.paid_wins,
      free_wins = referral_points_totals.free_wins + excluded.free_wins;
  return award;
end $$;

revoke all on function public.credit_referral_points(text,text,text,text,text,timestamptz)
  from public, anon, authenticated;
grant execute on function public.credit_referral_points(text,text,text,text,text,timestamptz) to service_role;
commit;
