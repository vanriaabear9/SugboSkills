-- File sharing in project chats.
-- Extends the booking reference-file store so the client AND the assigned
-- freelancer can attach files to project messages. One private bucket and one
-- attachments table hold every file for a booking (reference + chat files).
--
-- Allowed file types depend on the booking's skill:
--   every skill:        pdf, png, jpg, jpeg, docx                     (10 MB)
--   Graphic Design:     + svg, ai, eps, psd, webp                     (25 MB)
--   Photo Editing:      + webp, tif, tiff                             (25 MB)
--   CAD and 3D:         + dwg, dxf, stl, obj, step, stp, iges, igs,
--                         skp, fbx, 3mf                               (25 MB)
--   Video Editing / Web Development: base types only; large deliverables
--   such as videos are shared as Google Drive (or similar) links in chat.
-- Up to 20 files per booking. Files cannot be deleted once sent.

-- The bucket no longer filters by MIME type (CAD and design files arrive as
-- application/octet-stream); the storage policy below filters by extension.
update storage.buckets
set file_size_limit = 26214400,
    allowed_mime_types = null
where id = 'booking-references';

alter table public.prototype_booking_attachments
  add column if not exists message_id uuid references public.prototype_booking_messages (id) on delete set null;

alter table public.prototype_booking_attachments
  drop constraint if exists prototype_booking_attachments_content_type_check;
alter table public.prototype_booking_attachments
  drop constraint if exists prototype_booking_attachments_size_bytes_check;
alter table public.prototype_booking_attachments
  add constraint prototype_booking_attachments_content_type_check
  check (char_length(content_type) between 1 and 120);
alter table public.prototype_booking_attachments
  add constraint prototype_booking_attachments_size_bytes_check
  check (size_bytes between 1 and 26214400);

create index if not exists prototype_booking_attachments_message
  on public.prototype_booking_attachments (message_id);

-- Allowed extension and size limit for a booking's skill.
create or replace function public.booking_file_extension_allowed(p_skill text, p_extension text)
returns boolean
language sql
immutable
set search_path = public
as $$
  select lower(coalesce(p_extension, '')) = any (
    array['pdf', 'png', 'jpg', 'jpeg', 'docx']
    || case
         when p_skill = 'Graphic Design' then array['svg', 'ai', 'eps', 'psd', 'webp']
         when p_skill = 'Photo Editing' then array['webp', 'tif', 'tiff']
         when p_skill in ('CAD and 3d Modelling', 'CAD and 3d Modeling', 'CAD and 3D Modeling') then
           array['dwg', 'dxf', 'stl', 'obj', 'step', 'stp', 'iges', 'igs', 'skp', 'fbx', '3mf']
         else array[]::text[]
       end
  );
$$;

create or replace function public.booking_file_size_limit(p_skill text)
returns integer
language sql
immutable
set search_path = public
as $$
  select case
    when p_skill in ('Graphic Design', 'Photo Editing', 'CAD and 3d Modelling', 'CAD and 3d Modeling', 'CAD and 3D Modeling')
      then 26214400
    else 10485760
  end;
$$;

-- True when the signed-in user may upload a file with this extension to the
-- booking (text id, so a malformed storage folder never raises a cast error):
-- the booking's client or its assigned active freelancer, on a booking that is
-- not cancelled or declined. Freelancers can upload once the booking is accepted.
create or replace function public.can_upload_booking_file(p_booking text, p_extension text)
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
      and b.status not in ('Cancelled', 'Declined')
      and public.booking_file_extension_allowed(b.skill, p_extension)
      and (
        (b.client_id = auth.uid() and public.is_active_client())
        or (
          b.status in ('Confirmed', 'Completed')
          and exists (
            select 1
            from public.profiles p
            where p.id = auth.uid()
              and p.role = 'freelancer'
              and p.status = 'active'
              and p.freelancer_id = b.freelancer_id
          )
        )
      )
  );
$$;

revoke all on function public.can_upload_booking_file(text, text) from public, anon;
grant execute on function public.can_upload_booking_file(text, text) to authenticated;

-- Attachment records: client or assigned freelancer, matching extension and
-- size for the booking's skill, at most 20 files per booking, and a message
-- (when given) must belong to the same booking and be the uploader's own.
drop policy if exists "Clients add reference files to their bookings" on public.prototype_booking_attachments;
drop policy if exists "Booking participants add files" on public.prototype_booking_attachments;
create policy "Booking participants add files"
on public.prototype_booking_attachments for insert
to authenticated
with check (
  uploaded_by = auth.uid()
  and public.can_upload_booking_file(booking_id::text, substring(storage_path from '\.([A-Za-z0-9]+)$'))
  and size_bytes <= public.booking_file_size_limit(
    (select b.skill from public.prototype_bookings b where b.id = booking_id)
  )
  and (select count(*) from public.prototype_booking_attachments a where a.booking_id = prototype_booking_attachments.booking_id) < 20
  and (
    message_id is null
    or exists (
      select 1
      from public.prototype_booking_messages m
      where m.id = message_id
        and m.booking_id = prototype_booking_attachments.booking_id
        and m.sender_id = auth.uid()
    )
  )
);

-- Stored files
drop policy if exists "Clients upload booking reference files" on storage.objects;
drop policy if exists "Booking participants upload files" on storage.objects;
create policy "Booking participants upload files"
on storage.objects for insert
to authenticated
with check (
  bucket_id = 'booking-references'
  and public.can_upload_booking_file((storage.foldername(name))[1], storage.extension(name))
);

notify pgrst, 'reload schema';
