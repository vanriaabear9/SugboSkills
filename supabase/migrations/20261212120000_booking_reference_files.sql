-- Reference files for client bookings (PDF, PNG, JPEG, up to 10 MB each,
-- up to 3 per booking). Stored in a private bucket at <booking_id>/<file>.
-- Only the booking's client (upload + view), its freelancer (view) and admins
-- (view) can access them.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'booking-references',
  'booking-references',
  false,
  10485760,
  array['application/pdf', 'image/png', 'image/jpeg']
)
on conflict (id) do update
set public = excluded.public,
    file_size_limit = excluded.file_size_limit,
    allowed_mime_types = excluded.allowed_mime_types;

create table if not exists public.prototype_booking_attachments (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null references public.prototype_bookings (id) on delete cascade,
  uploaded_by uuid not null references public.profiles (id) on delete cascade,
  storage_path text not null unique,
  file_name text not null check (char_length(file_name) between 1 and 200),
  content_type text not null check (content_type in ('application/pdf', 'image/png', 'image/jpeg')),
  size_bytes integer not null check (size_bytes between 1 and 10485760),
  created_at timestamptz not null default now(),
  check (storage_path like booking_id::text || '/%')
);

create index if not exists prototype_booking_attachments_booking
  on public.prototype_booking_attachments (booking_id, created_at);

alter table public.prototype_booking_attachments enable row level security;

-- True when the signed-in user owns (is the client of) the booking named by
-- p_booking (text, so a malformed storage folder name never raises a cast error).
create or replace function public.is_booking_reference_owner(p_booking text)
returns boolean
language sql
stable
security definer
set search_path = public
set row_security = off
as $$
  select exists (
    select 1
    from public.prototype_bookings b
    where b.id::text = p_booking
      and b.client_id = auth.uid()
      and public.is_active_client()
  );
$$;

-- True when the signed-in user may view the booking's reference files:
-- its client, its active freelancer, or an active admin.
create or replace function public.can_view_booking_references(p_booking text)
returns boolean
language sql
stable
security definer
set search_path = public
set row_security = off
as $$
  select exists (
    select 1
    from public.prototype_bookings b
    where b.id::text = p_booking
      and (
        b.client_id = auth.uid()
        or public.is_active_admin()
        or exists (
          select 1
          from public.profiles p
          where p.id = auth.uid()
            and p.role = 'freelancer'
            and p.status = 'active'
            and p.freelancer_id = b.freelancer_id
        )
      )
  );
$$;

revoke all on function public.is_booking_reference_owner(text) from public, anon;
revoke all on function public.can_view_booking_references(text) from public, anon;
grant execute on function public.is_booking_reference_owner(text) to authenticated;
grant execute on function public.can_view_booking_references(text) to authenticated;

-- Attachment records
drop policy if exists "Booking participants read reference files" on public.prototype_booking_attachments;
create policy "Booking participants read reference files"
on public.prototype_booking_attachments for select
to authenticated
using (public.can_view_booking_references(booking_id::text));

drop policy if exists "Clients add reference files to their bookings" on public.prototype_booking_attachments;
create policy "Clients add reference files to their bookings"
on public.prototype_booking_attachments for insert
to authenticated
with check (
  uploaded_by = auth.uid()
  and public.is_booking_reference_owner(booking_id::text)
  and (select count(*) from public.prototype_booking_attachments a where a.booking_id = prototype_booking_attachments.booking_id) < 3
);

grant select, insert on public.prototype_booking_attachments to authenticated;
revoke update, delete on public.prototype_booking_attachments from authenticated;

-- Stored files
drop policy if exists "Clients upload booking reference files" on storage.objects;
create policy "Clients upload booking reference files"
on storage.objects for insert
to authenticated
with check (
  bucket_id = 'booking-references'
  and public.is_booking_reference_owner((storage.foldername(name))[1])
);

drop policy if exists "Booking participants view reference files" on storage.objects;
create policy "Booking participants view reference files"
on storage.objects for select
to authenticated
using (
  bucket_id = 'booking-references'
  and public.can_view_booking_references((storage.foldername(name))[1])
);

notify pgrst, 'reload schema';
