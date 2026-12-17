-- Island Youth Network: database setup for Supabase
-- Paste this whole file into Supabase > SQL Editor > New query, then press Run.
-- It is safe to run once on a new project.

-------------------------------------------------------------------------------
-- 1. Tables
-------------------------------------------------------------------------------

-- One row per member. Created automatically when someone signs up.
create table public.profiles (
  id             uuid primary key references auth.users(id) on delete cascade,
  name           text not null check (char_length(name) between 1 and 80),
  island         text not null check (char_length(island) between 1 and 80),
  region         text not null default 'Other',
  age_band       text not null check (age_band in ('16–17','18–24','25–30','Over 30')),
  interests      text[] not null default '{}',
  guardian_email text,
  guardian_ok    boolean not null default false,   -- set by the Island Youth Network team
  role           text not null default 'member' check (role in ('member','team')),
  in_directory   boolean not null default false,   -- member chooses to appear in Members
  bio            text check (char_length(bio) <= 280),
  created_at     timestamptz not null default now()
);

create table public.channels (
  id          text primary key,
  name        text not null,
  description text not null default '',
  team_only   boolean not null default false,       -- only the team can post
  is_region   boolean not null default false,
  kind        text not null default 'channel' check (kind in ('channel','talk')),
  sort        int not null default 0
);

create table public.messages (
  id            bigint generated always as identity primary key,
  channel_id    text not null references public.channels(id) on delete cascade,
  user_id       uuid not null references public.profiles(id) on delete cascade,
  author_name   text not null,
  author_island text not null,
  author_team   boolean not null default false,
  body          text not null check (char_length(body) between 1 and 1000),
  pinned        boolean not null default false,
  removed       boolean not null default false,
  created_at    timestamptz not null default now()
);
create index on public.messages (channel_id, created_at);

create table public.reports (
  id          bigint generated always as identity primary key,
  message_id  bigint not null references public.messages(id) on delete cascade,
  reporter_id uuid not null references public.profiles(id) on delete cascade,
  reason      text check (char_length(reason) <= 500),
  status      text not null default 'open' check (status in ('open','removed','kept')),
  created_at  timestamptz not null default now(),
  unique (message_id, reporter_id)
);

create table public.events (
  id          uuid primary key default gen_random_uuid(),
  title       text not null,
  starts_on   date not null,
  place       text not null default 'Online',
  description text not null default '',
  url         text,
  created_by  uuid references public.profiles(id) on delete set null,
  created_at  timestamptz not null default now()
);

create table public.rsvps (
  event_id uuid not null references public.events(id) on delete cascade,
  user_id  uuid not null references public.profiles(id) on delete cascade,
  primary key (event_id, user_id)
);

create table public.opportunities (
  id           uuid primary key default gen_random_uuid(),
  title        text not null,
  org          text not null,
  kind         text not null check (kind in ('Funding','Exchanges and travel','Fellowships and training','Awards','Network')),
  region       text not null default 'Global',
  who          text not null default '',
  amount       text,
  deadline     date,
  deadline_note text,
  url          text not null,
  summary      text not null default '',
  status       text not null default 'pending' check (status in ('pending','published','rejected')),
  submitted_by uuid references public.profiles(id) on delete set null,
  checked_on   date,
  created_at   timestamptz not null default now()
);

create table public.saved_opps (
  opp_id  uuid not null references public.opportunities(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  primary key (opp_id, user_id)
);

create table public.progress (
  user_id   uuid not null references public.profiles(id) on delete cascade,
  module_id text not null,
  lessons   int[] not null default '{}',
  quiz_done boolean not null default false,
  primary key (user_id, module_id)
);

-- Recorded talks: members only.
create table public.talks (
  id           uuid primary key default gen_random_uuid(),
  title        text not null,
  speaker      text not null,
  speaker_role text,
  topic        text not null default 'General',
  summary      text not null default '',
  key_points   text[] not null default '{}',
  video_url    text,
  duration_min int,
  resources    jsonb not null default '[]',
  recorded_on  date,
  published    boolean not null default true,
  sample       boolean not null default false,
  created_by   uuid references public.profiles(id) on delete set null,
  created_at   timestamptz not null default now()
);

-- Emoji reactions on messages.
create table public.reactions (
  message_id bigint not null references public.messages(id) on delete cascade,
  user_id    uuid not null references public.profiles(id) on delete cascade,
  emoji      text not null check (emoji in ('👏','❤️','🌊','💡','🙌')),
  created_at timestamptz not null default now(),
  primary key (message_id, user_id, emoji)
);

-------------------------------------------------------------------------------
-- 2. Helper functions
-------------------------------------------------------------------------------

create or replace function public.is_team() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'team');
$$;

