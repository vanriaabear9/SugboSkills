-- Booking budgets now follow a per-skill price table instead of one
-- range per level. Existing bookings keep their original budgets
-- (the new constraint is NOT VALID, so it only checks new or edited rows).

do $$
declare
  c record;
begin
  for c in
    select con.conname
    from pg_constraint con
    where con.conrelid = 'public.prototype_bookings'::regclass
      and con.contype = 'c'
      and pg_get_constraintdef(con.oid) ilike '%budget%'
  loop
    execute format('alter table public.prototype_bookings drop constraint %I', c.conname);
  end loop;
end;
$$;

alter table public.prototype_bookings
  add constraint prototype_bookings_skill_price_check
  check (
    case
      when skill in ('CAD and 3d Modelling', 'CAD and 3d Modeling', 'CAD and 3D Modeling') then
        (level = 'Intermediate' and budget between 600 and 1000)
        or (level = 'Advanced' and budget between 1200 and 2000)
      when skill = 'Graphic Design' then
        (level = 'Intermediate' and budget between 300 and 800)
        or (level = 'Advanced' and budget between 900 and 1800)
      when skill = 'Video Editing' then
        (level = 'Intermediate' and budget between 500 and 1000)
        or (level = 'Advanced' and budget between 1200 and 2500)
      when skill = 'Web Design and Development' then
        (level = 'Intermediate' and budget between 1500 and 3000)
        or (level = 'Advanced' and budget between 3500 and 6000)
      when skill = 'Photo Editing' then
        (level = 'Intermediate' and budget between 400 and 900)
        or (level = 'Advanced' and budget between 1000 and 2100)
      else false
    end
  ) not valid;

notify pgrst, 'reload schema';
