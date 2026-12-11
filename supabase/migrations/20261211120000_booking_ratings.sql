-- Two-way ratings after an order completes (all 7 tracker steps done).
-- The client rates the freelancer and the freelancer rates the client.
-- Each side can see the other's rating only after submitting their own.

create table if not exists public.prototype_booking_ratings (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null references public.prototype_bookings (id) on delete cascade,
  rater_id uuid not null references public.profiles (id) on delete cascade,
  rater_role text not null check (rater_role in ('client', 'freelancer')),
  score smallint not null check (score between 1 and 5),
  comment text not null default '' check (char_length(comment) <= 500),
  created_at timestamptz not null default now(),
  unique (booking_id, rater_role)
);

create index if not exists prototype_booking_ratings_booking
  on public.prototype_booking_ratings (booking_id);

alter table public.prototype_booking_ratings enable row level security;

create or replace function public.prototype_booking_rater_role(p_booking_id uuid)
returns text
language sql
stable
security definer
set search_path = public
set row_security = off
as $$
  select case
    when b.client_id = auth.uid() then 'client'
    when exists (
      select 1
      from public.profiles p
      where p.id = auth.uid()
        and p.role = 'freelancer'
        and p.status = 'active'
        and p.freelancer_id = b.freelancer_id
    ) then 'freelancer'
    else null
  end
  from public.prototype_bookings b
  where b.id = p_booking_id;
$$;

create or replace function public.has_rated_prototype_booking(p_booking_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
set row_security = off
as $$
  select exists (
    select 1
    from public.prototype_booking_ratings r
    where r.booking_id = p_booking_id
      and r.rater_id = auth.uid()
  );
$$;

drop policy if exists "Participants read ratings after rating" on public.prototype_booking_ratings;
create policy "Participants read ratings after rating"
on public.prototype_booking_ratings for select
to authenticated
using (
  rater_id = auth.uid()
  or public.is_active_admin()
  or (
    public.prototype_booking_rater_role(booking_id) is not null
    and public.has_rated_prototype_booking(booking_id)
  )
);

grant select on public.prototype_booking_ratings to authenticated;
revoke insert, update, delete on public.prototype_booking_ratings from authenticated;

create or replace function public.submit_prototype_booking_rating(
  p_booking_id uuid,
  p_score integer,
  p_comment text
)
returns boolean
language plpgsql
security definer
set search_path = public
set row_security = off
as $$
declare
  v_role text;
  v_comment text := btrim(coalesce(p_comment, ''));
  inserted_count integer;
begin
  if p_score is null or p_score not between 1 and 5 then
    raise exception 'Rating must be between 1 and 5 stars.';
  end if;
  if char_length(v_comment) > 500 then
    raise exception 'Rating comment must be 500 characters or fewer.';
  end if;

  v_role := public.prototype_booking_rater_role(p_booking_id);
  if v_role is null then
    raise exception 'Only the client or freelancer on this booking can rate it.';
  end if;
  if v_role = 'client' and not public.is_active_client() then
    raise exception 'An active client account is required.';
  end if;

  if not exists (
    select 1
    from public.prototype_bookings b
    where b.id = p_booking_id
      and b.status = 'Completed'
      and b.payment_status = 'Released (Test)'
  ) then
    raise exception 'Ratings open after the order is completed.';
  end if;

  insert into public.prototype_booking_ratings (booking_id, rater_id, rater_role, score, comment)
  values (p_booking_id, auth.uid(), v_role, p_score, v_comment)
  on conflict (booking_id, rater_role) do nothing;

  get diagnostics inserted_count = row_count;
  return inserted_count = 1;
end;
$$;

revoke all on function public.prototype_booking_rater_role(uuid) from public, anon;
revoke all on function public.has_rated_prototype_booking(uuid) from public, anon;
revoke all on function public.submit_prototype_booking_rating(uuid, integer, text) from public, anon;
grant execute on function public.prototype_booking_rater_role(uuid) to authenticated;
grant execute on function public.has_rated_prototype_booking(uuid) to authenticated;
grant execute on function public.submit_prototype_booking_rating(uuid, integer, text) to authenticated;

notify pgrst, 'reload schema';
