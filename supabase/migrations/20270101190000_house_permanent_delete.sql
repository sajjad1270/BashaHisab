-- BashaHisab permanent household deletion
-- Apply only after reviewing this migration. It does not delete existing households.
-- Storage objects are removed by the delete-household Edge Function, never by SQL.

begin;

create table if not exists public.house_deletion_jobs (
  job_id uuid primary key default gen_random_uuid(),
  house_id uuid not null unique,
  household_name text not null,
  requested_by uuid not null,
  status text not null default 'started'
    check (status in ('started', 'failed', 'storage_complete', 'completed')),
  attempt_count integer not null default 1 check (attempt_count > 0),
  worker_token uuid,
  lease_expires_at timestamptz,
  receipt_file_count integer not null default 0 check (receipt_file_count >= 0),
  last_error text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  completed_at timestamptz
);

alter table public.house_deletion_jobs enable row level security;
revoke all on table public.house_deletion_jobs from public, anon, authenticated;
grant all on table public.house_deletion_jobs to service_role;

alter table public.house_deletion_jobs
  add column if not exists worker_token uuid,
  add column if not exists lease_expires_at timestamptz;

-- Worker leases prevent concurrent Edge Function invocations from deleting the same files.
-- A deletion job is a durable tombstone/audit record, so house_id deliberately
-- has no FK to households. This allows the completed job to remain after deletion.

create or replace function public.bh_guard_household_deletion()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
begin
  if tg_op = 'INSERT' then
    -- Keep completed deletion tombstones from allowing an old UUID to be reused.
    if exists (
      select 1
      from public.house_deletion_jobs j
      where j.house_id = new.id
    ) then
      raise exception 'Household id has a permanent deletion record';
    end if;
    return new;
  end if;

  if tg_op = 'UPDATE' then
    if exists (
      select 1
      from public.house_deletion_jobs j
      where j.house_id = old.id
        and j.status in ('started', 'failed', 'storage_complete')
    ) then
      raise exception 'Household deletion is in progress';
    end if;
    return new;
  end if;

  if tg_op = 'DELETE' then
    if not exists (
      select 1
      from public.house_deletion_jobs j
      where j.house_id = old.id
        and j.status = 'storage_complete'
    ) then
      raise exception 'Storage cleanup must complete before household deletion';
    end if;
    return old;
  end if;

  return null;
end;
$function$;

revoke all on function public.bh_guard_household_deletion() from public, anon, authenticated;

drop trigger if exists zz_bh_household_deletion_guard on public.households;
create trigger zz_bh_household_deletion_guard
before insert or update or delete on public.households
for each row execute function public.bh_guard_household_deletion();

create or replace function public.bh_guard_house_invite_deletion()
returns trigger
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_archived boolean;
begin
  if new.house is null then
    return new;
  end if;

  -- Serialize invitation writes against household archive/deletion transitions.
  select (h.body->>'archivedAt') is not null into v_archived
  from public.households h
  where h.id = new.house
  for update;

  if not found or v_archived then
    raise exception 'Household is unavailable';
  end if;

  if exists (
    select 1
    from public.house_deletion_jobs j
    where j.house_id = new.house
      and j.status in ('started', 'failed', 'storage_complete')
  ) then
    raise exception 'Household deletion is in progress';
  end if;

  return new;
end;
$function$;

revoke all on function public.bh_guard_house_invite_deletion() from public, anon, authenticated;

drop trigger if exists zz_bh_house_invite_deletion_guard on public.house_invites;
create trigger zz_bh_house_invite_deletion_guard
before insert or update on public.house_invites
for each row execute function public.bh_guard_house_invite_deletion();

-- Called by the Storage INSERT policy. The row-level KEY SHARE lock serializes
-- receipt uploads against the deletion-start RPC's household FOR UPDATE lock.
create or replace function public.bh_can_upload_house_receipt(
  p_house_id_text text,
  p_user_id uuid
)
returns boolean
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_house_id uuid;
begin
  if p_user_id is null or p_user_id is distinct from auth.uid() then
    return false;
  end if;

  if p_house_id_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    return false;
  end if;

  v_house_id := p_house_id_text::uuid;

  perform 1
  from public.households h
  where h.id = v_house_id
    and exists (
      select 1
      from jsonb_array_elements(h.body->'people') m
      where m->>'user_id' = p_user_id::text
        and m->'active' = 'true'::jsonb
    )
  for key share;

  if not found then
    return false;
  end if;

  return not exists (
    select 1
    from public.house_deletion_jobs j
    where j.house_id = v_house_id
      and j.status in ('started', 'failed', 'storage_complete')
  );
