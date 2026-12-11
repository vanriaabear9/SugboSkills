-- Rush orders.
-- Standard orders use the full working-day deadline for their skill and level.
-- Rush orders pick an earlier deadline inside a rush window; the longest rush
-- option costs 20% of the price and each working day sooner adds 5%.
--   Graphic Design, Photo Editing, Video Editing: 1-2 working days
--   Web Development, CAD (Intermediate): 3-6 working days
--   Web Development, CAD (Advanced):     7-13 working days

alter table public.prototype_bookings
  add column if not exists rush_order boolean not null default false,
  add column if not exists rush_fee integer not null default 0;

create or replace function public.prototype_rush_fee_percent(
  p_skill text,
  p_level text,
  p_work_days integer
)
returns integer
language sql
immutable
set search_path = public
as $$
  with rush_window as (
    select case
      when p_skill in ('Graphic Design', 'Photo Editing', 'Video Editing') then 1
      when p_skill in ('Web Design and Development', 'CAD and 3d Modelling', 'CAD and 3d Modeling', 'CAD and 3D Modeling') then
        case p_level when 'Intermediate' then 3 when 'Advanced' then 7 end
    end as min_days,
    case
      when p_skill in ('Graphic Design', 'Photo Editing', 'Video Editing') then 2
      when p_skill in ('Web Design and Development', 'CAD and 3d Modelling', 'CAD and 3d Modeling', 'CAD and 3D Modeling') then
        case p_level when 'Intermediate' then 6 when 'Advanced' then 13 end
    end as max_days
  )
  select case
    when p_level in ('Intermediate', 'Advanced')
     and p_work_days between min_days and max_days
      then 20 + 5 * (max_days - p_work_days)
  end
  from rush_window;
$$;

revoke all on function public.prototype_rush_fee_percent(text, text, integer) from public, anon;
grant execute on function public.prototype_rush_fee_percent(text, text, integer) to authenticated;

-- Booking terms (price range, deadline, rush fee) are checked by a trigger
-- instead of CHECK constraints. Postgres re-checks NOT VALID constraints on every
-- UPDATE, which would block status changes (accept, progress, payment) on older
-- bookings created under earlier rules. The trigger validates new bookings, and
-- existing bookings only when their terms change.
alter table public.prototype_bookings
  drop constraint if exists prototype_bookings_skill_price_check;
alter table public.prototype_bookings
  drop constraint if exists prototype_bookings_work_day_limit_check;
alter table public.prototype_bookings
  drop constraint if exists prototype_bookings_rush_fee_check;
alter table public.prototype_bookings
  drop constraint if exists prototype_bookings_rush_deadline_check;

create or replace function public.validate_prototype_booking_terms()
returns trigger
language plpgsql
set search_path = public
as $$
declare
  v_min integer;
  v_max integer;
  v_work_days integer;
  v_standard_days integer;
  v_percent integer;
begin
  if tg_op = 'UPDATE'
     and (new.skill, new.level, new.budget, new.booking_date, new.deadline, new.rush_order, new.rush_fee)
         is not distinct from
         (old.skill, old.level, old.budget, old.booking_date, old.deadline, old.rush_order, old.rush_fee) then
    return new;
  end if;

  select r.min_price, r.max_price into v_min, v_max
  from (values
    ('CAD and 3d Modelling', 'Intermediate', 600, 1000), ('CAD and 3d Modelling', 'Advanced', 1200, 2000),
    ('CAD and 3d Modeling', 'Intermediate', 600, 1000), ('CAD and 3d Modeling', 'Advanced', 1200, 2000),
    ('CAD and 3D Modeling', 'Intermediate', 600, 1000), ('CAD and 3D Modeling', 'Advanced', 1200, 2000),
    ('Graphic Design', 'Intermediate', 300, 800), ('Graphic Design', 'Advanced', 900, 1800),
    ('Video Editing', 'Intermediate', 500, 1000), ('Video Editing', 'Advanced', 1200, 2500),
    ('Web Design and Development', 'Intermediate', 1500, 3000), ('Web Design and Development', 'Advanced', 3500, 6000),
    ('Photo Editing', 'Intermediate', 400, 900), ('Photo Editing', 'Advanced', 1000, 2100)
  ) as r(skill, level, min_price, max_price)
  where r.skill = new.skill and r.level = new.level;

  if v_min is null then
    raise exception 'No price range is set for % (%).', new.skill, new.level;
  end if;
  if new.budget is null or new.budget < v_min or new.budget > v_max then
    raise exception 'Budget for % (%) must be between % and % PHP.', new.skill, new.level, v_min, v_max;
  end if;

  v_work_days := public.prototype_work_days_between(new.booking_date, new.deadline);
  v_standard_days := public.prototype_max_work_days(new.skill, new.level);

  if new.rush_order then
    v_percent := public.prototype_rush_fee_percent(new.skill, new.level, v_work_days);
    if v_percent is null then
      raise exception 'That rush deadline is not available for % (%).', new.skill, new.level;
    end if;
    if new.rush_fee * 100 <> new.budget * v_percent then
      raise exception 'Rush fee must be % percent of the budget for a % working day deadline.', v_percent, v_work_days;
    end if;
  else
    if new.rush_fee <> 0 then
      raise exception 'Only rush orders can have a rush fee.';
    end if;
    if v_work_days <> v_standard_days then
      raise exception 'Standard orders use a % working day deadline. Choose a rush order for an earlier deadline.', v_standard_days;
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists validate_prototype_booking_terms on public.prototype_bookings;
create trigger validate_prototype_booking_terms
before insert or update on public.prototype_bookings
for each row execute function public.validate_prototype_booking_terms();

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
