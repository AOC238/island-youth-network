-- Island Youth Network: anonymous visit counter.
-- Run once in Supabase > SQL Editor. Stores no names, accounts, IP addresses, or search words, and only "phone" or "computer" for the device.
-- visit_id is a random number made fresh each time the site is opened. It is never saved on the visitor's device.

create table if not exists public.site_visits (
  visit_id   uuid not null,
  step       int  not null check (step between 1 and 200),   -- 1 = first section opened, 2 = second...
  section    text not null check (section in ('home','learn','talk','opportunities','community','events','delegations','news','play','search','profile','join','signin','other')),
  seconds    int  not null default 0 check (seconds between 0 and 3600), -- time with the page in view
  source     text not null default 'direct' check (source ~ '^[a-z0-9.-]{1,80}$'), -- the website they came from, name only
  device     text not null check (device in ('phone','computer')),
  started_at timestamptz not null default now(),
  primary key (visit_id, step)
);
create index if not exists site_visits_started on public.site_visits (started_at);
alter table public.site_visits enable row level security;
revoke all on public.site_visits from public, anon, authenticated;
grant select on public.site_visits to authenticated;
drop policy if exists "team reads visits" on public.site_visits;
create policy "team reads visits" on public.site_visits for select to authenticated using ((select public.is_team()));

-- The only way in: visitors can add to the count but can't read anything.
create or replace function public.count_visit(p_visit uuid, p_step int, p_section text, p_seconds int, p_source text, p_device text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  -- Ceiling, so a prankster can't fill the database.
  if p_step = 1 and (select count(*) from public.site_visits where started_at > now() - interval '1 day') > 50000 then return; end if;
  if p_step > 1 and not exists (select 1 from public.site_visits v where v.visit_id = p_visit) then return; end if;
  insert into public.site_visits as v (visit_id, step, section, seconds, source, device)
  values (p_visit, p_step, p_section, least(greatest(coalesce(p_seconds, 0), 0), 3600), coalesce(p_source, 'direct'), p_device)
  on conflict (visit_id, step) do update set seconds = greatest(v.seconds, excluded.seconds)
    where v.section = excluded.section and v.started_at > now() - interval '1 day';
  -- Keep 13 months, so a month can be compared with the same month last year.
  if p_step = 1 and random() < 0.01 then delete from public.site_visits where started_at < now() - interval '13 months'; end if;
end $$;
revoke all on function public.count_visit(uuid, int, text, int, text, text) from public;
grant execute on function public.count_visit(uuid, int, text, int, text, text) to anon, authenticated;
