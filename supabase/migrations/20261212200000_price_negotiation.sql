-- Price negotiation in project chat.
-- The freelancer proposes a new price (within the price table range for the
-- booking's skill and level, in PHP 100 steps). Only the client can accept or
-- decline. On accept the booking budget (and rush fee, for rush orders)
-- changes. On decline the freelancer continues at the current price or cancels
-- the booking. Negotiation is only possible before the test escrow is funded.

create table if not exists public.prototype_price_offers (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null references public.prototype_bookings (id) on delete cascade,
  proposed_by uuid not null references public.profiles (id) on delete cascade,
  old_budget integer not null,
  new_budget integer not null,
  status text not null default 'pending'
    check (status in ('pending', 'accepted', 'declined', 'withdrawn', 'continued', 'cancelled')),
  created_at timestamptz not null default now(),
  responded_at timestamptz,
  check (new_budget <> old_budget and new_budget % 100 = 0)
);

create index if not exists prototype_price_offers_booking
  on public.prototype_price_offers (booking_id, created_at);

-- At most one open offer (pending, or declined and awaiting the freelancer's
-- decision) per booking.
create unique index if not exists prototype_price_offers_one_open
  on public.prototype_price_offers (booking_id)
  where status in ('pending', 'declined');

alter table public.prototype_price_offers enable row level security;

drop policy if exists "Booking participants read price offers" on public.prototype_price_offers;
create policy "Booking participants read price offers"
on public.prototype_price_offers for select
to authenticated
using (public.can_view_booking_references(booking_id::text));

grant select on public.prototype_price_offers to authenticated;
revoke insert, update, delete on public.prototype_price_offers from authenticated;

-- Price range from the price table (same values as the booking trigger).
create or replace function public.prototype_price_range(p_skill text, p_level text, out min_price integer, out max_price integer)
language sql
immutable
set search_path = public
as $$
  select r.min_price, r.max_price
  from (values
    ('CAD and 3d Modelling', 'Intermediate', 600, 1000), ('CAD and 3d Modelling', 'Advanced', 1200, 2000),
    ('CAD and 3d Modeling', 'Intermediate', 600, 1000), ('CAD and 3d Modeling', 'Advanced', 1200, 2000),
    ('CAD and 3D Modeling', 'Intermediate', 600, 1000), ('CAD and 3D Modeling', 'Advanced', 1200, 2000),
    ('Graphic Design', 'Intermediate', 300, 800), ('Graphic Design', 'Advanced', 900, 1800),
    ('Video Editing', 'Intermediate', 500, 1000), ('Video Editing', 'Advanced', 1200, 2500),
    ('Web Design and Development', 'Intermediate', 1500, 3000), ('Web Design and Development', 'Advanced', 3500, 6000),
    ('Photo Editing', 'Intermediate', 400, 900), ('Photo Editing', 'Advanced', 1000, 2100)
  ) as r(skill, level, min_price, max_price)
  where r.skill = p_skill and r.level = p_level;
$$;

-- The signed-in freelancer's booking, locked, if it is theirs.
create or replace function public.freelancer_owned_booking(p_booking_id uuid)
returns public.prototype_bookings
language sql
security definer
set search_path = public
set row_security = off
as $$
  select b.*
  from public.prototype_bookings b
  join public.profiles p
    on p.id = auth.uid()
   and p.role = 'freelancer'
   and p.status = 'active'
   and p.freelancer_id = b.freelancer_id
  where b.id = p_booking_id;
$$;

revoke all on function public.freelancer_owned_booking(uuid) from public, anon, authenticated;

create or replace function public.propose_price_offer(p_booking_id uuid, p_new_budget integer)
returns uuid
language plpgsql
security definer
set search_path = public
set row_security = off
as $$
declare
  v_booking public.prototype_bookings%rowtype;
  v_range record;
  v_offer_id uuid;
begin
  if not public.is_active_freelancer() then
    raise exception 'An active freelancer account is required.';
  end if;

  v_booking := public.freelancer_owned_booking(p_booking_id);
  if v_booking.id is null then
    raise exception 'This booking is not assigned to you.';
  end if;
  perform 1 from public.prototype_bookings where id = p_booking_id for update;

  if v_booking.status not in ('Pending', 'Confirmed')
     or v_booking.payment_status <> 'Unpaid'
     or v_booking.project_status in ('Submitted', 'Completed', 'Cancelled') then
    raise exception 'Prices can only be negotiated before the client funds the test escrow.';
  end if;

  select * into v_range from public.prototype_price_range(v_booking.skill, v_booking.level);
  if v_range.min_price is null then
    raise exception 'No price range is set for this skill and level.';
  end if;
  if p_new_budget is null or p_new_budget % 100 <> 0
     or p_new_budget < v_range.min_price or p_new_budget > v_range.max_price then
    raise exception 'Offer a price from % to % PHP in steps of 100.', v_range.min_price, v_range.max_price;
  end if;
  if p_new_budget = v_booking.budget then
    raise exception 'The offer must be different from the current price.';
  end if;
  if exists (
    select 1 from public.prototype_price_offers
    where booking_id = p_booking_id and status in ('pending', 'declined')
  ) then
    raise exception 'Resolve the current price offer first.';
  end if;

  insert into public.prototype_price_offers (booking_id, proposed_by, old_budget, new_budget)
  values (p_booking_id, auth.uid(), v_booking.budget, p_new_budget)
  returning id into v_offer_id;

  insert into public.prototype_booking_messages (booking_id, sender_id, body)
  values (p_booking_id, auth.uid(),
    format('💰 Price offer: I''d like to change the price from ₱%s to ₱%s. Please accept or decline it in this chat.',
      to_char(v_booking.budget, 'FM999,999'), to_char(p_new_budget, 'FM999,999')));

  return v_offer_id;
end;
$$;

create or replace function public.respond_to_price_offer(p_offer_id uuid, p_accept boolean)
returns boolean
language plpgsql
security definer
set search_path = public
set row_security = off
as $$
declare
  v_offer public.prototype_price_offers%rowtype;
  v_booking public.prototype_bookings%rowtype;
  v_percent integer;
begin
  if not public.is_active_client() then
    raise exception 'An active client account is required.';
  end if;
  if p_accept is null then
    raise exception 'Choose to accept or decline the offer.';
  end if;

  select o.* into v_offer
  from public.prototype_price_offers o
  where o.id = p_offer_id and o.status = 'pending'
  for update;
  if not found then
    return false;
  end if;

  select b.* into v_booking
  from public.prototype_bookings b
  where b.id = v_offer.booking_id and b.client_id = auth.uid()
  for update;
  if not found then
    return false;
  end if;

  if not p_accept then
    update public.prototype_price_offers
    set status = 'declined', responded_at = now()
    where id = p_offer_id;
    insert into public.prototype_booking_messages (booking_id, sender_id, body)
    values (v_booking.id, auth.uid(),
      format('❌ Declined the price offer of ₱%s.', to_char(v_offer.new_budget, 'FM999,999')));
    return true;
  end if;

  if v_booking.status not in ('Pending', 'Confirmed') or v_booking.payment_status <> 'Unpaid' then
    raise exception 'This booking can no longer change price.';
  end if;
  if v_booking.budget <> v_offer.old_budget then
    raise exception 'The price changed since this offer was made.';
  end if;

  if v_booking.rush_order then
    v_percent := public.prototype_rush_fee_percent(
      v_booking.skill, v_booking.level,
      public.prototype_work_days_between(v_booking.booking_date, v_booking.deadline));
  end if;

  update public.prototype_bookings
  set budget = v_offer.new_budget,
      rush_fee = case when v_booking.rush_order then v_offer.new_budget * coalesce(v_percent, 0) / 100 else 0 end
  where id = v_booking.id;

  update public.prototype_price_offers
  set status = 'accepted', responded_at = now()
  where id = p_offer_id;

  insert into public.prototype_booking_messages (booking_id, sender_id, body)
  values (v_booking.id, auth.uid(),
    format('✅ Accepted the price offer. The project price is now ₱%s.', to_char(v_offer.new_budget, 'FM999,999')));
  return true;
end;
$$;

-- Freelancer withdraws a pending offer, or decides after a decline:
-- 'continue' at the current price, or 'cancel' the booking.
create or replace function public.resolve_price_offer(p_offer_id uuid, p_action text)
returns boolean
language plpgsql
security definer
set search_path = public
set row_security = off
as $$
declare
  v_offer public.prototype_price_offers%rowtype;
  v_booking public.prototype_bookings%rowtype;
begin
  if not public.is_active_freelancer() then
    raise exception 'An active freelancer account is required.';
  end if;
  if p_action is null or p_action not in ('withdraw', 'continue', 'cancel') then
    raise exception 'Choose withdraw, continue, or cancel.';
  end if;

  select o.* into v_offer
  from public.prototype_price_offers o
  where o.id = p_offer_id
    and o.status = case when p_action = 'withdraw' then 'pending' else 'declined' end
  for update;
  if not found then
    return false;
  end if;

  v_booking := public.freelancer_owned_booking(v_offer.booking_id);
  if v_booking.id is null then
    return false;
  end if;

  if p_action = 'withdraw' then
    update public.prototype_price_offers set status = 'withdrawn', responded_at = now() where id = p_offer_id;
    insert into public.prototype_booking_messages (booking_id, sender_id, body)
    values (v_booking.id, auth.uid(), format('↩️ Withdrew the price offer of ₱%s.', to_char(v_offer.new_budget, 'FM999,999')));
    return true;
  end if;

  if p_action = 'continue' then
    update public.prototype_price_offers set status = 'continued', responded_at = now() where id = p_offer_id;
    insert into public.prototype_booking_messages (booking_id, sender_id, body)
    values (v_booking.id, auth.uid(), format('👍 I''ll continue the project at the current price of ₱%s.', to_char(v_booking.budget, 'FM999,999')));
    return true;
  end if;

  -- cancel
  if v_booking.status not in ('Pending', 'Confirmed') or v_booking.payment_status <> 'Unpaid' then
    raise exception 'This booking can no longer be cancelled here. Contact SugboSkills support.';
  end if;
  insert into public.prototype_booking_messages (booking_id, sender_id, body)
  values (v_booking.id, auth.uid(), '🚫 Cancelled the booking after the price offer was declined.');
  update public.prototype_price_offers set status = 'cancelled', responded_at = now() where id = p_offer_id;
  update public.prototype_bookings
  set status = 'Cancelled', project_status = 'Cancelled',
      pending_project_status = null, pending_status_requested_at = null
  where id = v_booking.id;
  return true;
end;
$$;

revoke all on function public.prototype_price_range(text, text) from public, anon;
revoke all on function public.propose_price_offer(uuid, integer) from public, anon;
revoke all on function public.respond_to_price_offer(uuid, boolean) from public, anon;
revoke all on function public.resolve_price_offer(uuid, text) from public, anon;
grant execute on function public.prototype_price_range(text, text) to authenticated;
grant execute on function public.propose_price_offer(uuid, integer) to authenticated;
grant execute on function public.respond_to_price_offer(uuid, boolean) to authenticated;
grant execute on function public.resolve_price_offer(uuid, text) to authenticated;

notify pgrst, 'reload schema';