-- Members can post once they exist; under-18s need guardian permission first.
create or replace function public.can_post() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles
                 where id = auth.uid() and (age_band <> '16–17' or guardian_ok or role = 'team'));
$$;

-- Create the profile from the sign-up form when a new account is made.
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
begin
  insert into public.profiles (id, name, island, region, age_band, interests, guardian_email)
  values (new.id,
          coalesce(nullif(m->>'name',''), 'New member'),
          coalesce(nullif(m->>'island',''), 'Unknown'),
          coalesce(nullif(m->>'region',''), 'Other'),
          coalesce(nullif(m->>'age_band',''), '18–24'),
          coalesce(array(select jsonb_array_elements_text(m->'interests')), '{}'),
          nullif(m->>'guardian_email',''));
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Members can't promote themselves or approve their own guardian permission.
create or replace function public.protect_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- auth.uid() is empty in the SQL editor, so the owner can still promote team members there.
  if auth.uid() is not null and not public.is_team() then
    new.role := old.role;
    new.guardian_ok := old.guardian_ok;
    new.age_band := old.age_band;
  end if;
  return new;
end $$;
create trigger protect_profile before update on public.profiles
  for each row execute function public.protect_profile();

-- Stamp each message with the author's name and island, and stop impersonation.
create or replace function public.stamp_message() returns trigger
language plpgsql security definer set search_path = public as $$
declare p public.profiles;
begin
  select * into p from public.profiles where id = auth.uid();
  new.user_id := auth.uid();
  new.author_name := p.name;
  new.author_island := p.island;
  new.author_team := (p.role = 'team');
  new.pinned := new.pinned and p.role = 'team';
  new.removed := false;
  return new;
end $$;
create trigger stamp_message before insert on public.messages
  for each row execute function public.stamp_message();

-- New opportunities from members wait for the team; the team can publish directly.
create or replace function public.stamp_opportunity() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  new.submitted_by := auth.uid();
  if auth.uid() is not null and not public.is_team() then new.status := 'pending'; end if;
  return new;
end $$;
create trigger stamp_opportunity before insert on public.opportunities
  for each row execute function public.stamp_opportunity();

-- Each talk gets its own discussion channel, removed with the talk.
create or replace function public.talk_channel() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into public.channels (id, name, description, kind, sort)
    values ('talk-' || new.id, new.title, 'Discussion of the talk', 'talk', 100)
    on conflict (id) do nothing;
    if auth.uid() is not null then new.created_by := auth.uid(); end if;
    return new;
  else
    delete from public.channels where id = 'talk-' || old.id;
    return old;
  end if;
end $$;
create trigger talk_channel_add before insert on public.talks
  for each row execute function public.talk_channel();
create trigger talk_channel_remove after delete on public.talks
  for each row execute function public.talk_channel();

-- What visitors who aren't signed in can see of the talks: a teaser, never the video.
create view public.talk_teasers with (security_barrier) as
  select id, title, speaker, speaker_role, topic, duration_min, recorded_on, sample
  from public.talks where published;
revoke all on public.talk_teasers from public, anon, authenticated;
grant select on public.talk_teasers to anon, authenticated;

-- How many people are going to each event (numbers only, not names).
create view public.event_counts as
  select event_id, count(*)::int as going from public.rsvps group by event_id;
revoke all on public.event_counts from public, anon, authenticated;
grant select on public.event_counts to anon, authenticated;

-- Members list: only people who opted in, and only public fields.
create view public.directory with (security_barrier) as
  select id, name, island, region, interests, bio, created_at
  from public.profiles where in_directory;
revoke all on public.directory from public, anon, authenticated;
grant select on public.directory to authenticated;

-------------------------------------------------------------------------------
-- 3. Security rules (row level security)
-------------------------------------------------------------------------------

alter table public.profiles      enable row level security;
alter table public.channels      enable row level security;
alter table public.messages      enable row level security;
alter table public.reports       enable row level security;
alter table public.events        enable row level security;
alter table public.rsvps         enable row level security;
alter table public.opportunities enable row level security;
alter table public.saved_opps    enable row level security;
alter table public.progress      enable row level security;
alter table public.talks         enable row level security;
alter table public.reactions     enable row level security;

