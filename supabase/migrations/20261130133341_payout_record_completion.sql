alter table public.matches
  add column if not exists payout_recorded_at timestamptz;

comment on column public.matches.payout_recorded_at is
  'Set by the settlement service after match, placement and referral records are written. A settled vault may be closed once this marker is present.';

notify pgrst, 'reload schema';
