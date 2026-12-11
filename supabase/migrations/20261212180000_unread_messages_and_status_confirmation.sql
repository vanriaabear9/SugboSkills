-- 1. Unread message counts per booking conversation.
-- 2. Freelancer project-status changes become requests that the client
--    confirms (or disputes) before they take effect.

-- ---------------------------------------------------------------------------
-- 1. Read tracking
-- ---------------------------------------------------------------------------
create table if not exists public.prototype_booking_message_reads (
  booking_id uuid not null references public.prototype_bookings (id) on delete cascade,
  user_id uuid not null references public.profiles (id) on delete cascade,
  last_read_at timestamptz not null default now(),
  primary key (booking_id, user_id)
);

alter table public.prototype_booking_message_reads enable row level security;

drop policy if exists "Users read their own message read markers" on public.prototype_booking_message_reads;
create policy "Users read their own message read markers"
on public.prototype_booking_message_reads for select
to authenticated
using (user_id = auth.uid());

grant select on public.prototype_booking_message_reads to authenticated;
revoke insert, update, delete on public.prototype_booking_message_reads from authenticated;

create or replace function public.mark_booking_messages_read(p_booking_id uuid)
returns boolean
language plpgsql
security definer
set search_path = public
set row_security = off
as $$
begin
  if not public.is_prototype_booking_participant(p_booking_id) then
    return false;
  end if;
  insert into public.prototype_booking_message_reads (booking_id, user_id, last_read_at)
  values (p_booking_id, auth.uid(), now())
  on conflict (booking_id, user_id) do update set last_read_at = excluded.last_read_at;
  return true;
end;
$$;

create or replace function public.get_unread_message_counts()
returns table (booking_id uuid, unread integer)
language sql
stable
security definer
set search_path = public
set row_security = off
as $$
  select m.booking_id, count(*)::integer as unread
  from public.prototype_booking_messages m
  join public.prototype_bookings b on b.id = m.booking_id
  left join public.prototype_booking_message_reads r
    on r.booking_id = m.booking_id and r.user_id = auth.uid()
  where m.sender_id <> auth.uid()
    and (r.last_read_at is null or m.created_at > r.last_read_at)
    and b.status not in ('Cancelled', 'Declined')
    and (
      b.client_id = auth.uid()
      or exists (
        select 1
        from public.profiles p
        where p.id = auth.uid()
          and p.role = 'freelancer'
          and p.status = 'active'
          and p.freelancer_id = b.freelancer_id
      )
    )
  group by m.booking_id;
$$;

revoke all on function public.mark_booking_messages_read(uuid) from public, anon;
revoke all on function public.get_unread_message_counts() from public, anon;
grant execute on function public.mark_booking_messages_read(uuid) to authenticated;
grant execute on function public.get_unread_message_counts() to authenticated;

-- ---------------------------------------------------------------------------
-- 2. Status changes confirmed by the client
-- ---------------------------------------------------------------------------
alter table public.prototype_bookings
  add column if not exists pending_project_status text,
  add column if not exists pending_status_requested_at timestamptz;

alter table public.prototype_bookings
  drop constraint if exists prototype_bookings_pending_project_status_check;
alter table public.prototype_bookings
  add constraint prototype_bookings_pending_project_status_check
  check (pending_project_status is null or pending_project_status in ('Submitted for Review', 'Submitted'));

-- Freelancer requests the next status. It is applied only after the client
-- confirms. Choosing the current status again withdraws a pending request.
drop function if exists public.update_prototype_booking_progress(uuid, text);

create function public.update_prototype_booking_progress(
  p_booking_id uuid,
  p_project_status text
)
returns boolean
language plpgsql
security definer
set search_path = public
set row_security = off
as $$
declare
  v_booking public.prototype_bookings%rowtype;