-- Profiles: you see and edit your own; the team sees and edits everyone's.
create policy "own profile or team" on public.profiles for select to authenticated
  using (id = auth.uid() or public.is_team());
create policy "edit own profile or team" on public.profiles for update to authenticated
  using (id = auth.uid() or public.is_team()) with check (id = auth.uid() or public.is_team());
create policy "delete own profile" on public.profiles for delete to authenticated
  using (id = auth.uid());

-- Channels: anyone signed in can see them; only the team can change them.
create policy "read channels" on public.channels for select to authenticated using (true);
create policy "team manages channels" on public.channels for all to authenticated
  using (public.is_team()) with check (public.is_team());

-- Messages: members read what isn't removed; posting needs permission.
create policy "read messages" on public.messages for select to authenticated
  using (not removed or public.is_team());
create policy "post messages" on public.messages for insert to authenticated
  with check (public.can_post() and
              (public.is_team() or not exists (select 1 from public.channels c where c.id = channel_id and c.team_only)));
create policy "team moderates" on public.messages for update to authenticated
  using (public.is_team()) with check (public.is_team());
create policy "delete own message or team" on public.messages for delete to authenticated
  using (user_id = auth.uid() or public.is_team());

-- Reports: anyone signed in can report; only the team can read and act on them.
create policy "make a report" on public.reports for insert to authenticated
  with check (reporter_id = auth.uid());
create policy "team reads reports" on public.reports for select to authenticated using (public.is_team());
create policy "team updates reports" on public.reports for update to authenticated
  using (public.is_team()) with check (public.is_team());

-- Events: public to read; the team manages them.
create policy "read events" on public.events for select to anon, authenticated using (true);
create policy "team manages events" on public.events for all to authenticated
  using (public.is_team()) with check (public.is_team());

-- RSVPs: your own, and the team can see numbers.
create policy "own rsvps" on public.rsvps for select to authenticated
  using (user_id = auth.uid() or public.is_team());
create policy "add rsvp" on public.rsvps for insert to authenticated with check (user_id = auth.uid());
create policy "remove rsvp" on public.rsvps for delete to authenticated using (user_id = auth.uid());

-- Opportunities: published ones are public; members can suggest; the team publishes.
create policy "read opportunities" on public.opportunities for select to anon, authenticated
  using (status = 'published' or public.is_team() or submitted_by = auth.uid());
create policy "suggest opportunity" on public.opportunities for insert to authenticated
  with check (true);
create policy "team edits opportunities" on public.opportunities for update to authenticated
  using (public.is_team()) with check (public.is_team());
create policy "team deletes opportunities" on public.opportunities for delete to authenticated
  using (public.is_team());

-- Talks: signed-in members only; the team manages them.
create policy "members watch talks" on public.talks for select to authenticated
  using (published or public.is_team());
create policy "team manages talks" on public.talks for all to authenticated
  using (public.is_team()) with check (public.is_team());

-- Reactions: members see them all, and add or remove their own.
create policy "read reactions" on public.reactions for select to authenticated using (true);
create policy "add reaction" on public.reactions for insert to authenticated
  with check (user_id = auth.uid() and public.can_post());
create policy "remove reaction" on public.reactions for delete to authenticated
  using (user_id = auth.uid());

-- Saved opportunities and course progress: private to each member.
create policy "own saved" on public.saved_opps for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy "own progress" on public.progress for all to authenticated
  using (user_id = auth.uid()) with check (user_id = auth.uid());

-- Let members delete their own account and everything linked to it.
create or replace function public.delete_my_account() returns void
language plpgsql security definer set search_path = public, auth as $$
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;
  delete from auth.users where id = auth.uid();
end $$;
revoke all on function public.delete_my_account() from public, anon;
grant execute on function public.delete_my_account() to authenticated;

