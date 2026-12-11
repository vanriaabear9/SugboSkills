-- Limit each booking's deadline to the maximum working days (Mon-Fri,
-- counted after the booking date) for its skill and level.
-- NOT VALID: existing bookings keep their current deadlines.

create or replace function public.prototype_work_days_between(p_start date, p_finish date)
returns integer
language sql
immutable
set search_path = public
as $$
  select count(*)::integer
  from generate_series(p_start + 1, p_finish, interval '1 day') as d
  where extract(isodow from d) < 6;
$$;

create or replace function public.prototype_max_work_days(p_skill text, p_level text)
returns integer
language sql
immutable
set search_path = public
as $$
  select case
    when p_skill in ('Graphic Design', 'Photo Editing') then
      case p_level when 'Intermediate' then 3 when 'Advanced' then 5 end
    when p_skill = 'Video Editing' then
      case p_level when 'Intermediate' then 3 when 'Advanced' then 7 end
    when p_skill in ('Web Design and Development', 'CAD and 3d Modelling', 'CAD and 3d Modeling', 'CAD and 3D Modeling') then
      case p_level when 'Intermediate' then 7 when 'Advanced' then 14 end
  end;
$$;

alter table public.prototype_bookings
  drop constraint if exists prototype_bookings_work_day_limit_check;

alter table public.prototype_bookings
  add constraint prototype_bookings_work_day_limit_check
  check (
    public.prototype_max_work_days(skill, level) is not null
    and public.prototype_work_days_between(booking_date, deadline)
        <= public.prototype_max_work_days(skill, level)
  ) not valid;

notify pgrst, 'reload schema';