begin
  if not public.is_active_freelancer() then
    raise exception 'An active freelancer account is required.';
  end if;
  if p_project_status is null or p_project_status not in ('In Progress', 'Submitted for Review', 'Submitted') then
    raise exception 'Invalid project status.';
  end if;

  select b.* into v_booking
  from public.prototype_bookings b
  join public.profiles p
    on p.id = auth.uid()
   and p.role = 'freelancer'
   and p.status = 'active'
   and p.freelancer_id = b.freelancer_id
  where b.id = p_booking_id
    and b.status = 'Confirmed'
  for update of b;

  if not found then
    return false;
  end if;

  -- Same as the confirmed status: withdraw any pending request.
  if p_project_status = v_booking.project_status then
    if v_booking.pending_project_status is not null then
      update public.prototype_bookings
      set pending_project_status = null, pending_status_requested_at = null
      where id = p_booking_id;
      insert into public.prototype_booking_messages (booking_id, sender_id, body)
      values (p_booking_id, auth.uid(), format('↩️ Withdrew the request to change the status to "%s".', v_booking.pending_project_status));
    end if;
    return true;
  end if;

  if not (
    (v_booking.project_status = 'In Progress' and p_project_status = 'Submitted for Review')
    or (v_booking.project_status = 'Submitted for Review' and p_project_status = 'Submitted')
  ) then
    raise exception 'Status changes must follow the project workflow: In Progress, then Submitted for Review, then Submitted.';
  end if;

  update public.prototype_bookings
  set pending_project_status = p_project_status,
      pending_status_requested_at = now()
  where id = p_booking_id;

  insert into public.prototype_booking_messages (booking_id, sender_id, body)
  values (p_booking_id, auth.uid(), format('🔔 Status update: I marked this project as "%s". Please confirm it in your Order tracker.', p_project_status));

  return true;
end;
$$;

create or replace function public.respond_to_project_status_change(
  p_booking_id uuid,
  p_confirm boolean,
  p_note text default ''
)
returns boolean
language plpgsql
security definer
set search_path = public
set row_security = off
as $$
declare
  v_pending text;
  v_note text := left(btrim(coalesce(p_note, '')), 500);
begin
  if not public.is_active_client() then
    raise exception 'An active client account is required.';
  end if;
  if p_confirm is null then
    raise exception 'Choose to confirm or dispute the status change.';
  end if;
  if not p_confirm and v_note = '' then
    raise exception 'Tell the freelancer why you are disputing this status change.';
  end if;

  select pending_project_status into v_pending
  from public.prototype_bookings
  where id = p_booking_id
    and client_id = auth.uid()
    and status = 'Confirmed'
    and pending_project_status is not null
  for update;

  if v_pending is null then
    return false;
  end if;

  if p_confirm then
    update public.prototype_bookings
    set project_status = v_pending,
        pending_project_status = null,
        pending_status_requested_at = null
    where id = p_booking_id;
    insert into public.prototype_booking_messages (booking_id, sender_id, body)
    values (p_booking_id, auth.uid(),
      format('✅ Confirmed the status change to "%s".', v_pending)
      || case when v_note <> '' then ' ' || v_note else '' end);
  else
    update public.prototype_bookings
    set pending_project_status = null,
        pending_status_requested_at = null
    where id = p_booking_id;
    insert into public.prototype_booking_messages (booking_id, sender_id, body)
    values (p_booking_id, auth.uid(), format('⚠️ Disputed the status change to "%s": %s', v_pending, v_note));
  end if;

  return true;
end;
$$;

revoke all on function public.update_prototype_booking_progress(uuid, text) from public, anon;
revoke all on function public.respond_to_project_status_change(uuid, boolean, text) from public, anon;
grant execute on function public.update_prototype_booking_progress(uuid, text) to authenticated;
grant execute on function public.respond_to_project_status_change(uuid, boolean, text) to authenticated;

-- Freelancer booking list now includes the pending status request.
drop function if exists public.get_prototype_freelancer_bookings();

create function public.get_prototype_freelancer_bookings()
returns table (
  id uuid,
  reference text,
  client_name text,
  client_business text,
  freelancer_id text,
  title text,
  description text,
  requirements text,
  skill text,
  level text,
  booking_date date,
  deadline date,
  budget integer,
  rush_order boolean,
  rush_fee integer,
  status text,
  project_status text,
  pending_project_status text,
  pending_status_requested_at timestamptz,
  payment_status text,
  payment_released_at timestamptz,
  created_at timestamptz
)
language sql
stable
security definer
set search_path = public
set row_security = off
as $$
  select b.id, b.reference, b.client_name, b.client_business,
         b.freelancer_id, b.title, b.description,
         b.requirements, b.skill, b.level, b.booking_date, b.deadline,
         b.budget, b.rush_order, b.rush_fee, b.status, b.project_status,
         b.pending_project_status, b.pending_status_requested_at,
         b.payment_status, b.payment_released_at, b.created_at
  from public.prototype_bookings b
  join public.profiles p
    on p.freelancer_id = b.freelancer_id
   and p.id = auth.uid()
   and p.role = 'freelancer'
   and p.status = 'active'
  order by b.created_at desc;
$$;

revoke all on function public.get_prototype_freelancer_bookings() from public, anon;
grant execute on function public.get_prototype_freelancer_bookings() to authenticated;

notify pgrst, 'reload schema';