-- Let the app reach the tables (newer Supabase projects don't do this automatically).
-- The security rules above still decide which rows each person can see or change.
grant usage on schema public to anon, authenticated;
grant select on public.events, public.opportunities to anon, authenticated;
grant insert, update, delete on public.events, public.opportunities to authenticated;
grant select, insert, update, delete on public.channels      to authenticated;
grant select, update, delete         on public.profiles      to authenticated;
grant select, insert, update, delete on public.messages      to authenticated;
grant select, insert, update         on public.reports       to authenticated;
grant select, insert, delete         on public.rsvps         to authenticated;
grant select, insert, delete         on public.saved_opps    to authenticated;
grant select, insert, update, delete on public.progress      to authenticated;
grant select, insert, update, delete on public.talks         to authenticated;
grant select, insert, delete         on public.reactions     to authenticated;
grant usage, select on all sequences in schema public to authenticated;

-- Background helpers that only run automatically: nobody needs to call them directly.
revoke execute on function public.handle_new_user()   from public, anon, authenticated;
revoke execute on function public.protect_profile()   from public, anon, authenticated;
revoke execute on function public.stamp_message()     from public, anon, authenticated;
revoke execute on function public.stamp_opportunity() from public, anon, authenticated;
revoke execute on function public.talk_channel()      from public, anon, authenticated;
revoke execute on function public.can_post() from public, anon;
grant  execute on function public.can_post() to authenticated;

-------------------------------------------------------------------------------
-- 4. Live chat: send new messages to open apps instantly
-------------------------------------------------------------------------------
alter publication supabase_realtime add table public.messages, public.reactions;

-------------------------------------------------------------------------------
-- 5. Starting content
-------------------------------------------------------------------------------
insert into public.channels (id, name, description, team_only, is_region, sort) values
 ('announcements','Announcements','News and opportunities from the Island Youth Network team', true, false, 1),
 ('general','General','Introduce yourself and talk to the network', false, false, 2),
 ('opportunities','Opportunities','Share and ask about grants, calls and programmes', false, false, 3),
 ('learning','Learning circle','Questions about the courses in Learn', false, false, 4),
 ('un-processes','UN processes','Preparing for climate and ocean meetings', false, false, 5),
 ('ireland','Ireland and Atlantic Europe','Regional channel', false, true, 10),
 ('caribbean','Caribbean','Regional channel', false, true, 11),
 ('pacific','Pacific','Regional channel', false, true, 12),
 ('indian-ocean','Indian Ocean','Regional channel', false, true, 13),
 ('mediterranean','Mediterranean','Regional channel', false, true, 14);

insert into public.events (title, starts_on, place, description, url) values
 ('COP31, UN Climate Change Conference','2026-11-09','Antalya, Türkiye','Oileán supported island communities with preparation, messaging and access for COP31.','https://www.oilean.ie/cop31'),
 ('SB64, UN climate sessions','2026-06-15','Bonn, Germany','The Island Youth Network supported four delegates from Montserrat, Fiji, Gran Canaria and Mohéli, Comoros, accredited through SMILO.','https://www.oilean.ie/island-youth-network'),
 ('COP30, UN Climate Change Conference','2025-11-10','Belém, Brazil','Oileán''s review of COP30 from an island perspective.','https://www.oilean.ie/cop30'),
 ('UNOC3, UN Ocean Conference','2025-06-09','Nice, France','Oileán''s review of the third UN Ocean Conference.','https://www.oilean.ie/unoc');

-- Starter opportunities, checked on 11 December 2026. The team can add and edit these in the app.
insert into public.opportunities (title, org, kind, region, who, amount, deadline, deadline_note, url, summary, status, checked_on) values
 ('Erasmus+ Youth Exchanges and Youth Participation Activities','Erasmus+ (Léargas in Ireland)','Exchanges and travel','Europe','Groups of young people with a youth organisation or informal group; apply through your country''s national agency','Travel, stay and activity costs','2027-02-11','12:00 Brussels time','https://www.leargas.ie/erasmus-plus/mobility-projects/youth/','Funding for young people from at least two countries to meet and learn together, or for youth-led participation projects. A good fit for an island-to-island exchange.','published','2026-12-11'),
 ('European Solidarity Corps: Solidarity Projects','European Solidarity Corps (Léargas in Ireland)','Funding','Europe','Groups of at least five young people aged 18–30, registered on the European Solidarity Corps portal','Project grant plus optional coaching','2027-02-18','12:00 Brussels time. Optional second round: 5 October 2027','https://www.leargas.ie/european-solidarity-corps/solidarity-projects','Young people design and run their own project for their community, from two to twelve months. Could fund an island climate, culture or youth project.','published','2026-12-11'),
 ('European Solidarity Corps volunteering','European Union','Exchanges and travel','Europe','Ages 18–30, registered on the European Solidarity Corps portal','Travel, accommodation and pocket money covered',null,'Placements open all year','https://youth.europa.eu/solidarity_en','Volunteer in your own country or abroad with a participating organisation. Register once, then browse placements.','published','2026-12-11'),
 ('European Youth Together','Erasmus+ (EACEA)','Funding','Europe','Organisations working with young people, in partnership across several countries','Larger partnership grants','2027-03-02','Organisations apply','https://erasmus-plus.ec.europa.eu/programme-guide/part-b/key-action-3/youth-together','Funds networks of youth organisations working together across Europe. Relevant for Oileán and partner island organisations rather than individuals.','published','2026-12-11'),
 ('Erasmus+ Capacity Building in the field of Youth','Erasmus+ (EACEA)','Funding','Global','Youth organisations in Erasmus+ countries partnering with organisations in other regions, including the Caribbean and Pacific','Partnership grants','2027-03-02','17:00 Brussels time. Organisations apply','https://erasmus-plus.ec.europa.eu/programme-guide/part-b/key-action-2/capacity-youth','One of the few EU youth funds that can link European islands with islands in other regions.','published','2026-12-11'),
 ('Outdoor Recreation Infrastructure Scheme (Measures 2 and 3)','Government of Ireland','Funding','Ireland','Community groups working with their local authority; inhabited islands are a priority area','Up to €200,000 (Measure 2) or €500,000 (Measure 3)','2026-12-15','Check your council''s earlier expression-of-interest date','https://www.gov.ie/en/department-of-rural-and-community-development-and-the-gaeltacht/press-releases/minister-calleary-launches-20-million-fund-to-support-outdoor-recreation-in-rural-areas/','Funding for trails, walkways, water access and other outdoor recreation. Island and Gaeltacht communities are targeted.','published','2026-12-11'),
 ('DiscoverEU travel pass','European Union','Exchanges and travel','Europe','Young people aged 18 who live in the EU or an Erasmus+ country','Free travel pass and discount card',null,'Rounds open every spring and autumn; watch for the next date','https://youth.europa.eu/discovereu_en','Travel around Europe, mostly by train. People living on islands or in remote areas can use other transport where needed.','published','2026-12-11'),
 ('Commonwealth Youth Awards','Commonwealth Secretariat','Awards','Commonwealth','Ages 15–29 from Commonwealth countries leading projects for the Sustainable Development Goals','Grants and trophies for finalists and winners',null,'Usually opens in August and closes in October','https://thecommonwealth.org/news/nominations-2026-commonwealth-youth-awards-open-international-youth-day','Recognises young changemakers. Many winners come from small island states. You can nominate yourself or someone else.','published','2026-12-11'),
 ('UN Nippon Foundation Fellowship for Small Island Developing States','UN Division for Ocean Affairs and the Law of the Sea','Fellowships and training','SIDS','Nationals of small island developing states working on ocean affairs, nominated by their government','Fully funded',null,'Annual. The 2026 round closed on 22 March 2026','https://unric.org/en/2026-unnf-ocean-governance-fellowship-for-sids-fsg/','Training in ocean governance and the law of the sea, with a curriculum built around the fellow''s own country.','published','2026-12-11'),
 ('Island Youth Network delegations','Oileán','Network','Global','Young island leaders in the network','Support with accreditation, preparation and messaging',null,'Calls are posted in Announcements','https://www.oilean.ie/island-youth-network','Oileán supports young islanders to take part in UN processes, as with the SB64 delegation to Bonn in June 2026.','published','2026-12-11');

-- Three clearly labelled sample talks so the library isn't empty. Replace or delete them in the app.
insert into public.talks (title, speaker, speaker_role, topic, summary, key_points, duration_min, sample) values
 ('Sample talk: Following a UN climate session from your island','Island Youth Network team','Island Youth Network','UN processes','A placeholder showing how talks appear. Replace it with your first recorded talk.', array['How the sessions are organised','Where to watch live and find documents','How to report back to your community'], 30, true),
 ('Sample talk: Telling your island''s story to decision-makers','Guest speaker','To be confirmed','Storytelling and advocacy','A placeholder showing how talks appear. Replace it with a recorded talk.', array['Finding one strong example','Making a clear ask','Following up'], 25, true),
 ('Sample talk: Funding your first island project','Guest speaker','To be confirmed','Funding','A placeholder showing how talks appear. Replace it with a recorded talk.', array['Where island projects find funding','Writing a short proposal','Working with a partner organisation'], 40, true);

-------------------------------------------------------------------------------
-- 6. Make yourself a team member (run separately after you have signed up in the app)
-------------------------------------------------------------------------------
-- update public.profiles set role = 'team' where id = (select id from auth.users where email = 'adam@oilean.ie');


-- Island Youth Network: content manager additions
-- News and front-page text move into the database, plus a file store for images and PDFs.
-- Everyone can read them; only the Island Youth Network team can change them.

create table if not exists public.news (
  id           uuid primary key default gen_random_uuid(),
  tag          text not null default 'News',
  title        text not null check (char_length(title) between 1 and 200),
  summary      text not null default '',
  source       text not null default '',
  url          text,
  image_url    text,
  published_on date not null default current_date,
  created_by   uuid references public.profiles(id) on delete set null,
  created_at   timestamptz not null default now()
);

create table if not exists public.site_settings (
  key        text primary key,
  value      jsonb not null,
  updated_at timestamptz not null default now()
);

alter table public.news          enable row level security;
alter table public.site_settings enable row level security;

create policy "read news" on public.news for select to anon, authenticated using (true);
create policy "team manages news" on public.news for insert to authenticated with check ((select public.is_team()));
create policy "team edits news" on public.news for update to authenticated using ((select public.is_team())) with check ((select public.is_team()));
create policy "team deletes news" on public.news for delete to authenticated using ((select public.is_team()));

create policy "read site text" on public.site_settings for select to anon, authenticated using (true);
create policy "team adds site text" on public.site_settings for insert to authenticated with check ((select public.is_team()));
create policy "team edits site text" on public.site_settings for update to authenticated using ((select public.is_team())) with check ((select public.is_team()));

grant select on public.news, public.site_settings to anon, authenticated;
grant insert, update, delete on public.news to authenticated;
grant insert, update on public.site_settings to authenticated;

-- Starting content (the same items the app showed before)
insert into public.news (tag, title, summary, source, url, published_on) values
 ('EU','EU adopts its first-ever strategy for islands','The European Commission adopted its first strategy for islands on 10 June 2026.','European Commission','https://commission.europa.eu/news-and-media/news/first-ever-plans-unlock-potential-eu-islands-and-coastal-communities-2026-06-10_en','2026-06-10'),
 ('Network','Island Youth Network: SB64 delegation','Four young island leaders took part in the UN climate sessions in Bonn.','Oileán','https://www.oilean.ie/island-youth-network','2026-06-20'),
 ('COP31','Supporting islanders at COP31','Oileán''s priorities for island communities at the UN climate conference in Antalya.','Oileán','https://www.oilean.ie/cop31','2026-11-01'),
 ('Europe','Island regions want a seat at the table','The CPMR Islands Commission welcomed the EU strategy but said regions must be full partners.','Brussels Morning','https://brusselsmorning.com/eu-islands-strategy-coastal-communities-2/99387/','2026-06-12');

insert into public.site_settings (key, value) values
 ('hero', jsonb_build_object(
    'kicker','Your island. Your voice. Our shared future.',
    'title','Where young island leaders learn, connect and act.',
    'lead','Members-only talks and short courses on how global decisions are made, grants and opportunities with deadlines, and a moderated community of islanders from around the world.')),
 ('stats', jsonb_build_object(
    'items', jsonb_build_array(
      jsonb_build_object('n','100','label','young island leaders in the network'),
      jsonb_build_object('n','14','label','leaders in 2026 programmes'),
      jsonb_build_object('n','22','label','islands applied for SB64'),
      jsonb_build_object('n','2','label','UN processes: UNFCCC and CBD')),
    'note','Figures from oilean.ie.'))
on conflict (key) do nothing;

-- File store for images and PDFs (public links, up to 50 MB each). Videos belong on Vimeo or YouTube.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('uploads', 'uploads', true, 52428800,
        array['image/png','image/jpeg','image/webp','image/gif','application/pdf'])
on conflict (id) do nothing;

create policy "team uploads files" on storage.objects for insert to authenticated
  with check (bucket_id = 'uploads' and (select public.is_team()));
create policy "team lists files" on storage.objects for select to authenticated
  using (bucket_id = 'uploads' and (select public.is_team()));
create policy "team replaces files" on storage.objects for update to authenticated
  using (bucket_id = 'uploads' and (select public.is_team())) with check (bucket_id = 'uploads' and (select public.is_team()));
create policy "team deletes files" on storage.objects for delete to authenticated
  using (bucket_id = 'uploads' and (select public.is_team()));