end;
$function$;

revoke all on function public.bh_can_upload_house_receipt(text, uuid) from public, anon;
grant execute on function public.bh_can_upload_house_receipt(text, uuid) to authenticated;

-- Keep the existing receipt ownership/path requirements and add the deletion lock.
drop policy if exists bh_add_receipts on storage.objects;
create policy bh_add_receipts
on storage.objects
for insert
to authenticated
with check (
  bucket_id = 'bh-receipts'
  and split_part(name, '/', 2) = (select auth.uid())::text
  and name ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{64}[.]jpg$'
  and public.bh_can_upload_house_receipt(split_part(name, '/', 1), (select auth.uid()))
);

create or replace function public.bh_house_deletion_status(p_house_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  j public.house_deletion_jobs;
begin
  if auth.uid() is null then
    raise exception 'Authentication required';
  end if;

  select * into j
  from public.house_deletion_jobs
  where house_id = p_house_id
    and requested_by = auth.uid();

  if not found then
    return null;
  end if;

  return jsonb_build_object(
    'jobId', j.job_id,
    'status', j.status,
    'receiptFileCount', j.receipt_file_count,
    'completedAt', j.completed_at
  );
end;
$function$;

revoke all on function public.bh_house_deletion_status(uuid) from public, anon;
grant execute on function public.bh_house_deletion_status(uuid) to authenticated;

create or replace function public.bh_begin_house_deletion(
  p_house_id uuid,
  p_confirm_name text
)
returns uuid
language plpgsql
security definer
set search_path to ''
as $function$
declare
  h public.households;
  j public.house_deletion_jobs;
begin
  if auth.uid() is null then
    raise exception 'Authentication required';
  end if;

  select * into h
  from public.households
  where id = p_house_id
  for update;

  if not found then
    raise exception 'Household not found';
  end if;

  if h.admin_id is distinct from auth.uid() then
    raise exception 'Admin only';
  end if;

  if h.body->>'archivedAt' is null then
    raise exception 'Only archived households can be permanently deleted';
  end if;

  if p_confirm_name is null or p_confirm_name is distinct from h.body->>'name' then
    raise exception 'Household name confirmation does not match';
  end if;

  select * into j
  from public.house_deletion_jobs
  where house_id = p_house_id
  for update;

  if found then
    if j.status = 'completed' then
      raise exception 'Household deletion has already completed';
    end if;
    if j.status in ('started', 'storage_complete')
       and j.lease_expires_at is not null
       and j.lease_expires_at > now() then
      raise exception 'Household deletion is already in progress';
    end if;
    if j.requested_by is distinct from auth.uid()
       or j.household_name is distinct from h.body->>'name' then
      raise exception 'Deletion job owner or household name mismatch';
    end if;

    update public.house_deletion_jobs
    set status = 'started',
        attempt_count = attempt_count + 1,
        worker_token = null,
        lease_expires_at = null,
        last_error = null,
        updated_at = now()
    where job_id = j.job_id;

    return j.job_id;
  end if;

  insert into public.house_deletion_jobs (
    house_id, household_name, requested_by, status
  ) values (
    p_house_id, h.body->>'name', auth.uid(), 'started'
  ) returning * into j;

  return j.job_id;
end;
$function$;

revoke all on function public.bh_begin_house_deletion(uuid, text) from public, anon, authenticated;
grant execute on function public.bh_begin_house_deletion(uuid, text) to authenticated;

-- Exactly one Edge Function invocation can claim a deletion job at a time.
create or replace function public.bh_claim_house_deletion(
  p_house_id uuid,
  p_job_id uuid
)
returns uuid
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_token uuid;
begin
  if auth.uid() is null then
    raise exception 'Authentication required';
  end if;

  update public.house_deletion_jobs
  set worker_token = gen_random_uuid(),
      lease_expires_at = now() + interval '10 minutes',
      updated_at = now()
  where job_id = p_job_id
    and house_id = p_house_id
    and requested_by = auth.uid()
    and status = 'started'
    and (lease_expires_at is null or lease_expires_at <= now())
  returning worker_token into v_token;

  if v_token is null then
    raise exception 'Deletion job is already claimed or unavailable';
  end if;
  return v_token;
end;
$function$;

revoke all on function public.bh_claim_house_deletion(uuid, uuid) from public, anon, authenticated;
grant execute on function public.bh_claim_house_deletion(uuid, uuid) to authenticated;

create or replace function public.bh_extend_house_deletion_lease(
  p_job_id uuid,
  p_worker_token uuid
)
returns void
language plpgsql
security definer
set search_path to ''
as $function$
begin
  update public.house_deletion_jobs
  set lease_expires_at = now() + interval '10 minutes',
      updated_at = now()
  where job_id = p_job_id
    and worker_token = p_worker_token
    and status = 'started';

  if not found then
    raise exception 'Deletion worker lease was lost';
  end if;
end;
$function$;

revoke all on function public.bh_extend_house_deletion_lease(uuid, uuid) from public, anon, authenticated;
grant execute on function public.bh_extend_house_deletion_lease(uuid, uuid) to service_role;

create or replace function public.bh_mark_house_deletion_storage_complete(
  p_house_id uuid,
  p_job_id uuid,
  p_receipt_count integer,
  p_worker_token uuid
)
returns void
language plpgsql
security definer
set search_path to ''
as $function$
begin
  if p_receipt_count is null or p_receipt_count < 0 then
    raise exception 'Invalid receipt count';
  end if;

  update public.house_deletion_jobs
  set status = 'storage_complete',
      receipt_file_count = receipt_file_count + p_receipt_count,
      last_error = null,
      updated_at = now()
  where job_id = p_job_id
    and house_id = p_house_id
    and status = 'started'
    and worker_token = p_worker_token
    and lease_expires_at > now();

  if not found then
    raise exception 'Deletion job is not in started state';
  end if;
end;
$function$;

revoke all on function public.bh_mark_house_deletion_storage_complete(uuid, uuid, integer, uuid) from public, anon, authenticated;
grant execute on function public.bh_mark_house_deletion_storage_complete(uuid, uuid, integer, uuid) to service_role;

create or replace function public.bh_mark_house_deletion_failed(
  p_job_id uuid,
  p_worker_token uuid,
  p_error text
)
returns void
language plpgsql
security definer
set search_path to ''
as $function$
begin
  update public.house_deletion_jobs
  set status = 'failed',
      last_error = left(coalesce(p_error, 'Unknown deletion error'), 1000),
      worker_token = null,
      lease_expires_at = null,
      updated_at = now()
  where job_id = p_job_id
    and worker_token = p_worker_token
    and status in ('started', 'storage_complete');
end;
$function$;

revoke all on function public.bh_mark_house_deletion_failed(uuid, uuid, text) from public, anon, authenticated;
grant execute on function public.bh_mark_house_deletion_failed(uuid, uuid, text) to service_role;

create or replace function public.bh_finalize_house_deletion(
  p_house_id uuid,
  p_job_id uuid,
  p_worker_token uuid
)
returns void
language plpgsql
security definer
set search_path to ''
as $function$
declare
  j public.house_deletion_jobs;
  h public.households;
  v_deleted integer;
begin
  -- Match the lock order used by bh_begin_house_deletion:
  -- household first, then job. This avoids a household/job lock-order deadlock.
  select * into h
  from public.households
  where id = p_house_id
  for update;

  if not found then
    raise exception 'Household not found during finalization';
  end if;

  select * into j
  from public.house_deletion_jobs
  where job_id = p_job_id
    and house_id = p_house_id
  for update;

  if not found or j.status <> 'storage_complete'
     or j.worker_token is distinct from p_worker_token
     or j.lease_expires_at is null
     or j.lease_expires_at <= now() then
    raise exception 'Receipt storage cleanup is not complete or worker lease was lost';
  end if;

  if h.admin_id is distinct from j.requested_by
     or h.body->>'archivedAt' is null
     or h.body->>'name' is distinct from j.household_name then
    raise exception 'Household no longer matches the approved deletion job';
  end if;

  delete from public.house_invites where house = p_house_id;
  delete from public.house_history where house = p_house_id;
  delete from public.households where id = p_house_id;

  get diagnostics v_deleted = row_count;
  if v_deleted <> 1 then
    raise exception 'Household row was not deleted';
  end if;

  update public.house_deletion_jobs
  set status = 'completed',
      household_name = '[deleted]',
      completed_at = now(),
      updated_at = now(),
      last_error = null,
      worker_token = null,
      lease_expires_at = null
  where job_id = p_job_id;
end;
$function$;

revoke all on function public.bh_finalize_house_deletion(uuid, uuid, uuid) from public, anon, authenticated;
grant execute on function public.bh_finalize_house_deletion(uuid, uuid, uuid) to service_role;

-- Invitation acceptance must lock the household before deleting the invite row.
-- Finalization takes locks in the same order (household, then related rows),
-- preventing an invite-row/household-row deadlock during permanent deletion.
create or replace function public.accept_invite(token uuid)
returns void
language plpgsql
security definer
set search_path to ''
as $function$
declare
  inv public.house_invites;
  h public.households;
  v_house_id uuid;
  arr jsonb;
begin
  if auth.uid() is null then
    raise exception 'Invalid invitation';
  end if;

  -- Read the household id without taking an invite-row lock.
  select i.house into v_house_id
  from public.house_invites i
  where i.token = $1
    and i.expires > now();

  if not found or v_house_id is null then
    raise exception 'Invalid invitation';
  end if;

  -- Match the permanent-delete lock order: household first, invite second.
  select * into h
  from public.households hh
  where hh.id = v_house_id
  for update;

  if not found
     or h.body->>'archivedAt' is not null
     or exists (
       select 1
       from public.house_deletion_jobs j
       where j.house_id = v_house_id
         and j.status in ('started', 'failed', 'storage_complete')
     ) then
    raise exception 'Unavailable';
  end if;

  delete from public.house_invites i
  where i.token = $1
    and i.house = v_house_id
    and i.expires > now()
  returning i.* into inv;

  if not found then
    raise exception 'Invalid invitation';
  end if;

  if exists (
    select 1
    from jsonb_array_elements(h.body->'people') m
    where m->>'user_id' = auth.uid()::text
  ) or not exists (
    select 1
    from jsonb_array_elements(h.body->'people') m
    where m->>'id' = inv.person::text
      and not m ? 'user_id'
      and m->>'active' = 'true'
  ) then
    raise exception 'Unavailable';
  end if;

  select jsonb_agg(
    case
      when m->>'id' = inv.person::text
        then m || jsonb_build_object('user_id', auth.uid(), 'role', 'member')
      else m
    end
    order by n
  ) into arr
  from jsonb_array_elements(h.body->'people') with ordinality a(m, n);

  update public.households
  set body = jsonb_set(body, '{people}', arr),
      revision = revision + 1
  where id = h.id;
end;
$function$;

revoke all on function public.accept_invite(uuid) from public, anon;
grant execute on function public.accept_invite(uuid) to authenticated;

-- Archived households cannot issue fresh invitations, even through a direct RPC call.
create or replace function public.issue_invite(hid uuid, person uuid)
returns uuid
language plpgsql
security definer
set search_path to ''
as $function$
declare
  t uuid;
begin
  if not exists (
    select 1
    from public.households h,
         jsonb_array_elements(h.body->'people') m
    where h.id = hid
      and h.admin_id = auth.uid()
      and h.body->>'archivedAt' is null
      and m->>'id' = person::text
      and m->>'active' = 'true'
      and not m ? 'user_id'
  ) then
    raise exception 'Not permitted';
  end if;

  insert into public.house_invites(house, person)
  values ($1, $2)
  on conflict on constraint house_invites_house_person_key
  do update set token = gen_random_uuid(), expires = now() + interval '1 day'
  returning token into t;

  return t;
end;
$function$;

revoke all on function public.issue_invite(uuid, uuid) from public, anon;
grant execute on function public.issue_invite(uuid, uuid) to authenticated;

commit;
