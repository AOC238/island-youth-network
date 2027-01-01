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


-- Island Guesser: a daily game. The database picks each day's island and checks every guess,
-- so the answer never reaches anyone's phone until they have finished.

create table if not exists public.island_bank (
  id         bigint generated always as identity primary key,
  name       text not null unique check (char_length(name) between 1 and 80),
  aliases    text[] not null default '{}',
  clues      text[] not null check (array_length(clues, 1) = 6),
  lat        double precision not null check (lat between -90 and 90),
  lon        double precision not null check (lon between -180 and 180),
  link       text check (link is null or link ~ '^https://'),
  active     boolean not null default true,
  created_at timestamptz not null default now()
);
create table if not exists public.guesser_days (
  day       date primary key,
  island_id bigint not null references public.island_bank(id) on delete cascade
);
create table if not exists public.guesser_plays (
  user_id    uuid not null references public.profiles(id) on delete cascade,
  day        date not null,
  guesses    text[] not null default '{}',
  solved     boolean not null default false,
  finished   boolean not null default false,
  updated_at timestamptz not null default now(),
  primary key (user_id, day)
);

alter table public.island_bank   enable row level security;
alter table public.guesser_days  enable row level security;
alter table public.guesser_plays enable row level security;

-- Only the team can see or edit the island bank and the schedule (so nobody can look up answers).
create policy "team reads islands" on public.island_bank for select to authenticated using ((select public.is_team()));
create policy "team adds islands" on public.island_bank for insert to authenticated with check ((select public.is_team()));
create policy "team edits islands" on public.island_bank for update to authenticated using ((select public.is_team())) with check ((select public.is_team()));
create policy "team deletes islands" on public.island_bank for delete to authenticated using ((select public.is_team()));
create policy "team reads schedule" on public.guesser_days for select to authenticated using ((select public.is_team()));
-- Members can read their own results. Results are only written by the game function below.
create policy "read own plays" on public.guesser_plays for select to authenticated using (user_id = (select auth.uid()));

grant select, insert, update, delete on public.island_bank to authenticated;
grant select on public.guesser_days, public.guesser_plays to authenticated;

create or replace function public.guesser_date() returns date
language sql stable set search_path = '' as $$ select (now() at time zone 'Europe/Dublin')::date $$;

-- Picks (once) the island for a day: the one used least recently, at random among ties.
create or replace function public.guesser_island_for(d date) returns bigint
language plpgsql security definer set search_path = '' as $$
declare v bigint;
begin
  select island_id into v from public.guesser_days where day = d;
  if v is null then
    select b.id into v from public.island_bank b where b.active
     order by (select max(g.day) from public.guesser_days g where g.island_id = b.id) asc nulls first, random()
     limit 1;
    if v is null then return null; end if;
    insert into public.guesser_days (day, island_id) values (d, v) on conflict (day) do nothing;
    select island_id into v from public.guesser_days where day = d;
  end if;
  return v;
end $$;

create or replace function public.guesser_find(p text) returns bigint
language sql stable security definer set search_path = '' as $$
  select id from public.island_bank
   where lower(name) = lower(btrim(p)) or exists (select 1 from unnest(aliases) a where lower(a) = lower(btrim(p)))
   order by (lower(name) = lower(btrim(p))) desc limit 1 $$;

-- The game. Signed-in members send one new guess at a time (p_new) and their game is saved.
-- Visitors send their whole list (p_guesses) and nothing is saved.
create or replace function public.guesser_today(p_guesses text[] default '{}', p_new text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  d date := public.guesser_date();
  uid uuid := auth.uid();
  ans public.island_bank;
  gb public.island_bank;
  gid bigint;
  list text[] := '{}';
  outg jsonb := '[]';
  solved boolean := false;
  fin boolean;
  km double precision; brg double precision;
  g text; k int;
  dirs text[] := array['N','NE','E','SE','S','SW','W','NW'];
begin
  select * into ans from public.island_bank where id = public.guesser_island_for(d);
  if ans.id is null then return jsonb_build_object('ready', false); end if;

  if uid is not null then
    if not exists (select 1 from public.profiles where id = uid) then raise exception 'No profile'; end if;
    select coalesce(guesses, '{}') into list from public.guesser_plays where user_id = uid and day = d;
    list := coalesce(list, '{}');
    if p_new is not null then
      if exists (select 1 from public.guesser_plays where user_id = uid and day = d and finished) then
        raise exception 'You have already finished today''s game.';
      end if;
      gid := public.guesser_find(p_new);
      if gid is null then raise exception 'That island isn''t in the game. Pick one from the list.'; end if;
      select name into g from public.island_bank where id = gid;
      if g = any(list) then raise exception 'You''ve already guessed %.', g; end if;
      list := list || g;
    end if;
  else
    foreach g in array coalesce(p_guesses, '{}') loop
      exit when coalesce(array_length(list, 1), 0) >= 6;
      gid := public.guesser_find(g);
      continue when gid is null;
      select name into g from public.island_bank where id = gid;
      continue when g = any(list);
      list := list || g;
      exit when gid = ans.id;
    end loop;
  end if;

  foreach g in array list loop
    select * into gb from public.island_bank where name = g;
    km := 2 * 6371 * asin(least(1, sqrt(power(sind((ans.lat - gb.lat) / 2), 2)
          + cosd(gb.lat) * cosd(ans.lat) * power(sind((ans.lon - gb.lon) / 2), 2))));
    brg := atan2d(sind(ans.lon - gb.lon) * cosd(ans.lat),
                  cosd(gb.lat) * sind(ans.lat) - sind(gb.lat) * cosd(ans.lat) * cosd(ans.lon - gb.lon));
    brg := mod((brg + 360)::numeric, 360)::double precision;
    if gb.id = ans.id then solved := true; end if;
    outg := outg || jsonb_build_object('name', gb.name, 'correct', gb.id = ans.id, 'km', round(km::numeric),
      'dir', case when gb.id = ans.id then '' else dirs[(floor(mod((brg + 22.5)::numeric, 360) / 45))::int + 1] end,
      'pct', greatest(0, round(100 * (1 - km / 20015)::numeric)), 'deg', round(brg::numeric));
  end loop;

  k := coalesce(array_length(list, 1), 0);
  fin := solved or k >= 6;
  if uid is not null and p_new is not null then
    insert into public.guesser_plays (user_id, day, guesses, solved, finished, updated_at)
    values (uid, d, list, solved, fin, now())
    on conflict (user_id, day) do update set guesses = excluded.guesses, solved = excluded.solved, finished = excluded.finished, updated_at = now();
  end if;

  return jsonb_build_object('ready', true, 'day', d, 'number', (d - date '2026-12-16'),
    'clues', to_jsonb(case when fin then ans.clues else ans.clues[1:least(k + 1, 6)] end),
    'guesses', outg, 'solved', solved, 'finished', fin, 'max', 6, 'saved', uid is not null,
    'answer', case when fin then ans.name end, 'link', case when fin then ans.link end);
end $$;

-- Names for the guess box (no answers or clues).
create or replace function public.guesser_names() returns text[]
language sql stable security definer set search_path = '' as $$
  select coalesce(array_agg(name order by name), '{}') from public.island_bank where active $$;

-- Top 10 by current streak. Only members who chose to appear in the members list, plus yourself.
-- Shows first name and island only.
create or replace function public.guesser_leaderboard()
returns table (name text, island text, streak int, solved int, avg_guesses numeric, me boolean)
language sql stable security definer set search_path = '' as $$
  with s as (
    select user_id, day, day - (row_number() over (partition by user_id order by day))::int as grp
      from public.guesser_plays where solved),
  runs as (select user_id, max(day) as last_day, count(*)::int as len from s group by user_id, grp),
  cur as (select user_id, max(len) filter (where last_day >= public.guesser_date() - 1) as streak from runs group by user_id),
  tot as (select user_id, count(*) filter (where solved)::int as solved_n,
                 avg(array_length(guesses, 1)) filter (where solved) as avg_g
            from public.guesser_plays group by user_id)
  select split_part(p.name, ' ', 1), p.island, coalesce(c.streak, 0), t.solved_n, round(t.avg_g, 1), p.id = auth.uid()
    from tot t join public.profiles p on p.id = t.user_id left join cur c on c.user_id = t.user_id
   where t.solved_n > 0 and (p.in_directory or p.id = auth.uid())
   order by 3 desc, 4 desc, 5 asc nulls last limit 10 $$;

revoke execute on function public.guesser_island_for(date) from public, anon, authenticated;
revoke execute on function public.guesser_find(text) from public, anon, authenticated;
revoke execute on function public.guesser_leaderboard() from public, anon;
grant execute on function public.guesser_today(text[], text) to anon, authenticated;
grant execute on function public.guesser_names() to anon, authenticated;
grant execute on function public.guesser_leaderboard() to authenticated;
grant execute on function public.guesser_date() to anon, authenticated;


-- Island Guesser: starting islands
insert into public.island_bank (name, aliases, clues, lat, lon, link) values
('Inis Mór',array['Inishmore','Inis Mor','Árainn']::text[],array['Atlantic Ocean, off Europe''s west coast','About 31 km²','About 800 people','Irish and English','Dún Aonghasa, a prehistoric stone fort on the edge of sheer cliffs','Ireland: the largest of the Aran Islands, County Galway']::text[],53.12,-9.72,'https://en.wikipedia.org/wiki/Inis_M%C3%B3r'),
('Clare Island',array['Oileán Chliara']::text[],array['Atlantic Ocean, at the mouth of a bay in western Europe','About 16 km²','Fewer than 200 people','English','A tower house linked to the ''pirate queen'' Gráinne Mhaol (Grace O''Malley)','Ireland: Clew Bay, County Mayo']::text[],53.8,-9.99,'https://en.wikipedia.org/wiki/Clare_Island'),
('Achill Island',array['Achill','Acaill']::text[],array['Atlantic Ocean, off Europe''s west coast','About 148 km²','About 2,500 people','English and Irish','The largest island off its country''s coast, joined to the mainland by a bridge','Ireland: County Mayo']::text[],53.96,-10.0,'https://en.wikipedia.org/wiki/Achill_Island'),
('Tory Island',array['Toraigh','Tory']::text[],array['Atlantic Ocean, off the north-west of Europe','About 3 km²','Fewer than 150 people','Irish and English','Islanders choose a ''king'' who welcomes visitors off the ferry','Ireland: County Donegal']::text[],55.27,-8.23,'https://en.wikipedia.org/wiki/Tory_Island'),
('Cape Clear Island',array['Cape Clear','Oileán Chléire','Clear Island']::text[],array['Atlantic Ocean, off south-west Europe''s edge','About 6.5 km²','About 100 people','Irish and English','The southernmost inhabited island of its country, with a bird observatory','Ireland: County Cork']::text[],51.43,-9.5,'https://en.wikipedia.org/wiki/Cape_Clear_Island'),
('Sardinia',array['Sardegna']::text[],array['Mediterranean Sea','About 24,000 km²','About 1.6 million people','Italian and Sardinian','Thousands of nuraghe, Bronze Age stone towers','Italy (an autonomous region)']::text[],40.1,9.0,'https://en.wikipedia.org/wiki/Sardinia'),
('Sicily',array['Sicilia']::text[],array['Mediterranean Sea','About 25,700 km², the largest in its sea','About 4.8 million people','Italian and Sicilian','Mount Etna, one of the world''s most active volcanoes','Italy (an autonomous region)']::text[],37.6,14.0,'https://en.wikipedia.org/wiki/Sicily'),
('Crete',array['Kriti','Κρήτη']::text[],array['Mediterranean Sea','About 8,300 km²','About 620,000 people','Greek','The Bronze Age palace of Knossos','Greece']::text[],35.2,24.9,'https://en.wikipedia.org/wiki/Crete'),
('Malta',array['Malta island']::text[],array['Mediterranean Sea','About 250 km²','About half a million people','Maltese and English','The main island of the smallest country in the European Union','Malta']::text[],35.9,14.4,'https://en.wikipedia.org/wiki/Malta_(island)'),
('Cyprus',array['Kıbrıs','Κύπρος']::text[],array['Eastern Mediterranean Sea','About 9,250 km²','About 1.3 million people','Greek and Turkish','An island divided by a UN buffer zone since 1974','The Republic of Cyprus, an EU member state']::text[],35.0,33.2,'https://en.wikipedia.org/wiki/Cyprus'),
('Corsica',array['Corse']::text[],array['Mediterranean Sea','About 8,700 km²','About 350,000 people','French and Corsican','Birthplace of Napoleon Bonaparte','France']::text[],42.1,9.1,'https://en.wikipedia.org/wiki/Corsica'),
('Mallorca',array['Majorca']::text[],array['Mediterranean Sea','About 3,600 km²','Close to a million people','Catalan and Spanish','The largest of the Balearic Islands','Spain']::text[],39.6,2.9,'https://en.wikipedia.org/wiki/Mallorca'),
('Tenerife',array[]::text[],array['Atlantic Ocean, off north-west Africa','About 2,000 km²','Close to a million people','Spanish','Mount Teide, the highest peak in its country','Spain: the Canary Islands, an EU outermost region']::text[],28.3,-16.6,'https://en.wikipedia.org/wiki/Tenerife'),
('Madeira',array[]::text[],array['Atlantic Ocean, off north-west Africa','About 740 km²','About 250,000 people','Portuguese','A famous fortified wine, and the birthplace of Cristiano Ronaldo','Portugal: an autonomous region and EU outermost region']::text[],32.75,-16.95,'https://en.wikipedia.org/wiki/Madeira_Island'),
('São Miguel',array['Sao Miguel','São Miguel Island']::text[],array['Mid-Atlantic Ocean','About 745 km²','About 135,000 people','Portuguese','Volcanic crater lakes and Europe''s oldest tea plantations','Portugal: the largest island of the Azores']::text[],37.78,-25.5,'https://en.wikipedia.org/wiki/S%C3%A3o_Miguel_Island'),
('Iceland',array['Ísland']::text[],array['North Atlantic Ocean, just south of the Arctic Circle','About 103,000 km²','About 390,000 people','Icelandic','The Althing, one of the world''s oldest parliaments, founded in 930','Iceland (an independent country)']::text[],64.9,-18.6,'https://en.wikipedia.org/wiki/Iceland'),
('Gotland',array[]::text[],array['Baltic Sea','About 3,000 km²','About 60,000 people','Swedish','Visby, a walled medieval trading town','Sweden']::text[],57.5,18.5,'https://en.wikipedia.org/wiki/Gotland'),
('Isle of Man',array['Mann','Ellan Vannin']::text[],array['Irish Sea','About 570 km²','About 84,000 people','English and Manx','Tynwald, an ancient parliament, and the TT motorbike races','A self-governing British Crown Dependency']::text[],54.23,-4.55,'https://en.wikipedia.org/wiki/Isle_of_Man'),
('Isle of Skye',array['Skye','An t-Eilean Sgitheanach']::text[],array['Atlantic Ocean, in the Inner Hebrides','About 1,650 km²','About 10,000 people','English and Scottish Gaelic','The jagged Cuillin mountains','Scotland, United Kingdom']::text[],57.3,-6.2,'https://en.wikipedia.org/wiki/Isle_of_Skye'),
('Greenland',array['Kalaallit Nunaat']::text[],array['Between the Arctic and North Atlantic Oceans','About 2.2 million km², the world''s largest island','About 57,000 people','Greenlandic','An ice sheet covering about four-fifths of the land','An autonomous territory within the Kingdom of Denmark']::text[],72.0,-40.0,'https://en.wikipedia.org/wiki/Greenland'),
('Barbados',array[]::text[],array['Atlantic Ocean, at the eastern edge of the Caribbean','About 430 km²','About 280,000 people','English and Bajan','Became a republic in 2021; its prime minister is a leading voice on climate finance','Barbados (an independent country)']::text[],13.19,-59.54,'https://en.wikipedia.org/wiki/Barbados'),
('Jamaica',array[]::text[],array['Caribbean Sea','About 11,000 km²','About 2.8 million people','English and Jamaican Patois','The birthplace of reggae','Jamaica (an independent country)']::text[],18.1,-77.3,'https://en.wikipedia.org/wiki/Jamaica'),
('Trinidad',array[]::text[],array['Caribbean Sea, just off South America','About 4,800 km²','About 1.3 million people','English','The steelpan, and the Pitch Lake, a natural asphalt lake','Trinidad and Tobago']::text[],10.45,-61.25,'https://en.wikipedia.org/wiki/Trinidad'),
('Cuba',array[]::text[],array['Caribbean Sea','About 105,000 km², the largest in its sea','About 10 million people','Spanish','Classic 1950s cars on the streets of its capital','Cuba (an independent country)']::text[],21.5,-79.0,'https://en.wikipedia.org/wiki/Cuba'),
('Puerto Rico',array[]::text[],array['Caribbean Sea and Atlantic Ocean','About 9,100 km²','About 3.2 million people','Spanish and English','El Yunque, a tropical rainforest','A territory of the United States']::text[],18.2,-66.5,'https://en.wikipedia.org/wiki/Puerto_Rico'),
('Dominica',array[]::text[],array['Caribbean Sea','About 750 km²','About 72,000 people','English and Kwéyòl','The Boiling Lake, and the Kalinago Territory','Dominica (an independent country)']::text[],15.41,-61.37,'https://en.wikipedia.org/wiki/Dominica'),
('Martinique',array['Matinik']::text[],array['Caribbean Sea','About 1,130 km²','About 350,000 people','French and Creole','Mount Pelée, whose 1902 eruption destroyed the town of Saint-Pierre','France: an overseas region and part of the EU']::text[],14.65,-61.0,'https://en.wikipedia.org/wiki/Martinique'),
('Mauritius',array['Maurice']::text[],array['Indian Ocean','About 1,860 km²','About 1.2 million people','Mauritian Creole, English and French','The dodo, a bird that lived only here','Mauritius (an independent country)']::text[],-20.3,57.55,'https://en.wikipedia.org/wiki/Mauritius_(island)'),
('Réunion',array['Reunion','La Réunion']::text[],array['Indian Ocean','About 2,500 km²','About 880,000 people','French and Réunion Creole','Piton de la Fournaise, a very active volcano','France: an overseas region and part of the EU']::text[],-21.1,55.5,'https://en.wikipedia.org/wiki/R%C3%A9union'),
('Madagascar',array[]::text[],array['Indian Ocean, off south-east Africa','About 590,000 km², among the world''s five largest islands','About 30 million people','Malagasy and French','Lemurs, and wildlife found nowhere else on Earth','Madagascar (an independent country)']::text[],-19.0,46.7,'https://en.wikipedia.org/wiki/Madagascar'),
('Zanzibar',array['Unguja']::text[],array['Indian Ocean, off East Africa','About 1,700 km²','More than a million people','Swahili','Cloves and spices, and the old Stone Town','Tanzania (a semi-autonomous region)']::text[],-6.13,39.3,'https://en.wikipedia.org/wiki/Unguja'),
('Sri Lanka',array['Lanka']::text[],array['Indian Ocean, off South Asia','About 65,600 km²','About 22 million people','Sinhala and Tamil','Tea plantations, and the rock fortress of Sigiriya','Sri Lanka (an independent country)']::text[],7.9,80.7,'https://en.wikipedia.org/wiki/Sri_Lanka'),
('Socotra',array['Soqotra']::text[],array['Arabian Sea, near the Horn of Africa','About 3,800 km²','About 60,000 people','Soqotri and Arabic','Umbrella-shaped dragon''s blood trees','Yemen']::text[],12.5,53.9,'https://en.wikipedia.org/wiki/Socotra'),
('Bali',array[]::text[],array['Indian Ocean and Bali Sea','About 5,800 km²','About 4.3 million people','Indonesian and Balinese','A mostly Hindu island with terraced rice fields','Indonesia']::text[],-8.4,115.2,'https://en.wikipedia.org/wiki/Bali'),
('Singapore',array['Pulau Ujong']::text[],array['Strait of Malacca, at the tip of the Malay Peninsula','About 730 km²','About 6 million people','English, Malay, Mandarin and Tamil','A city-state with one of the world''s busiest ports','Singapore (an independent country)']::text[],1.35,103.8,'https://en.wikipedia.org/wiki/Singapore'),
('Honshu',array['Honshū']::text[],array['Pacific Ocean and Sea of Japan','About 228,000 km²','About 100 million people','Japanese','Mount Fuji','Japan: its largest island']::text[],36.0,138.0,'https://en.wikipedia.org/wiki/Honshu'),
('Tasmania',array['lutruwita']::text[],array['Southern Ocean and Tasman Sea','About 68,000 km²','About 570,000 people','English','The Tasmanian devil','Australia (a state)']::text[],-42.0,146.6,'https://en.wikipedia.org/wiki/Tasmania'),
('Viti Levu',array[]::text[],array['South Pacific Ocean','About 10,400 km²','About 600,000 people','Fijian, English and Fiji Hindi','Home to the capital, Suva. Its country presided over COP23','Fiji: its largest island']::text[],-17.8,178.0,'https://en.wikipedia.org/wiki/Viti_Levu'),
('Tongatapu',array[]::text[],array['South Pacific Ocean','About 260 km²','About 75,000 people','Tongan and English','Capital island of the Pacific''s only remaining kingdom','Tonga']::text[],-21.15,-175.2,'https://en.wikipedia.org/wiki/Tongatapu'),
('Upolu',array[]::text[],array['South Pacific Ocean','About 1,100 km²','About 140,000 people','Samoan and English','Home to the capital, Apia, and the To Sua ocean trench','Samoa']::text[],-13.9,-171.75,'https://en.wikipedia.org/wiki/Upolu'),
('Funafuti',array[]::text[],array['Central Pacific Ocean','A ring-shaped atoll with under 3 km² of land','About 7,000 people','Tuvaluan and English','Its minister gave a COP26 speech standing knee-deep in the sea','Tuvalu: its capital atoll']::text[],-8.52,179.2,'https://en.wikipedia.org/wiki/Funafuti'),
('Tarawa',array['South Tarawa']::text[],array['Central Pacific Ocean, near the equator','An atoll with about 30 km² of land','About 60,000 people in its southern part','Gilbertese and English','A fierce Second World War battle in 1943','Kiribati: its capital atoll']::text[],1.4,173.0,'https://en.wikipedia.org/wiki/Tarawa'),
('Majuro',array[]::text[],array['North Pacific Ocean','An atoll with about 10 km² of land','About 25,000 people','Marshallese and English','A long, narrow strip of land, in places only a few metres above the sea','The Marshall Islands: its capital atoll']::text[],7.1,171.4,'https://en.wikipedia.org/wiki/Majuro'),
('Rapa Nui',array['Easter Island','Isla de Pascua']::text[],array['South-east Pacific Ocean, one of the world''s most remote inhabited islands','About 164 km²','About 8,000 people','Spanish and Rapa Nui','The moai, giant stone statues','Chile']::text[],-27.12,-109.35,'https://en.wikipedia.org/wiki/Easter_Island'),
('Hawaiʻi Island',array['Hawaii','Hawai''i','Big Island','Hawaii Island']::text[],array['North Pacific Ocean','About 10,400 km²','About 200,000 people','English and Hawaiian','Mauna Kea and the active volcano Kīlauea','United States: the largest island of Hawaiʻi state']::text[],19.6,-155.5,'https://en.wikipedia.org/wiki/Hawaii_(island)'),
('Newfoundland',array['Ktaqmkuk']::text[],array['North Atlantic Ocean','About 108,000 km²','About 480,000 people','English','L''Anse aux Meadows, a thousand-year-old Viking settlement','Canada']::text[],48.9,-56.0,'https://en.wikipedia.org/wiki/Newfoundland_(island)'),
('Prince Edward Island',array['PEI','Epekwitk']::text[],array['Gulf of St. Lawrence, Atlantic Ocean','About 5,700 km²','About 170,000 people','English and French','Anne of Green Gables, and the 13 km Confederation Bridge','Canada (a province)']::text[],46.4,-63.2,'https://en.wikipedia.org/wiki/Prince_Edward_Island'),
('Saint Helena',array['St Helena','St. Helena']::text[],array['South Atlantic Ocean, far from any continent','About 120 km²','About 4,400 people','English','Where Napoleon was exiled and died','A British Overseas Territory']::text[],-15.95,-5.7,'https://en.wikipedia.org/wiki/Saint_Helena'),
('Spitsbergen',array['Svalbard']::text[],array['Arctic Ocean','About 38,000 km²','About 2,500 people','Norwegian','The Global Seed Vault, and Longyearbyen, one of the world''s northernmost towns','Norway: the Svalbard archipelago']::text[],78.6,16.0,'https://en.wikipedia.org/wiki/Spitsbergen'),
('Lesbos',array['Lesvos','Λέσβος']::text[],array['Aegean Sea, close to the Turkish coast','About 1,600 km²','About 85,000 people','Greek','A petrified forest, and the poet Sappho','Greece']::text[],39.2,26.3,'https://en.wikipedia.org/wiki/Lesbos'),
('Bornholm',array[]::text[],array['Baltic Sea','About 590 km²','About 39,000 people','Danish','Round medieval churches, and the nickname ''the sunshine island''','Denmark']::text[],55.1,14.9,'https://en.wikipedia.org/wiki/Bornholm')
on conflict (name) do nothing;


-- Profile photos. Members only (private store, short-lived links), 18+ only, team can remove any photo.
alter table public.profiles add column if not exists avatar_path text;

-- Members can only point their photo at their own folder, and 16-17s can't set one. The team can clear photos.
create or replace function public.protect_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  -- auth.uid() is empty in the SQL editor, so the owner can still promote team members there.
  if auth.uid() is not null and not public.is_team() then
    new.role := old.role;
    new.guardian_ok := old.guardian_ok;
    new.age_band := old.age_band;
    if new.avatar_path is distinct from old.avatar_path and new.avatar_path is not null then
      if new.age_band = '16–17' then raise exception 'Profile photos are for members aged 18 and over.'; end if;
      if split_part(new.avatar_path, '/', 1) <> auth.uid()::text then raise exception 'Not your photo.'; end if;
    end if;
  elsif auth.uid() is not null and new.avatar_path is distinct from old.avatar_path and new.avatar_path is not null
        and split_part(new.avatar_path, '/', 1) <> new.id::text then
    raise exception 'Not this member''s photo.';
  end if;
  return new;
end $$;
revoke execute on function public.protect_profile() from public, anon, authenticated;

-- Who has a photo (signed-in members only). No other profile details.
create or replace view public.member_photos with (security_barrier) as
  select id, avatar_path from public.profiles where avatar_path is not null;
revoke all on public.member_photos from public, anon, authenticated;
grant select on public.member_photos to authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('avatars', 'avatars', false, 2097152, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;

create or replace function public.can_have_photo() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and age_band <> '16–17') $$;
revoke execute on function public.can_have_photo() from public, anon;
grant execute on function public.can_have_photo() to authenticated;

create policy "members see photos" on storage.objects for select to authenticated
  using (bucket_id = 'avatars');
create policy "upload own photo" on storage.objects for insert to authenticated
  with check (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text and (select public.can_have_photo()));
create policy "replace own photo" on storage.objects for update to authenticated
  using (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text)
  with check (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text and (select public.can_have_photo()));
create policy "delete own photo or team" on storage.objects for delete to authenticated
  using (bucket_id = 'avatars' and ((storage.foldername(name))[1] = (select auth.uid())::text or (select public.is_team())));


-- Team members can post as themselves (with an "IYN team" tag) or as the Island Youth Network team.
alter table public.messages add column if not exists author_staff boolean not null default false;
update public.messages set author_staff = true where author_team;
create or replace function public.stamp_message() returns trigger
language plpgsql security definer set search_path = public as $$
declare p public.profiles;
begin
  select * into p from public.profiles where id = auth.uid();
  new.user_id := auth.uid();
  new.author_name := p.name;
  new.author_island := p.island;
  new.author_staff := (p.role = 'team');
  new.author_team := (p.role = 'team') and coalesce(new.author_team, false);
  new.pinned := new.pinned and p.role = 'team';
  new.removed := false;
  return new;
end $$;
revoke execute on function public.stamp_message() from public, anon, authenticated;


-- 18+ only, team approval before access, and automatic moderation of banned words.

-- ---------- Approval ----------
alter table public.profiles add column if not exists status text not null default 'pending'
  check (status in ('pending', 'approved', 'declined'));
alter table public.profiles add column if not exists join_reason text check (join_reason is null or char_length(join_reason) <= 600);
alter table public.profiles add column if not exists reviewed_at timestamptz;
update public.profiles set status = 'approved' where status = 'pending';  -- everyone already in is approved

-- ---------- 18+ only ----------
alter table public.profiles drop constraint if exists adults_only;
alter table public.profiles add constraint adults_only check (age_band <> '16–17');

create or replace function public.is_member() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and (status = 'approved' or role = 'team')) $$;
revoke execute on function public.is_member() from public, anon;
grant execute on function public.is_member() to authenticated;

create or replace function public.can_post() returns boolean
language sql stable security definer set search_path = public as $$ select public.is_member() $$;

create or replace function public.can_have_photo() returns boolean
language sql stable security definer set search_path = public as $$ select public.is_member() $$;

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
begin
  if m->>'age_band' = '16–17' then raise exception 'The Island Youth Network is for people aged 18 and over.'; end if;
  insert into public.profiles (id, name, island, region, age_band, interests, join_reason, status)
  values (new.id,
          coalesce(nullif(m->>'name',''), 'New member'),
          coalesce(nullif(m->>'island',''), 'Unknown'),
          coalesce(nullif(m->>'region',''), 'Other'),
          coalesce(nullif(m->>'age_band',''), '18–24'),
          coalesce(array(select jsonb_array_elements_text(m->'interests')), '{}'),
          left(nullif(m->>'join_reason',''), 600),
          'pending');
  return new;
end $$;

-- Members can't approve themselves; only the team changes status.
create or replace function public.protect_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not public.is_team() then
    new.role := old.role;
    new.guardian_ok := old.guardian_ok;
    new.age_band := old.age_band;
    new.status := old.status;
    new.reviewed_at := old.reviewed_at;
    if new.avatar_path is distinct from old.avatar_path and new.avatar_path is not null
       and split_part(new.avatar_path, '/', 1) <> auth.uid()::text then
      raise exception 'Not your photo.';
    end if;
  elsif auth.uid() is not null then
    if new.status is distinct from old.status then new.reviewed_at := now(); end if;
    if new.avatar_path is distinct from old.avatar_path and new.avatar_path is not null
       and split_part(new.avatar_path, '/', 1) <> new.id::text then
      raise exception 'Not this member''s photo.';
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.protect_profile() from public, anon, authenticated;

-- Member-only content now needs an approved account (or the team).
alter policy "read channels" on public.channels using ((select public.is_member()));
alter policy "read messages" on public.messages using ((select public.is_member()) and ((not removed) or (select public.is_team())));
alter policy "read reactions" on public.reactions using ((select public.is_member()));
alter policy "members watch talks" on public.talks using ((published and (select public.is_member())) or (select public.is_team()));
alter policy "make a report" on public.reports with check (reporter_id = (select auth.uid()) and (select public.is_member()));
alter policy "add rsvp" on public.rsvps with check (user_id = (select auth.uid()) and (select public.is_member()));
alter policy "suggest opportunity" on public.opportunities with check ((select public.is_member()));
alter policy "members see photos" on storage.objects using (bucket_id = 'avatars' and (select public.is_member()));

create or replace view public.directory with (security_barrier) as
  select id, name, island, region, interests, bio, created_at from public.profiles
   where in_directory and status = 'approved' and public.is_member();
create or replace view public.member_photos with (security_barrier) as
  select id, avatar_path from public.profiles where avatar_path is not null and public.is_member();

-- Leaderboard: approved members only.
create or replace function public.guesser_leaderboard()
returns table (name text, island text, streak int, solved int, avg_guesses numeric, me boolean)
language sql stable security definer set search_path = '' as $$
  with s as (
    select user_id, day, day - (row_number() over (partition by user_id order by day))::int as grp
      from public.guesser_plays where solved),
  runs as (select user_id, max(day) as last_day, count(*)::int as len from s group by user_id, grp),
  cur as (select user_id, max(len) filter (where last_day >= public.guesser_date() - 1) as streak from runs group by user_id),
  tot as (select user_id, count(*) filter (where solved)::int as solved_n,
                 avg(array_length(guesses, 1)) filter (where solved) as avg_g
            from public.guesser_plays group by user_id)
  select split_part(p.name, ' ', 1), p.island, coalesce(c.streak, 0), t.solved_n, round(t.avg_g, 1), p.id = auth.uid()
    from tot t join public.profiles p on p.id = t.user_id left join cur c on c.user_id = t.user_id
   where public.is_member() and t.solved_n > 0 and p.status = 'approved' and (p.in_directory or p.id = auth.uid())
   order by 3 desc, 4 desc, 5 asc nulls last limit 10 $$;

-- The team's review list, with the sign-up email so they can check who someone is.
create or replace function public.review_queue()
returns table (id uuid, email text, email_confirmed boolean, name text, island text, region text, age_band text,
               interests text[], join_reason text, status text, created_at timestamptz)
language plpgsql stable security definer set search_path = public, auth as $$
begin
  if not public.is_team() then raise exception 'Team only'; end if;
  return query select p.id, u.email::text, u.email_confirmed_at is not null, p.name, p.island, p.region, p.age_band,
                      p.interests, p.join_reason, p.status, p.created_at
                 from public.profiles p join auth.users u on u.id = p.id
                where p.status <> 'approved' order by (p.status = 'pending') desc, p.created_at;
end $$;
revoke execute on function public.review_queue() from public, anon;
grant execute on function public.review_queue() to authenticated;

-- ---------- Automatic moderation ----------
create table if not exists public.banned_words (
  id         bigint generated always as identity primary key,
  word       text not null unique check (word ~ '^[a-z]{2,40}$'),
  created_at timestamptz not null default now()
);
alter table public.banned_words enable row level security;
drop policy if exists "team reads banned words" on public.banned_words;
create policy "team reads banned words" on public.banned_words for select to authenticated using ((select public.is_team()));
drop policy if exists "team adds banned words" on public.banned_words;
create policy "team adds banned words" on public.banned_words for insert to authenticated with check ((select public.is_team()));
drop policy if exists "team edits banned words" on public.banned_words;
create policy "team edits banned words" on public.banned_words for update to authenticated using ((select public.is_team())) with check ((select public.is_team()));
drop policy if exists "team deletes banned words" on public.banned_words;
create policy "team deletes banned words" on public.banned_words for delete to authenticated using ((select public.is_team()));
grant select, insert, update, delete on public.banned_words to authenticated;

-- True if the text contains a banned word: whole words only (so "Scunthorpe" or "class" are fine),
-- case-insensitive, catching repeated letters ("shiiit") and symbol or digit swaps ("sh1t", "f@ck", "f*ck").
create or replace function public.has_banned_word(t text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare pat text; norm text;
begin
  if t is null or t = '' then return false; end if;
  -- each letter may be repeated or swapped for a symbol or digit: f*ck, f@ck, sh1t, shiiit
  select '\m(' || string_agg(regexp_replace(word, '(.)', '(?:\1|[*@$!#%^&|0-9])+', 'g'), '|') || ')\M' into pat from public.banned_words;
  if pat is null then return false; end if;
  norm := lower(t);
  return norm ~ pat;
end $$;
revoke execute on function public.has_banned_word(text) from public, anon, authenticated;

create or replace function public.moderate_text() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if TG_TABLE_NAME = 'messages' then
    if public.has_banned_word(new.body) then
      raise exception 'Your message wasn''t posted because it contains language that isn''t allowed in the Island Youth Network. Please rephrase it.' using errcode = 'P0001';
    end if;
  elsif TG_TABLE_NAME = 'profiles' then
    if public.has_banned_word(concat_ws(' ', new.name, new.island, new.bio, new.join_reason)) then
      raise exception 'That contains language that isn''t allowed in the Island Youth Network. Please change it.' using errcode = 'P0001';
    end if;
  elsif TG_TABLE_NAME = 'opportunities' then
    if not public.is_team() and public.has_banned_word(concat_ws(' ', new.title, new.org, new.summary, new.who)) then
      raise exception 'That contains language that isn''t allowed in the Island Youth Network. Please change it.' using errcode = 'P0001';
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.moderate_text() from public, anon, authenticated;

drop trigger if exists moderate_messages on public.messages;
create trigger moderate_messages before insert or update of body on public.messages for each row execute function public.moderate_text();
drop trigger if exists moderate_profiles on public.profiles;
create trigger moderate_profiles before insert or update of name, island, bio, join_reason on public.profiles for each row execute function public.moderate_text();
drop trigger if exists moderate_opportunities on public.opportunities;
create trigger moderate_opportunities before insert or update on public.opportunities for each row execute function public.moderate_text();

insert into public.banned_words (word) values
 ('fuck'),('fucks'),('fucked'),('fucker'),('fuckers'),('fucking'),('fuckin'),('fuckoff'),('motherfucker'),('motherfucking'),('fk'),('fck'),('fcking'),('fuk'),('fuking'),('wtf'),('stfu'),
 ('shit'),('shits'),('shite'),('shitty'),('shithead'),('bullshit'),('horseshit'),
 ('cunt'),('cunts'),('twat'),('twats'),('wanker'),('wankers'),('wank'),('bollocks'),('bellend'),('knobhead'),('dickhead'),('dickheads'),('cocksucker'),
 ('bitch'),('bitches'),('bitchy'),('bastard'),('bastards'),('asshole'),('assholes'),('arsehole'),('arseholes'),('dumbass'),('jackass'),
 ('slut'),('sluts'),('whore'),('whores'),('slag'),('skank'),('porn'),('porno'),('nude'),('nudes'),
 ('nigger'),('niggers'),('nigga'),('niggas'),('faggot'),('faggots'),('dyke'),('tranny'),('trannies'),('retard'),('retards'),('retarded'),
 ('paki'),('pakis'),('kike'),('spic'),('wetback'),('gook'),('chink'),('coon'),('raghead'),('towelhead'),('gyppo'),('pikey'),('knacker')
on conflict (word) do nothing;


-- Islanders only: sign-up asks whether you're from an island, the island is checked against a list,
-- recognised islanders are approved automatically when they confirm their email, everyone else waits for the team.

create table if not exists public.known_islands (
  id         bigint generated always as identity primary key,
  name       text not null unique check (char_length(name) between 1 and 80),
  country    text not null default '',
  aliases    text[] not null default '{}',
  counts     boolean not null default true,   -- false = listed, but sent to the team instead of auto-approved
  created_at timestamptz not null default now()
);
alter table public.known_islands enable row level security;
drop policy if exists "team reads islands list" on public.known_islands;
create policy "team reads islands list" on public.known_islands for select to authenticated using ((select public.is_team()));
drop policy if exists "team adds islands list" on public.known_islands;
create policy "team adds islands list" on public.known_islands for insert to authenticated with check ((select public.is_team()));
drop policy if exists "team edits islands list" on public.known_islands;
create policy "team edits islands list" on public.known_islands for update to authenticated using ((select public.is_team())) with check ((select public.is_team()));
drop policy if exists "team deletes islands list" on public.known_islands;
create policy "team deletes islands list" on public.known_islands for delete to authenticated using ((select public.is_team()));
grant select, insert, update, delete on public.known_islands to authenticated;

alter table public.profiles add column if not exists country text check (country is null or char_length(country) <= 80);
alter table public.profiles add column if not exists from_island text check (from_island is null or from_island in ('lives', 'from'));
alter table public.profiles add column if not exists island_check text check (island_check is null or island_check in ('recognised', 'mainland', 'unrecognised'));
alter table public.profiles add column if not exists auto_approved boolean not null default false;

-- "Inis Oírr", "inis oirr", "Isle of Inis Oírr" and "Inis Oírr Island" all become "inis oirr".
create or replace function public.norm_island(t text) returns text
language sql immutable set search_path = '' as $$
  select btrim(regexp_replace(regexp_replace(regexp_replace(
    regexp_replace(translate(lower(coalesce(t, '')),
      'áàâäãåāéèêëēíìîïīóòôöõøōúùûüūçñýÿŵŷ', 'aaaaaaaeeeeeiiiiiooooooouuuuucnyywy'),
      '[ʻ''’`]', '', 'g'),
    '[^a-z0-9]+', ' ', 'g'),
    '^(the |isle of |island of |isla de |ile de |ile d |ilha de |isola di |oilean )', ''),
    '( island| islands| isle| isles| is)$', '')) $$;

-- recognised, mainland (listed but not auto-approved) or unrecognised. Checks each part of "Achill, Mayo".
create or replace function public.island_status(p_island text) returns text
language plpgsql stable security definer set search_path = '' as $$
declare part text; n text; best text := 'unrecognised'; hit boolean;
begin
  for part in select x from regexp_split_to_table(coalesce(p_island, ''), '\s*(,|/|;|\(|\)|\s-\s|\s+and\s+)\s*') x loop
    n := public.norm_island(part);
    continue when n = '';
    select k.counts into hit from public.known_islands k
     where public.norm_island(k.name) = n or exists (select 1 from unnest(k.aliases) a where public.norm_island(a) = n)
     order by k.counts desc limit 1;
    if hit is true then return 'recognised'; end if;
    if hit is false then best := 'mainland'; end if;
  end loop;
  return best;
end $$;
revoke execute on function public.island_status(text) from public;
grant execute on function public.island_status(text) to anon, authenticated;

-- Names for the island box at sign-up (recognised islands only, no other details).
create or replace function public.island_names() returns text[]
language sql stable security definer set search_path = '' as $$
  select coalesce(array_agg(name order by name), '{}') from public.known_islands where counts $$;
grant execute on function public.island_names() to anon, authenticated;

create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb); chk text; ok boolean;
begin
  if m->>'age_band' = '16–17' then raise exception 'The Island Youth Network is for people aged 18 and over.'; end if;
  if coalesce(m->>'from_island', '') not in ('lives', 'from') then
    raise exception 'The Island Youth Network is only for people from island communities.';
  end if;
  chk := public.island_status(m->>'island');
  ok := chk = 'recognised' and new.email_confirmed_at is not null;
  insert into public.profiles (id, name, island, region, age_band, interests, join_reason, country, from_island, island_check, status, auto_approved)
  values (new.id,
          coalesce(nullif(m->>'name',''), 'New member'),
          coalesce(nullif(m->>'island',''), 'Unknown'),
          coalesce(nullif(m->>'region',''), 'Other'),
          coalesce(nullif(m->>'age_band',''), '18–24'),
          coalesce(array(select jsonb_array_elements_text(m->'interests')), '{}'),
          left(nullif(m->>'join_reason',''), 600),
          left(nullif(m->>'country',''), 80),
          m->>'from_island',
          chk,
          case when ok then 'approved' else 'pending' end,
          ok);
  return new;
end $$;

-- When someone confirms their email: approve them straight away if their island is recognised.
create or replace function public.auto_approve_on_confirm() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.email_confirmed_at is null and new.email_confirmed_at is not null then
    perform set_config('iyn.system', 'on', true);
    update public.profiles set status = 'approved', auto_approved = true, reviewed_at = now()
     where id = new.id and status = 'pending' and island_check = 'recognised';
    perform set_config('iyn.system', 'off', true);
  end if;
  return new;
end $$;
revoke execute on function public.auto_approve_on_confirm() from public, anon, authenticated;
drop trigger if exists auto_approve_on_confirm on auth.users;
create trigger auto_approve_on_confirm after update of email_confirmed_at on auth.users
  for each row execute function public.auto_approve_on_confirm();

-- Members can't change their own approval or island check; the automatic approval above can.
create or replace function public.protect_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(current_setting('iyn.system', true), '') = 'on' then return new; end if;
  if auth.uid() is not null and not public.is_team() then
    new.role := old.role;
    new.guardian_ok := old.guardian_ok;
    new.age_band := old.age_band;
    new.status := old.status;
    new.reviewed_at := old.reviewed_at;
    new.island_check := old.island_check;
    new.auto_approved := old.auto_approved;
    new.from_island := old.from_island;
    if new.avatar_path is distinct from old.avatar_path and new.avatar_path is not null
       and split_part(new.avatar_path, '/', 1) <> auth.uid()::text then
      raise exception 'Not your photo.';
    end if;
  elsif auth.uid() is not null then
    if new.status is distinct from old.status then new.reviewed_at := now(); end if;
    if new.avatar_path is distinct from old.avatar_path and new.avatar_path is not null
       and split_part(new.avatar_path, '/', 1) <> new.id::text then
      raise exception 'Not this member''s photo.';
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.protect_profile() from public, anon, authenticated;

-- The team's review list now includes the island check, and recent automatic approvals for spot checks.
drop function if exists public.review_queue();
create or replace function public.review_queue()
returns table (id uuid, email text, email_confirmed boolean, name text, island text, country text, region text, age_band text,
               interests text[], join_reason text, from_island text, island_check text, auto_approved boolean,
               status text, created_at timestamptz)
language plpgsql stable security definer set search_path = public, auth as $$
begin
  if not public.is_team() then raise exception 'Team only'; end if;
  return query select p.id, u.email::text, u.email_confirmed_at is not null, p.name, p.island, p.country, p.region, p.age_band,
                      p.interests, p.join_reason, p.from_island, p.island_check, p.auto_approved, p.status, p.created_at
                 from public.profiles p join auth.users u on u.id = p.id
                where p.status <> 'approved' or (p.auto_approved and p.created_at > now() - interval '30 days')
                order by (p.status = 'pending') desc, p.created_at desc;
end $$;
revoke execute on function public.review_queue() from public, anon;
grant execute on function public.review_queue() to authenticated;


-- Recognised islands (auto-approval list). Mainland Ireland and Great Britain are listed but don't count yet.
insert into public.known_islands (name, country, aliases, counts) values
('Inis Mór','Ireland',array['Inishmore','Inis Mor','Árainn','Aran Islands','Oileáin Árann']::text[],true),
('Inis Meáin','Ireland',array['Inishmaan','Inis Meain']::text[],true),
('Inis Oírr','Ireland',array['Inisheer','Inis Oirr','Inis Thiar']::text[],true),
('Achill Island','Ireland',array['Achill','Acaill']::text[],true),
('Clare Island','Ireland',array['Oileán Chliara']::text[],true),
('Inishturk','Ireland',array['Inis Toirc']::text[],true),
('Inishbofin','Ireland',array['Inis Bó Finne','Inis Bo Finne']::text[],true),
('Inishbiggle','Ireland',array['Inis Bigil']::text[],true),
('Árainn Mhór','Ireland',array['Arranmore','Aran Island','Arainn Mhor']::text[],true),
('Tory Island','Ireland',array['Toraigh','Tory']::text[],true),
('Gola Island','Ireland',array['Gabhla','Gola']::text[],true),
('Inishfree','Ireland',array['Inis Fraoigh']::text[],true),
('Owey Island','Ireland',array['Uaigh']::text[],true),
('Cruit Island','Ireland',array['An Chruit']::text[],true),
('Lettermore','Ireland',array['Leitir Móir']::text[],true),
('Gorumna','Ireland',array['Garmna','Gorumna Island']::text[],true),
('Lettermullan','Ireland',array['Leitir Mealláin']::text[],true),
('Inis Treabhair','Ireland',array[]::text[],true),
('Mweenish','Ireland',array['Maínis']::text[],true),
('Inishlyre','Ireland',array[]::text[],true),
('Collanmore','Ireland',array[]::text[],true),
('Inishcuttle','Ireland',array[]::text[],true),
('Coney Island Sligo','Ireland',array[]::text[],true),
('Valentia Island','Ireland',array['Valentia','Dairbhre']::text[],true),
('Cape Clear Island','Ireland',array['Cape Clear','Oileán Chléire','Clear Island']::text[],true),
('Sherkin Island','Ireland',array['Sherkin','Inis Arcáin']::text[],true),
('Heir Island','Ireland',array['Inis Uí Drisceoil','Hare Island']::text[],true),
('Long Island Cork','Ireland',array[]::text[],true),
('Bere Island','Ireland',array['Oileán Béarra','Bere']::text[],true),
('Whiddy Island','Ireland',array['Whiddy','Faoide']::text[],true),
('Dursey Island','Ireland',array['Dursey','Oileán Baoi']::text[],true),
('Spike Island','Ireland',array[]::text[],true),
('Lambay Island','Ireland',array['Lambay']::text[],true),
('Rathlin Island','Northern Ireland',array['Rathlin','Reachlainn']::text[],true),
('Lewis and Harris','Scotland',array['Lewis','Harris','Isle of Lewis','Isle of Harris','Leòdhas','Na Hearadh','Western Isles','Outer Hebrides','Na h-Eileanan Siar']::text[],true),
('North Uist','Scotland',array['Uibhist a Tuath']::text[],true),
('South Uist','Scotland',array['Uibhist a Deas']::text[],true),
('Benbecula','Scotland',array['Beinn nam Fadhla']::text[],true),
('Barra','Scotland',array['Barraigh']::text[],true),
('Vatersay','Scotland',array[]::text[],true),
('Eriskay','Scotland',array['Èirisgeigh']::text[],true),
('Berneray','Scotland',array[]::text[],true),
('Grimsay','Scotland',array[]::text[],true),
('Scalpay','Scotland',array[]::text[],true),
('Great Bernera','Scotland',array[]::text[],true),
('Isle of Skye','Scotland',array['Skye','An t-Eilean Sgitheanach']::text[],true),
('Raasay','Scotland',array[]::text[],true),
('Eigg','Scotland',array[]::text[],true),
('Rùm','Scotland',array['Rum']::text[],true),
('Muck','Scotland',array[]::text[],true),
('Canna','Scotland',array[]::text[],true),
('Coll','Scotland',array[]::text[],true),
('Tiree','Scotland',array[]::text[],true),
('Isle of Mull','Scotland',array['Mull']::text[],true),
('Iona','Scotland',array[]::text[],true),
('Ulva','Scotland',array[]::text[],true),
('Lismore','Scotland',array[]::text[],true),
('Kerrera','Scotland',array[]::text[],true),
('Luing','Scotland',array[]::text[],true),
('Seil','Scotland',array[]::text[],true),
('Easdale','Scotland',array[]::text[],true),
('Islay','Scotland',array['Ìle']::text[],true),
('Jura','Scotland',array[]::text[],true),
('Colonsay','Scotland',array[]::text[],true),
('Gigha','Scotland',array[]::text[],true),
('Isle of Arran','Scotland',array['Arran']::text[],true),
('Isle of Bute','Scotland',array['Bute']::text[],true),
('Great Cumbrae','Scotland',array['Cumbrae','Millport']::text[],true),
('Orkney','Scotland',array['Orkney Islands','Mainland Orkney']::text[],true),
('Hoy','Scotland',array[]::text[],true),
('Westray','Scotland',array[]::text[],true),
('Papa Westray','Scotland',array[]::text[],true),
('Sanday','Scotland',array[]::text[],true),
('Stronsay','Scotland',array[]::text[],true),
('Eday','Scotland',array[]::text[],true),
('Rousay','Scotland',array[]::text[],true),
('Shapinsay','Scotland',array[]::text[],true),
('North Ronaldsay','Scotland',array[]::text[],true),
('South Ronaldsay','Scotland',array[]::text[],true),
('Flotta','Scotland',array[]::text[],true),
('Shetland','Scotland',array['Shetland Islands','Mainland Shetland']::text[],true),
('Yell','Scotland',array[]::text[],true),
('Unst','Scotland',array[]::text[],true),
('Fetlar','Scotland',array[]::text[],true),
('Whalsay','Scotland',array[]::text[],true),
('Bressay','Scotland',array[]::text[],true),
('Fair Isle','Scotland',array[]::text[],true),
('Foula','Scotland',array[]::text[],true),
('Papa Stour','Scotland',array[]::text[],true),
('Out Skerries','Scotland',array[]::text[],true),
('Burra','Scotland',array[]::text[],true),
('Trondra','Scotland',array[]::text[],true),
('Anglesey','Wales',array['Ynys Môn','Ynys Mon']::text[],true),
('Bardsey Island','Wales',array['Ynys Enlli']::text[],true),
('Caldey Island','Wales',array['Ynys Bŷr']::text[],true),
('Isle of Wight','England',array[]::text[],true),
('Isles of Scilly','England',array['Scilly']::text[],true),
('St Mary''s','England',array[]::text[],true),
('Tresco','England',array[]::text[],true),
('St Martin''s','England',array[]::text[],true),
('Bryher','England',array[]::text[],true),
('St Agnes','England',array[]::text[],true),
('Lundy','England',array[]::text[],true),
('Lindisfarne','England',array['Holy Island']::text[],true),
('Isle of Man','Isle of Man',array['Mann','Ellan Vannin']::text[],true),
('Jersey','Jersey',array[]::text[],true),
('Guernsey','Guernsey',array[]::text[],true),
('Alderney','Guernsey',array[]::text[],true),
('Sark','Guernsey',array[]::text[],true),
('Herm','Guernsey',array[]::text[],true),
('Faroe Islands','Faroe Islands',array['Faroes','Føroyar','Streymoy','Eysturoy','Vágar','Suðuroy','Sandoy','Borðoy']::text[],true),
('Iceland','Iceland',array['Ísland']::text[],true),
('Heimaey','Iceland',array['Westman Islands','Vestmannaeyjar']::text[],true),
('Grímsey','Iceland',array['Grimsey']::text[],true),
('Åland','Finland',array['Aland','Åland Islands','Ahvenanmaa']::text[],true),
('Hailuoto','Finland',array[]::text[],true),
('Gotland','Sweden',array[]::text[],true),
('Öland','Sweden',array['Oland']::text[],true),
('Orust','Sweden',array[]::text[],true),
('Tjörn','Sweden',array['Tjorn']::text[],true),
('Ven','Sweden',array[]::text[],true),
('Bornholm','Denmark',array[]::text[],true),
('Ærø','Denmark',array['Aero']::text[],true),
('Samsø','Denmark',array['Samso']::text[],true),
('Fanø','Denmark',array['Fano']::text[],true),
('Læsø','Denmark',array['Laeso']::text[],true),
('Anholt','Denmark',array[]::text[],true),
('Greenland','Greenland',array['Kalaallit Nunaat']::text[],true),
('Lofoten','Norway',array['Lofoten Islands']::text[],true),
('Vesterålen','Norway',array['Vesteralen']::text[],true),
('Senja','Norway',array[]::text[],true),
('Svalbard','Norway',array['Spitsbergen']::text[],true),
('Saaremaa','Estonia',array[]::text[],true),
('Hiiumaa','Estonia',array[]::text[],true),
('Muhu','Estonia',array[]::text[],true),
('Kihnu','Estonia',array[]::text[],true),
('Ruhnu','Estonia',array[]::text[],true),
('Rügen','Germany',array['Rugen']::text[],true),
('Usedom','Germany',array[]::text[],true),
('Fehmarn','Germany',array[]::text[],true),
('Sylt','Germany',array[]::text[],true),
('Föhr','Germany',array['Fohr']::text[],true),
('Amrum','Germany',array[]::text[],true),
('Pellworm','Germany',array[]::text[],true),
('Helgoland','Germany',array['Heligoland']::text[],true),
('Norderney','Germany',array[]::text[],true),
('Borkum','Germany',array[]::text[],true),
('Juist','Germany',array[]::text[],true),
('Langeoog','Germany',array[]::text[],true),
('Spiekeroog','Germany',array[]::text[],true),
('Wangerooge','Germany',array[]::text[],true),
('Baltrum','Germany',array[]::text[],true),
('Texel','Netherlands',array[]::text[],true),
('Vlieland','Netherlands',array[]::text[],true),
('Terschelling','Netherlands',array[]::text[],true),
('Ameland','Netherlands',array[]::text[],true),
('Schiermonnikoog','Netherlands',array[]::text[],true),
('Corsica','France',array['Corse']::text[],true),
('Belle-Île','France',array['Belle-Ile','Belle Ile en Mer']::text[],true),
('Île de Ré','France',array['Ile de Re']::text[],true),
('Île d''Oléron','France',array['Oleron','Ile d''Oleron']::text[],true),
('Ouessant','France',array['Ushant']::text[],true),
('Île de Sein','France',array['Sein']::text[],true),
('Île de Batz','France',array['Batz']::text[],true),
('Île d''Yeu','France',array['Yeu']::text[],true),
('Noirmoutier','France',array[]::text[],true),
('Groix','France',array[]::text[],true),
('Bréhat','France',array['Brehat']::text[],true),
('Molène','France',array['Molene']::text[],true),
('Houat','France',array[]::text[],true),
('Hoëdic','France',array['Hoedic']::text[],true),
('Porquerolles','France',array[]::text[],true),
('Port-Cros','France',array[]::text[],true),
('Réunion','France',array['Reunion','La Réunion']::text[],true),
('Martinique','France',array['Matinik']::text[],true),
('Guadeloupe','France',array['Basse-Terre','Grande-Terre']::text[],true),
('Marie-Galante','France',array[]::text[],true),
('Les Saintes','France',array[]::text[],true),
('La Désirade','France',array[]::text[],true),
('Mayotte','France',array['Maore']::text[],true),
('Saint-Martin','France',array['Saint Martin']::text[],true),
('Saint-Barthélemy','France',array['St Barts','Saint Barthelemy']::text[],true),
('Saint Pierre and Miquelon','France',array['Saint-Pierre-et-Miquelon']::text[],true),
('New Caledonia','France',array['Nouvelle-Calédonie','Grande Terre','Lifou','Maré','Ouvéa','Isle of Pines']::text[],true),
('French Polynesia','France',array['Polynésie française','Tahiti','Moorea','Bora Bora','Raiatea','Huahine','Marquesas','Nuku Hiva','Tuamotu','Austral Islands','Rangiroa']::text[],true),
('Wallis and Futuna','France',array['Wallis','Futuna','Uvea']::text[],true),
('Mallorca','Spain',array['Majorca']::text[],true),
('Menorca','Spain',array['Minorca']::text[],true),
('Ibiza','Spain',array['Eivissa']::text[],true),
('Formentera','Spain',array[]::text[],true),
('Cabrera','Spain',array[]::text[],true),
('Tenerife','Spain',array[]::text[],true),
('Gran Canaria','Spain',array[]::text[],true),
('Lanzarote','Spain',array[]::text[],true),
('Fuerteventura','Spain',array[]::text[],true),
('La Palma','Spain',array[]::text[],true),
('La Gomera','Spain',array[]::text[],true),
('El Hierro','Spain',array[]::text[],true),
('La Graciosa','Spain',array[]::text[],true),
('Canary Islands','Spain',array['Canarias','Islas Canarias']::text[],true),
('Balearic Islands','Spain',array['Illes Balears','Islas Baleares']::text[],true),
('Madeira','Portugal',array[]::text[],true),
('Porto Santo','Portugal',array[]::text[],true),
('Azores','Portugal',array['Açores','Acores']::text[],true),
('São Miguel','Portugal',array['Sao Miguel']::text[],true),
('Terceira','Portugal',array[]::text[],true),
('Faial','Portugal',array[]::text[],true),
('Pico','Portugal',array[]::text[],true),
('São Jorge','Portugal',array['Sao Jorge']::text[],true),
('Graciosa','Portugal',array[]::text[],true),
('Flores','Portugal',array[]::text[],true),
('Corvo','Portugal',array[]::text[],true),
('Santa Maria','Portugal',array[]::text[],true),
('Sicily','Italy',array['Sicilia']::text[],true),
('Sardinia','Italy',array['Sardegna']::text[],true),
('Elba','Italy',array[]::text[],true),
('Capri','Italy',array[]::text[],true),
('Ischia','Italy',array[]::text[],true),
('Procida','Italy',array[]::text[],true),
('Lampedusa','Italy',array[]::text[],true),
('Linosa','Italy',array[]::text[],true),
('Pantelleria','Italy',array[]::text[],true),
('Lipari','Italy',array['Aeolian Islands','Isole Eolie']::text[],true),
('Salina','Italy',array[]::text[],true),
('Vulcano','Italy',array[]::text[],true),
('Stromboli','Italy',array[]::text[],true),
('Panarea','Italy',array[]::text[],true),
('Filicudi','Italy',array[]::text[],true),
('Alicudi','Italy',array[]::text[],true),
('Favignana','Italy',array['Egadi Islands']::text[],true),
('Levanzo','Italy',array[]::text[],true),
('Marettimo','Italy',array[]::text[],true),
('Ustica','Italy',array[]::text[],true),
('Giglio','Italy',array['Isola del Giglio']::text[],true),
('Capraia','Italy',array[]::text[],true),
('La Maddalena','Italy',array[]::text[],true),
('San Pietro','Italy',array['Carloforte']::text[],true),
('Sant''Antioco','Italy',array[]::text[],true),
('Ponza','Italy',array[]::text[],true),
('Ventotene','Italy',array[]::text[],true),
('Tremiti','Italy',array['Tremiti Islands']::text[],true),
('Crete','Greece',array['Kriti']::text[],true),
('Rhodes','Greece',array['Rodos']::text[],true),
('Lesbos','Greece',array['Lesvos']::text[],true),
('Chios','Greece',array[]::text[],true),
('Samos','Greece',array[]::text[],true),
('Kos','Greece',array[]::text[],true),
('Corfu','Greece',array['Kerkyra']::text[],true),
('Kefalonia','Greece',array['Cephalonia']::text[],true),
('Zakynthos','Greece',array['Zante']::text[],true),
('Lefkada','Greece',array[]::text[],true),
('Ithaca','Greece',array['Ithaki']::text[],true),
('Euboea','Greece',array['Evia']::text[],true),
('Naxos','Greece',array[]::text[],true),
('Paros','Greece',array[]::text[],true),
('Antiparos','Greece',array[]::text[],true),
('Santorini','Greece',array['Thira']::text[],true),
('Mykonos','Greece',array[]::text[],true),
('Syros','Greece',array[]::text[],true),
('Tinos','Greece',array[]::text[],true),
('Andros','Greece',array[]::text[],true),
('Milos','Greece',array[]::text[],true),
('Ios','Greece',array[]::text[],true),
('Amorgos','Greece',array[]::text[],true),
('Sifnos','Greece',array[]::text[],true),
('Serifos','Greece',array[]::text[],true),
('Kythnos','Greece',array[]::text[],true),
('Kea','Greece',array[]::text[],true),
('Folegandros','Greece',array[]::text[],true),
('Sikinos','Greece',array[]::text[],true),
('Anafi','Greece',array[]::text[],true),
('Donousa','Greece',array[]::text[],true),
('Koufonisia','Greece',array[]::text[],true),
('Schinoussa','Greece',array[]::text[],true),
('Iraklia','Greece',array[]::text[],true),
('Patmos','Greece',array[]::text[],true),
('Leros','Greece',array[]::text[],true),
('Lipsi','Greece',array[]::text[],true),
('Agathonisi','Greece',array[]::text[],true),
('Kalymnos','Greece',array[]::text[],true),
('Karpathos','Greece',array[]::text[],true),
('Kasos','Greece',array[]::text[],true),
('Symi','Greece',array[]::text[],true),
('Tilos','Greece',array[]::text[],true),
('Nisyros','Greece',array[]::text[],true),
('Halki','Greece',array[]::text[],true),
('Kastellorizo','Greece',array['Megisti']::text[],true),
('Astypalaia','Greece',array[]::text[],true),
('Lemnos','Greece',array['Limnos']::text[],true),
('Agios Efstratios','Greece',array[]::text[],true),
('Samothrace','Greece',array['Samothraki']::text[],true),
('Thasos','Greece',array[]::text[],true),
('Skiathos','Greece',array[]::text[],true),
('Skopelos','Greece',array[]::text[],true),
('Alonissos','Greece',array[]::text[],true),
('Skyros','Greece',array[]::text[],true),
('Ikaria','Greece',array[]::text[],true),
('Fournoi','Greece',array[]::text[],true),
('Psara','Greece',array[]::text[],true),
('Oinousses','Greece',array[]::text[],true),
('Hydra','Greece',array[]::text[],true),
('Aegina','Greece',array[]::text[],true),
('Poros','Greece',array[]::text[],true),
('Spetses','Greece',array[]::text[],true),
('Salamis','Greece',array['Salamina']::text[],true),
('Kythira','Greece',array[]::text[],true),
('Gavdos','Greece',array[]::text[],true),
('Krk','Croatia',array[]::text[],true),
('Cres','Croatia',array[]::text[],true),
('Lošinj','Croatia',array['Losinj']::text[],true),
('Rab','Croatia',array[]::text[],true),
('Pag','Croatia',array[]::text[],true),
('Brač','Croatia',array['Brac']::text[],true),
('Hvar','Croatia',array[]::text[],true),
('Korčula','Croatia',array['Korcula']::text[],true),
('Vis','Croatia',array[]::text[],true),
('Mljet','Croatia',array[]::text[],true),
('Lastovo','Croatia',array[]::text[],true),
('Dugi Otok','Croatia',array[]::text[],true),
('Šolta','Croatia',array['Solta']::text[],true),
('Ugljan','Croatia',array[]::text[],true),
('Pašman','Croatia',array['Pasman']::text[],true),
('Silba','Croatia',array[]::text[],true),
('Malta','Malta',array[]::text[],true),
('Gozo','Malta',array['Għawdex','Ghawdex']::text[],true),
('Comino','Malta',array['Kemmuna']::text[],true),
('Cyprus','Cyprus',array['Kıbrıs','Κύπρος']::text[],true),
('Bozcaada','Türkiye',array['Tenedos']::text[],true),
('Gökçeada','Türkiye',array['Gokceada','Imbros']::text[],true),
('Antigua and Barbuda','Antigua and Barbuda',array['Antigua','Barbuda']::text[],true),
('Bahamas','Bahamas',array['The Bahamas','New Providence','Nassau','Grand Bahama','Eleuthera','Abaco','Andros','Exuma','Long Island Bahamas','Inagua','Bimini']::text[],true),
('Bahrain','Bahrain',array[]::text[],true),
('Barbados','Barbados',array[]::text[],true),
('Cabo Verde','Cabo Verde',array['Cape Verde','Santiago Cabo Verde','São Vicente','Sao Vicente','Sal','Boa Vista','Fogo','Santo Antão','Maio','Brava','São Nicolau']::text[],true),
('Comoros','Comoros',array['Ngazidja','Grande Comore','Anjouan','Nzwani','Mohéli','Mwali']::text[],true),
('Cuba','Cuba',array[]::text[],true),
('Dominica','Dominica',array[]::text[],true),
('Dominican Republic','Dominican Republic',array['República Dominicana']::text[],true),
('Haiti','Haiti',array['Ayiti']::text[],true),
('Hispaniola','Dominican Republic and Haiti',array[]::text[],true),
('Fiji','Fiji',array['Viti Levu','Vanua Levu','Taveuni','Kadavu','Lau Islands','Ovalau','Rotuma']::text[],true),
('Grenada','Grenada',array['Carriacou','Petite Martinique']::text[],true),
('Jamaica','Jamaica',array[]::text[],true),
('Kiribati','Kiribati',array['Tarawa','South Tarawa','Kiritimati','Christmas Island Kiribati','Abaiang','Butaritari']::text[],true),
('Maldives','Maldives',array['Malé','Addu']::text[],true),
('Marshall Islands','Marshall Islands',array['Majuro','Ebeye','Kwajalein','Jaluit']::text[],true),
('Mauritius','Mauritius',array['Maurice','Rodrigues']::text[],true),
('Micronesia','Federated States of Micronesia',array['FSM','Pohnpei','Chuuk','Yap','Kosrae']::text[],true),
('Nauru','Nauru',array[]::text[],true),
('Palau','Palau',array['Koror','Babeldaob','Peleliu','Angaur']::text[],true),
('Papua New Guinea','Papua New Guinea',array['PNG','New Britain','New Ireland','Bougainville','Manus']::text[],true),
('Saint Kitts and Nevis','Saint Kitts and Nevis',array['St Kitts','Saint Kitts','Nevis','St Kitts and Nevis']::text[],true),
('Saint Lucia','Saint Lucia',array['St Lucia']::text[],true),
('Saint Vincent and the Grenadines','Saint Vincent and the Grenadines',array['St Vincent','Saint Vincent','Bequia','Mustique','Union Island','Canouan','Mayreau']::text[],true),
('Samoa','Samoa',array['Upolu','Savaiʻi','Savaii','Apia']::text[],true),
('São Tomé and Príncipe','São Tomé and Príncipe',array['Sao Tome','São Tomé','Príncipe','Principe','Sao Tome and Principe']::text[],true),
('Seychelles','Seychelles',array['Mahé','Mahe','Praslin','La Digue']::text[],true),
('Singapore','Singapore',array[]::text[],true),
('Solomon Islands','Solomon Islands',array['Guadalcanal','Malaita','Honiara','Makira','Choiseul','Isabel']::text[],true),
('Timor-Leste','Timor-Leste',array['East Timor','Timor','Atauro']::text[],true),
('Tonga','Tonga',array['Tongatapu','Vavaʻu','Vavau','Haʻapai','Haapai','ʻEua','Eua']::text[],true),
('Trinidad and Tobago','Trinidad and Tobago',array['Trinidad','Tobago']::text[],true),
('Tuvalu','Tuvalu',array['Funafuti','Nanumea','Nui','Vaitupu','Nukufetau']::text[],true),
('Vanuatu','Vanuatu',array['Efate','Espiritu Santo','Santo','Tanna','Malekula','Pentecost','Ambae']::text[],true),
('Anguilla','Anguilla',array[]::text[],true),
('Aruba','Aruba',array[]::text[],true),
('Bermuda','Bermuda',array[]::text[],true),
('British Virgin Islands','British Virgin Islands',array['BVI','Tortola','Virgin Gorda','Anegada','Jost Van Dyke']::text[],true),
('Cayman Islands','Cayman Islands',array['Grand Cayman','Cayman Brac','Little Cayman']::text[],true),
('Northern Mariana Islands','Northern Mariana Islands',array['CNMI','Saipan','Tinian']::text[],true),
('Cook Islands','Cook Islands',array['Rarotonga','Aitutaki','Atiu','Mangaia']::text[],true),
('Curaçao','Curaçao',array['Curacao']::text[],true),
('Sint Maarten','Sint Maarten',array['St Maarten']::text[],true),
('Bonaire','Caribbean Netherlands',array[]::text[],true),
('Saba','Caribbean Netherlands',array[]::text[],true),
('Sint Eustatius','Caribbean Netherlands',array['Statia']::text[],true),
('Guam','Guam',array['Guåhån']::text[],true),
('Montserrat','Montserrat',array[]::text[],true),
('Niue','Niue',array[]::text[],true),
('Puerto Rico','Puerto Rico',array['Borinquen','Vieques','Culebra']::text[],true),
('American Samoa','American Samoa',array['Tutuila','Manuʻa','Pago Pago']::text[],true),
('Turks and Caicos Islands','Turks and Caicos Islands',array['Providenciales','Grand Turk','Turks and Caicos']::text[],true),
('US Virgin Islands','US Virgin Islands',array['St Croix','St Thomas','St John','USVI']::text[],true),
('Tokelau','Tokelau',array[]::text[],true),
('Pitcairn Islands','Pitcairn Islands',array['Pitcairn']::text[],true),
('Saint Helena','Saint Helena',array['St Helena']::text[],true),
('Ascension Island','Saint Helena, Ascension and Tristan da Cunha',array['Ascension']::text[],true),
('Tristan da Cunha','Saint Helena, Ascension and Tristan da Cunha',array[]::text[],true),
('Falkland Islands','Falkland Islands',array['Falklands','Islas Malvinas']::text[],true),
('Norfolk Island','Australia',array[]::text[],true),
('Lord Howe Island','Australia',array[]::text[],true),
('Christmas Island','Australia',array[]::text[],true),
('Cocos (Keeling) Islands','Australia',array['Cocos Islands']::text[],true),
('Torres Strait Islands','Australia',array['Thursday Island','Badu','Mabuiag','Saibai','Murray Island']::text[],true),
('Tiwi Islands','Australia',array['Bathurst Island','Melville Island']::text[],true),
('Kangaroo Island','Australia',array[]::text[],true),
('Tasmania','Australia',array['lutruwita']::text[],true),
('Flinders Island','Australia',array[]::text[],true),
('King Island','Australia',array[]::text[],true),
('New Zealand','New Zealand',array['Aotearoa','North Island','Te Ika-a-Māui','South Island','Te Waipounamu']::text[],true),
('Stewart Island','New Zealand',array['Rakiura']::text[],true),
('Chatham Islands','New Zealand',array['Rēkohu','Wharekauri']::text[],true),
('Waiheke Island','New Zealand',array['Waiheke']::text[],true),
('Great Barrier Island','New Zealand',array['Aotea']::text[],true),
('Sri Lanka','Sri Lanka',array['Lanka','Ceylon']::text[],true),
('Madagascar','Madagascar',array[]::text[],true),
('Zanzibar','Tanzania',array['Unguja','Pemba','Zanzibar Archipelago']::text[],true),
('Mafia Island','Tanzania',array[]::text[],true),
('Lamu','Kenya',array['Lamu Island']::text[],true),
('Socotra','Yemen',array['Soqotra']::text[],true),
('Bioko','Equatorial Guinea',array['Fernando Po']::text[],true),
('Annobón','Equatorial Guinea',array['Annobon']::text[],true),
('Bijagós','Guinea-Bissau',array['Bijagos','Bissagos']::text[],true),
('Gorée','Senegal',array['Goree']::text[],true),
('Lakshadweep','India',array[]::text[],true),
('Andaman and Nicobar Islands','India',array['Andaman Islands','Nicobar Islands']::text[],true),
('Penang','Malaysia',array['Pulau Pinang']::text[],true),
('Langkawi','Malaysia',array[]::text[],true),
('Borneo','Brunei, Indonesia and Malaysia',array['Sabah','Sarawak','Kalimantan','Brunei']::text[],true),
('Phuket','Thailand',array[]::text[],true),
('Ko Samui','Thailand',array['Koh Samui']::text[],true),
('Ko Phangan','Thailand',array['Koh Phangan']::text[],true),
('Jeju','South Korea',array['Jeju Island']::text[],true),
('Ulleungdo','South Korea',array['Ulleung']::text[],true),
('Japan','Japan',array['Honshu','Honshū','Hokkaido','Hokkaidō','Kyushu','Kyūshū','Shikoku']::text[],true),
('Okinawa','Japan',array['Ryukyu Islands','Ryūkyū']::text[],true),
('Amami Ōshima','Japan',array['Amami','Amami Oshima']::text[],true),
('Sado','Japan',array['Sado Island']::text[],true),
('Philippines','Philippines',array['Luzon','Mindanao','Visayas','Cebu','Palawan','Bohol','Leyte','Samar','Panay','Negros','Mindoro','Siargao','Batanes']::text[],true),
('Indonesia','Indonesia',array['Java','Jawa','Sumatra','Sulawesi','Bali','Lombok','Flores Indonesia','Sumba','Maluku','Papua','Bangka','Belitung','Nusa Penida']::text[],true),
('Taiwan','Taiwan',array['Formosa','Kinmen','Penghu','Matsu']::text[],true),
('Hainan','China',array[]::text[],true),
('Hong Kong','Hong Kong',array['Lantau','Lamma','Cheung Chau','Hong Kong Island']::text[],true),
('Hawaiʻi','United States',array['Hawaii','Hawai''i','Big Island','Oʻahu','Oahu','Maui','Kauaʻi','Kauai','Molokaʻi','Molokai','Lānaʻi','Lanai','Niʻihau']::text[],true),
('Kodiak Island','United States',array['Kodiak']::text[],true),
('Martha''s Vineyard','United States',array[]::text[],true),
('Nantucket','United States',array[]::text[],true),
('Block Island','United States',array[]::text[],true),
('Mackinac Island','United States',array[]::text[],true),
('Ocracoke','United States',array[]::text[],true),
('Newfoundland','Canada',array['Ktaqmkuk','Newfoundland and Labrador','Fogo Island','Fogo']::text[],true),
('Prince Edward Island','Canada',array['PEI','Epekwitk']::text[],true),
('Cape Breton Island','Canada',array['Cape Breton','Unama''ki']::text[],true),
('Vancouver Island','Canada',array[]::text[],true),
('Haida Gwaii','Canada',array['Queen Charlotte Islands']::text[],true),
('Magdalen Islands','Canada',array['Îles de la Madeleine','Iles de la Madeleine']::text[],true),
('Grand Manan','Canada',array[]::text[],true),
('Salt Spring Island','Canada',array['Salt Spring']::text[],true),
('Baffin Island','Canada',array['Qikiqtaaluk']::text[],true),
('Rapa Nui','Chile',array['Easter Island','Isla de Pascua']::text[],true),
('Chiloé','Chile',array['Chiloe']::text[],true),
('Juan Fernández Islands','Chile',array['Robinson Crusoe Island']::text[],true),
('Galápagos','Ecuador',array['Galapagos','Galápagos Islands']::text[],true),
('Fernando de Noronha','Brazil',array[]::text[],true),
('San Andrés','Colombia',array['San Andres','Providencia','San Andrés y Providencia']::text[],true),
('Roatán','Honduras',array['Roatan','Utila','Bay Islands']::text[],true),
('Isla Margarita','Venezuela',array['Margarita']::text[],true),
('Cozumel','Mexico',array[]::text[],true),
('Isla Mujeres','Mexico',array[]::text[],true),
('Ireland','Ireland',array['Éire','Eire','Republic of Ireland','Dublin','Cork','Galway','Limerick']::text[],false),
('Northern Ireland','United Kingdom',array['Belfast','Derry']::text[],false),
('Great Britain','United Kingdom',array['Britain','England','Scotland','Wales','United Kingdom','UK','London']::text[],false)
on conflict (name) do nothing;
-- ===== Homepage map, stats and anonymous network islands (Dec 2026) =====
-- Homepage 2: member map, network activity, event details, learning pathways, featured island leaders,
-- wider opportunity categories. Everything here ADDS; nothing is dropped or rewritten.

-- 1. Island centres for the member map (island level only; never anyone's address or exact location)
alter table public.known_islands add column if not exists lat double precision check (lat is null or lat between -90 and 90);
alter table public.known_islands add column if not exists lon double precision check (lon is null or lon between -180 and 180);

-- Which listed island a free-text answer refers to ("Achill, Co. Mayo" -> Achill Island).
create or replace function public.island_match(p_island text) returns bigint
language plpgsql stable security definer set search_path = '' as $$
declare part text; n text; hit bigint; fallback bigint;
begin
  for part in select x from regexp_split_to_table(coalesce(p_island, ''), '\s*(,|/|;|\(|\)|\s-\s|\s+and\s+)\s*') x loop
    n := public.norm_island(part);
    continue when n = '';
    select k.id into hit from public.known_islands k
     where public.norm_island(k.name) = n or exists (select 1 from unnest(k.aliases) a where public.norm_island(a) = n)
     order by k.counts desc limit 1;
    if hit is not null then
      if exists (select 1 from public.known_islands where id = hit and counts) then return hit; end if;
      fallback := coalesce(fallback, hit);
    end if;
  end loop;
  -- also try the whole answer, for names that contain "and" (Trinidad and Tobago)
  n := public.norm_island(p_island);
  select k.id into hit from public.known_islands k
   where public.norm_island(k.name) = n or exists (select 1 from unnest(k.aliases) a where public.norm_island(a) = n) limit 1;
  return coalesce(hit, fallback);
end $$;
revoke execute on function public.island_match(text) from public, anon, authenticated;

-- The member map: one marker per island, with a member count. Only approved members are counted.
-- Names and photos are shown only for members who chose to appear in the members list.
create or replace function public.member_map() returns jsonb
language sql stable security definer set search_path = '' as $$
  with m as (
    select p.id, p.name, p.island, p.region, p.in_directory, p.avatar_path, p.created_at, public.island_match(p.island) as kid
      from public.profiles p
     where public.is_member() and (p.status = 'approved' or p.role = 'team')),
  g as (
    select k.id, k.name, k.country, k.lat, k.lon,
           count(*) as members, min(m.created_at) as first_joined,
           mode() within group (order by m.region) as region,
           coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'name', m.name, 'avatar_path', m.avatar_path)
                    order by m.created_at) filter (where m.in_directory), '[]') as people
      from m join public.known_islands k on k.id = m.kid
     where k.lat is not null
     group by k.id)
  select case when not public.is_member() then null else jsonb_build_object(
    'islands', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'country', country, 'region', region,
               'lat', lat, 'lon', lon, 'members', members, 'first_joined', first_joined, 'people', people) order by members desc) from g), '[]'),
    'unplaced', (select count(*) from m left join public.known_islands k on k.id = m.kid where k.lat is null)) end $$;
revoke execute on function public.member_map() from public, anon;
grant execute on function public.member_map() to authenticated;

-- Real network activity for the homepage (counts only, members only).
create or replace function public.network_stats() returns jsonb
language sql stable security definer set search_path = '' as $$
  with m as (
    select p.id, p.island, p.country, p.created_at, public.island_match(p.island) as kid
      from public.profiles p where p.status = 'approved' or p.role = 'team')
  select case when not public.is_member() then null else jsonb_build_object(
    'members', (select count(*) from m),
    'islands', (select count(distinct coalesce(kid::text, public.norm_island(island))) from m),
    'countries', (select count(distinct coalesce(nullif(k.country, ''), nullif(m.country, ''))) from m left join public.known_islands k on k.id = m.kid),
    'new_members_30d', (select count(*) from m where created_at > now() - interval '30 days'),
    'messages_7d', (select count(*) from public.messages where not removed and created_at > now() - interval '7 days'),
    'voices_7d', (select count(distinct user_id) from public.messages where not removed and created_at > now() - interval '7 days'),
    'newest_island', (select jsonb_build_object('name', k.name, 'joined', min(m.created_at))
                        from m join public.known_islands k on k.id = m.kid
                       group by k.name order by min(m.created_at) desc limit 1)) end $$;
revoke execute on function public.network_stats() from public, anon;
grant execute on function public.network_stats() to authenticated;

-- 2. Events: a start time (shown in each member's own time zone), format and host
alter table public.events add column if not exists starts_at timestamptz;
alter table public.events add column if not exists format text check (format is null or format in ('Online', 'In person', 'Hybrid'));
alter table public.events add column if not exists host text check (host is null or char_length(host) <= 120);

-- 3. Talks: learning pathways (a talk can belong to a pathway, in order)
alter table public.talks add column if not exists pathway text check (pathway is null or char_length(pathway) <= 80);
alter table public.talks add column if not exists pathway_step int check (pathway_step is null or pathway_step between 1 and 99);
alter table public.talks add column if not exists captions boolean not null default false;

-- 4. Opportunities: age eligibility and more categories
alter table public.opportunities add column if not exists ages text check (ages is null or char_length(ages) <= 40);
alter table public.opportunities drop constraint if exists opportunities_kind_check;
alter table public.opportunities add constraint opportunities_kind_check check (kind = any (array[
  'Funding', 'Exchanges and travel', 'Fellowships and training', 'Awards', 'Network',
  'Conferences', 'Jobs', 'Delegations']));

-- 5. Featured island leaders: approved member stories, rotated by the team
create table if not exists public.featured_leaders (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (char_length(name) between 1 and 80),
  island      text not null check (char_length(island) between 1 and 80),
  role_line   text check (role_line is null or char_length(role_line) <= 140),
  quote       text not null check (char_length(quote) between 1 and 400),
  story       text check (story is null or char_length(story) <= 1500),
  photo_url   text check (photo_url is null or photo_url ~ '^https://'),
  link        text check (link is null or link ~ '^https://'),
  member_id   uuid references public.profiles(id) on delete set null,
  consent     boolean not null default false,
  show_from   date not null default current_date,
  active      boolean not null default true,
  created_at  timestamptz not null default now()
);
alter table public.featured_leaders enable row level security;
drop policy if exists "members see featured leaders" on public.featured_leaders;
create policy "members see featured leaders" on public.featured_leaders for select to authenticated
  using (((select public.is_member()) and active and consent and show_from <= current_date) or (select public.is_team()));
drop policy if exists "team manages featured leaders" on public.featured_leaders;
create policy "team manages featured leaders" on public.featured_leaders for all to authenticated
  using ((select public.is_team())) with check ((select public.is_team()));
grant select, insert, update, delete on public.featured_leaders to authenticated;
-- Network members without an app account, shown on the member map anonymously.
-- Island level only: no names, no personal details. Managed by the Island Youth Network team.
-- ADDITIVE: one new table; member_map() and network_stats() are replaced to include it.
create table if not exists public.network_islands (
  id bigint generated always as identity primary key,
  island text not null check (char_length(island) between 1 and 120),
  country text check (country is null or char_length(country) <= 120),
  lat double precision not null check (lat between -90 and 90),
  lon double precision not null check (lon between -180 and 180),
  people integer not null default 1 check (people between 1 and 500),
  added_at timestamptz not null default now(),
  note text check (note is null or char_length(note) <= 300)
);
alter table public.network_islands enable row level security;
drop policy if exists "team manages network islands" on public.network_islands;
create policy "team manages network islands" on public.network_islands
  for all to authenticated using (public.is_team()) with check (public.is_team());

create or replace function public.member_map() returns jsonb
language sql stable security definer set search_path = '' as $$
  with m as (
    select p.id, p.name, p.island, p.region, p.in_directory, p.avatar_path, p.created_at, public.island_match(p.island) as kid
      from public.profiles p
     where public.is_member() and (p.status = 'approved' or p.role = 'team')),
  g as (
    select k.id, k.name, k.country, k.lat, k.lon,
           count(*) as members, min(m.created_at) as first_joined,
           mode() within group (order by m.region) as region,
           coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'name', m.name, 'avatar_path', m.avatar_path)
                    order by m.created_at) filter (where m.in_directory), '[]') as people
      from m join public.known_islands k on k.id = m.kid
     where k.lat is not null
     group by k.id),
  n as (
    select min(id) as id, island as name, min(country) as country, avg(lat) as lat, avg(lon) as lon,
           sum(people)::bigint as members, min(added_at) as first_joined
      from public.network_islands where public.is_member() group by island),
  a as (
    select coalesce(g.id, -n.id) as id, coalesce(g.name, n.name) as name, coalesce(g.country, n.country) as country,
           coalesce(g.lat, n.lat) as lat, coalesce(g.lon, n.lon) as lon,
           coalesce(g.members, 0) + coalesce(n.members, 0) as members,
           least(g.first_joined, n.first_joined) as first_joined, g.region,
           coalesce(g.people, '[]'::jsonb) as people
      from g full join n on public.norm_island(g.name) = public.norm_island(n.name))
  select case when not public.is_member() then null else jsonb_build_object(
    'islands', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'name', name, 'country', country, 'region', region,
               'lat', lat, 'lon', lon, 'members', members, 'first_joined', first_joined, 'people', people) order by members desc) from a), '[]'),
    'unplaced', (select count(*) from m left join public.known_islands k on k.id = m.kid where k.lat is null)) end $$;
revoke execute on function public.member_map() from public, anon;
grant execute on function public.member_map() to authenticated;

create or replace function public.network_stats() returns jsonb
language sql stable security definer set search_path = '' as $$
  with m as (
    select p.id, p.island, p.country, p.created_at, public.island_match(p.island) as kid
      from public.profiles p where p.status = 'approved' or p.role = 'team'),
  places as (
    select coalesce(k.name, public.norm_island(m.island)) as island, coalesce(nullif(k.country, ''), nullif(m.country, '')) as country, m.created_at
      from m left join public.known_islands k on k.id = m.kid
    union all
    select island, country, added_at from public.network_islands)
  select case when not public.is_member() then null else jsonb_build_object(
    'members', (select count(*) from m) + (select coalesce(sum(people), 0) from public.network_islands),
    'islands', (select count(distinct public.norm_island(island)) from places),
    'countries', (select count(distinct country) from places),
    'new_members_30d', (select count(*) from m where created_at > now() - interval '30 days'),
    'messages_7d', (select count(*) from public.messages where not removed and created_at > now() - interval '7 days'),
    'voices_7d', (select count(distinct user_id) from public.messages where not removed and created_at > now() - interval '7 days'),
    'newest_island', (select jsonb_build_object('name', island, 'joined', min(created_at))
                        from places group by island order by min(created_at) desc limit 1)) end $$;
revoke execute on function public.network_stats() from public, anon;
grant execute on function public.network_stats() to authenticated;
-- ===== Opportunities membership wall (Dec 2026) =====
-- Opportunities behind the membership wall (Dec 2026)
-- ADDITIVE columns + a narrower read policy:
--   visitors (anon) and signed-in people who are not yet approved see only Island Youth Network delegations
--   and opportunities the team marks as a public preview; approved members and the team see everything published.
alter table public.opportunities add column if not exists iyn boolean not null default false;
alter table public.opportunities add column if not exists public_preview boolean not null default false;
alter table public.opportunities add column if not exists sort_order integer;

drop policy if exists "read opportunities" on public.opportunities;
drop policy if exists "members read opportunities" on public.opportunities;
drop policy if exists "visitors read opportunity previews" on public.opportunities;
create policy "members read opportunities" on public.opportunities for select to authenticated
  using ((status = 'published' and (public.is_member() or iyn or public_preview)) or public.is_team() or submitted_by = auth.uid());
create policy "visitors read opportunity previews" on public.opportunities for select to anon
  using (status = 'published' and (iyn or public_preview));

-- how many open opportunities members can see (a number only, for the wall)
create or replace function public.open_opportunity_count() returns integer
language sql stable security definer set search_path = '' as $$
  select count(*)::int from public.opportunities
   where status = 'published' and (deadline is null or deadline >= current_date) $$;
revoke execute on function public.open_opportunity_count() from public;
grant execute on function public.open_opportunity_count() to anon, authenticated;
-- ===== Swear-word filter: only real look-alike swaps count (Dec 2026) =====
-- Digits stand in for a letter only where they look like it (0=o, 1=i/l, 3=e, 4=a, 5=s, 7=t, 8=b, 9=g),
-- symbols (* # % ^ &) only for vowels, so dates, ages and times ("2027", "18+", "12:00") are never blocked.
create or replace function public.banned_letter(c text) returns text
language sql immutable set search_path = '' as $$
  select case c
    when 'a' then '[a@4*#%^&]' when 'e' then '[e3*#%^&]' when 'i' then '[i1!|*#%^&]' when 'o' then '[o0*#%^&]'
    when 'u' then '[uv*#%^&]' when 's' then '[s$5]' when 't' then '[t7+]' when 'l' then '[l1|]' when 'g' then '[g9]'
    when 'b' then '[b8]' else regexp_replace(c, '([^a-z0-9])', '\\\1', 'g') end || '+' $$;

create or replace function public.has_banned_word(t text) returns boolean
language plpgsql stable security definer set search_path to 'public' as $function$
declare pat text;
begin
  if t is null or t = '' then return false; end if;
  select '(?<![a-z0-9_])(' || string_agg((select string_agg(public.banned_letter(ch), '' order by n)
                              from regexp_split_to_table(lower(word), '') with ordinality as x(ch, n)), '|') || ')(?![a-z0-9_])'
    into pat from public.banned_words;
  if pat is null then return false; end if;
  return lower(t) ~ pat;
end $function$;
-- ===== Delegation manager (Dec 2026) =====
-- Adds only: new tables, functions and one private file store. Nothing existing is changed or removed.
-- Who sees what:
--   everyone         published delegations and their "about" information
--   an applicant     their own application, and its outcome once the team releases decisions
--   delegates        reading, documents to send, sessions, reports and first-hand details of their own delegation
--   the team         everything, including scores and notes, which applicants never see

create table if not exists public.delegations (
  id uuid primary key default gen_random_uuid(),
  title text not null check (char_length(title) between 1 and 160),
  format text not null default 'Virtual' check (format in ('Virtual','In person','Hybrid')),
  place text check (char_length(place) <= 120),
  timezone text not null default 'Europe/Dublin' check (char_length(timezone) <= 60),
  starts_on date,
  ends_on date,
  dates_note text check (char_length(dates_note) <= 160),
  summary text not null default '' check (char_length(summary) <= 600),
  details text not null default '' check (char_length(details) <= 8000),
  who text check (char_length(who) <= 400),
  offer text check (char_length(offer) <= 600),
  places integer check (places between 1 and 500),
  apply_by date,
  status text not null default 'draft' check (status in ('draft','open','closed','finished')),
  questions jsonb not null default '[]'::jsonb check (jsonb_typeof(questions) = 'array'),
  opportunity_id uuid references public.opportunities(id) on delete set null,
  created_by uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  check (ends_on is null or starts_on is null or ends_on >= starts_on)
);
create index if not exists delegations_opportunity_idx on public.delegations(opportunity_id);
create index if not exists delegations_created_by_idx on public.delegations(created_by);

create table if not exists public.delegation_applications (
  id uuid primary key default gen_random_uuid(),
  delegation_id uuid not null references public.delegations(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  answers jsonb not null default '{}'::jsonb,
  status text not null default 'submitted' check (status in ('submitted','withdrawn')),
  outcome text check (outcome in ('offer','waitlist','decline')),
  outcome_at timestamptz,
  response text check (response in ('accepted','declined')),
  submitted_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (delegation_id, user_id)
);
create index if not exists delegation_applications_user_idx on public.delegation_applications(user_id);

-- team only: the working decision, kept apart so applicants can't see it before it's released
create table if not exists public.delegation_decisions (
  application_id uuid primary key references public.delegation_applications(id) on delete cascade,
  stage text not null default 'new' check (stage in ('new','shortlist','offer','waitlist','decline')),
  updated_at timestamptz not null default now()
);
create table if not exists public.delegation_reviews (
  application_id uuid not null references public.delegation_applications(id) on delete cascade,
  reviewer_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  score integer check (score between 1 and 5),
  note text check (char_length(note) <= 2000),
  updated_at timestamptz not null default now(),
  primary key (application_id, reviewer_id)
);
create index if not exists delegation_reviews_reviewer_idx on public.delegation_reviews(reviewer_id);

create table if not exists public.delegation_members (
  delegation_id uuid not null references public.delegations(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  role text not null default 'Delegate' check (char_length(role) between 1 and 60),
  joined_at timestamptz not null default now(),
  primary key (delegation_id, user_id)
);
create index if not exists delegation_members_user_idx on public.delegation_members(user_id);

-- about = public information; the rest is for delegates
create table if not exists public.delegation_items (
  id uuid primary key default gen_random_uuid(),
  delegation_id uuid not null references public.delegations(id) on delete cascade,
  section text not null check (section in ('about','update','reading','document')),
  title text not null check (char_length(title) between 1 and 200),
  note text check (char_length(note) <= 4000),
  url text check (url ~ '^https://'),
  file_path text,
  file_name text,
  due_on date,
  sort integer not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists delegation_items_delegation_idx on public.delegation_items(delegation_id);
create index if not exists delegation_items_file_idx on public.delegation_items(file_path);

create table if not exists public.delegation_ticks (
  item_id uuid not null references public.delegation_items(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  done_at timestamptz not null default now(),
  primary key (item_id, user_id)
);
create index if not exists delegation_ticks_user_idx on public.delegation_ticks(user_id);

create table if not exists public.delegation_uploads (
  id uuid primary key default gen_random_uuid(),
  item_id uuid not null references public.delegation_items(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  file_path text not null unique,
  file_name text not null check (char_length(file_name) <= 200),
  created_at timestamptz not null default now()
);
create index if not exists delegation_uploads_item_idx on public.delegation_uploads(item_id);
create index if not exists delegation_uploads_user_idx on public.delegation_uploads(user_id);

create table if not exists public.delegation_travel (
  delegation_id uuid not null references public.delegations(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  arrival text check (char_length(arrival) <= 600),
  departure text check (char_length(departure) <= 600),
  staying text check (char_length(staying) <= 600),
  needs text check (char_length(needs) <= 1000),
  emergency text check (char_length(emergency) <= 300),
  booked boolean not null default false,
  updated_at timestamptz not null default now(),
  primary key (delegation_id, user_id)
);
create index if not exists delegation_travel_user_idx on public.delegation_travel(user_id);

create table if not exists public.delegation_sessions (
  id uuid primary key default gen_random_uuid(),
  delegation_id uuid not null references public.delegations(id) on delete cascade,
  title text not null check (char_length(title) between 1 and 200),
  starts_at timestamptz not null,
  ends_at timestamptz,
  place text check (char_length(place) <= 160),
  url text check (url ~ '^https://'),
  note text check (char_length(note) <= 2000),
  spots integer check (spots between 1 and 100),
  check (ends_at is null or ends_at > starts_at)
);
create index if not exists delegation_sessions_delegation_idx on public.delegation_sessions(delegation_id);
create table if not exists public.delegation_shifts (
  session_id uuid not null references public.delegation_sessions(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  primary key (session_id, user_id)
);
create index if not exists delegation_shifts_user_idx on public.delegation_shifts(user_id);

create table if not exists public.delegation_reports (
  id uuid primary key default gen_random_uuid(),
  delegation_id uuid not null references public.delegations(id) on delete cascade,
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  report_on date not null default current_date,
  headline text not null check (char_length(headline) between 1 and 200),
  happened text not null default '' check (char_length(happened) <= 4000),
  islands text not null default '' check (char_length(islands) <= 4000),
  next_steps text not null default '' check (char_length(next_steps) <= 2000),
  share_ok boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists delegation_reports_delegation_idx on public.delegation_reports(delegation_id);
create index if not exists delegation_reports_user_idx on public.delegation_reports(user_id);

-- ---------- helpers ----------
create or replace function public.is_delegate(d uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select public.is_team() or (public.is_member() and exists (
    select 1 from public.delegation_members where delegation_id = d and user_id = auth.uid())) $$;

create or replace function public.dg_item_delegation(i uuid) returns uuid
language sql stable security definer set search_path = '' as $$
  select delegation_id from public.delegation_items where id = i $$;
create or replace function public.dg_session_delegation(s uuid) returns uuid
language sql stable security definer set search_path = '' as $$
  select delegation_id from public.delegation_sessions where id = s $$;

-- files live at <delegation>/shared/<file> (team) and <delegation>/people/<user>/<file> (a delegate's own)
create or replace function public.dg_own_file(p text) returns boolean
language sql stable security definer set search_path = '' as $$
  select split_part(p, '/', 2) = 'people' and split_part(p, '/', 3) = auth.uid()::text and split_part(p, '/', 4) <> ''
     and exists (select 1 from public.delegation_members where delegation_id::text = split_part(p, '/', 1) and user_id = auth.uid()) $$;
create or replace function public.dg_can_read_file(p text) returns boolean
language sql stable security definer set search_path = '' as $$
  select public.is_team()
      or (split_part(p, '/', 2) = 'people' and split_part(p, '/', 3) = auth.uid()::text)
      or exists (select 1 from public.delegation_items i join public.delegations d on d.id = i.delegation_id
                  where i.file_path = p and split_part(p, '/', 2) = 'shared' and split_part(p, '/', 1) = d.id::text
                    and (public.is_delegate(d.id) or (i.section = 'about' and d.status <> 'draft'))) $$;

-- ---------- applying ----------
create or replace function public.dg_apply(d uuid, p_answers jsonb, p_agree boolean) returns uuid
language plpgsql security definer set search_path = '' as $$
declare dg public.delegations; q jsonb; clean jsonb := '{}'; a text; rid uuid;
begin
  if not public.is_member() then raise exception 'Please join the network, and wait to be approved, before applying.'; end if;
  select * into dg from public.delegations where id = d;
  if dg.id is null or dg.status <> 'open' then raise exception 'This delegation isn''t open for applications.'; end if;
  if dg.apply_by is not null and (now() at time zone 'Europe/Dublin')::date > dg.apply_by then
    raise exception 'Applications have closed.'; end if;
  if p_agree is not true then raise exception 'Please tick the box to agree before sending.'; end if;
  if jsonb_typeof(p_answers) is distinct from 'object' then raise exception 'Something went wrong with your answers. Please try again.'; end if;
  for q in select * from jsonb_array_elements(dg.questions) loop
    a := btrim(coalesce(p_answers->>(q->>'q'), ''));
    if a = '' and coalesce((q->>'req')::boolean, false) then raise exception 'Please answer: %', q->>'q'; end if;
    if char_length(a) > 3000 then raise exception 'Please shorten your answer to: %', q->>'q'; end if;
    clean := clean || jsonb_build_object(q->>'q', a);
  end loop;
  if exists (select 1 from public.delegation_members where delegation_id = d and user_id = auth.uid()) then
    raise exception 'You''re already in this delegation.'; end if;
  if exists (select 1 from public.delegation_applications where delegation_id = d and user_id = auth.uid() and outcome is not null) then
    raise exception 'A decision has already been made on your application.'; end if;
  insert into public.delegation_applications (delegation_id, user_id, answers) values (d, auth.uid(), clean)
  on conflict (delegation_id, user_id) do update set answers = excluded.answers, status = 'submitted', updated_at = now()
  returning id into rid;
  return rid;
end $$;

create or replace function public.dg_withdraw(d uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  update public.delegation_applications set status = 'withdrawn', updated_at = now()
   where delegation_id = d and user_id = auth.uid() and response is null;
  if not found then raise exception 'There''s no application to withdraw. If you''ve accepted a place, please contact the team.'; end if;
end $$;

create or replace function public.dg_respond(d uuid, p_accept boolean) returns void
language plpgsql security definer set search_path = '' as $$
declare ap public.delegation_applications; dg public.delegations;
begin
  if not public.is_member() then raise exception 'Members only'; end if;
  select * into dg from public.delegations where id = d for update;
  select * into ap from public.delegation_applications where delegation_id = d and user_id = auth.uid() for update;
  if ap.id is null or ap.status <> 'submitted' or ap.outcome is distinct from 'offer' or ap.response is not null then
    raise exception 'There''s no offer waiting for an answer.'; end if;
  if p_accept then
    if dg.places is not null and (select count(*) from public.delegation_members where delegation_id = d) >= dg.places then
      raise exception 'All the places have been filled. Please contact the team.'; end if;
    insert into public.delegation_members (delegation_id, user_id) values (d, auth.uid()) on conflict do nothing;
  end if;
  update public.delegation_applications set response = case when p_accept then 'accepted' else 'declined' end, updated_at = now() where id = ap.id;
end $$;

-- ---------- team ----------
create or replace function public.dg_applicants(d uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.is_team() then raise exception 'Team only'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'user_id', a.user_id, 'name', p.name, 'email', u.email, 'island', p.island,
      'country', p.country, 'region', p.region, 'age_band', p.age_band, 'answers', a.answers, 'status', a.status, 'outcome', a.outcome,
      'response', a.response, 'submitted_at', a.submitted_at, 'stage', coalesce(x.stage, 'new'),
      'reviews', coalesce((select jsonb_agg(jsonb_build_object('reviewer_id', r.reviewer_id, 'name', rp.name, 'score', r.score, 'note', r.note) order by r.updated_at)
                             from public.delegation_reviews r join public.profiles rp on rp.id = r.reviewer_id where r.application_id = a.id), '[]'::jsonb))
      order by a.submitted_at)
    from public.delegation_applications a join public.profiles p on p.id = a.user_id join auth.users u on u.id = a.user_id
    left join public.delegation_decisions x on x.application_id = a.id where a.delegation_id = d), '[]'::jsonb);
end $$;

create or replace function public.dg_release(d uuid) returns integer
language plpgsql security definer set search_path = '' as $$
declare n integer;
begin
  if not public.is_team() then raise exception 'Team only'; end if;
  update public.delegation_applications a set outcome = x.stage, outcome_at = now()
    from public.delegation_decisions x
   where x.application_id = a.id and a.delegation_id = d and a.status = 'submitted' and a.response is null
     and x.stage in ('offer','waitlist','decline') and a.outcome is distinct from x.stage;
  get diagnostics n = row_count;
  return n;
end $$;

-- names of the people in a delegation (emails for the team only)
create or replace function public.dg_people(d uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.is_delegate(d) then raise exception 'Delegates only'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('user_id', m.user_id, 'name', p.name, 'island', p.island, 'role', m.role)
      || case when public.is_team() then jsonb_build_object('email', u.email) else '{}'::jsonb end order by (m.role = 'Delegate'), p.name)
    from public.delegation_members m join public.profiles p on p.id = m.user_id join auth.users u on u.id = m.user_id
   where m.delegation_id = d), '[]'::jsonb);
end $$;

-- put yourself (or, for the team, anyone in the delegation) on a session, or take them off
create or replace function public.dg_shift(s uuid, p_on boolean, p_user uuid default null) returns void
language plpgsql security definer set search_path = '' as $$
declare ses public.delegation_sessions; who uuid := coalesce(p_user, auth.uid());
begin
  select * into ses from public.delegation_sessions where id = s for update;
  if ses.id is null or not public.is_delegate(ses.delegation_id) then raise exception 'Delegates only'; end if;
  if who <> auth.uid() and not public.is_team() then raise exception 'You can only change your own sessions.'; end if;
  if not p_on then delete from public.delegation_shifts where session_id = s and user_id = who; return; end if;
  if not exists (select 1 from public.delegation_members where delegation_id = ses.delegation_id and user_id = who) then
    raise exception 'Only people in the delegation can cover a session.'; end if;
  if ses.spots is not null and (select count(*) from public.delegation_shifts where session_id = s and user_id <> who) >= ses.spots then
    raise exception 'This session is already covered.'; end if;
  insert into public.delegation_shifts (session_id, user_id) values (s, who) on conflict do nothing;
end $$;

create or replace function public.dg_moderate_report() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if public.has_banned_word(concat_ws(' ', new.headline, new.happened, new.islands, new.next_steps)) then
    raise exception 'Your report contains language that isn''t allowed in the Island Youth Network. Please rephrase it.' using errcode = 'P0001'; end if;
  return new;
end $$;
drop trigger if exists dg_moderate_report on public.delegation_reports;
create trigger dg_moderate_report before insert or update on public.delegation_reports for each row execute function public.dg_moderate_report();

-- ---------- permissions ----------
do $$ declare t text; begin
  foreach t in array array['delegations','delegation_applications','delegation_decisions','delegation_reviews','delegation_members','delegation_items',
    'delegation_ticks','delegation_uploads','delegation_travel','delegation_sessions','delegation_shifts','delegation_reports'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
  end loop;
end $$;
grant select on public.delegations, public.delegation_items to anon;
grant select, insert, update, delete on public.delegations, public.delegation_items, public.delegation_members, public.delegation_sessions,
  public.delegation_decisions, public.delegation_reviews, public.delegation_travel, public.delegation_reports to authenticated;
grant select, insert, delete on public.delegation_ticks, public.delegation_uploads to authenticated;
grant select, delete on public.delegation_applications to authenticated;
grant select on public.delegation_shifts to authenticated;

revoke execute on function public.is_delegate(uuid), public.dg_item_delegation(uuid), public.dg_session_delegation(uuid), public.dg_own_file(text),
  public.dg_can_read_file(text), public.dg_apply(uuid,jsonb,boolean), public.dg_withdraw(uuid), public.dg_respond(uuid,boolean), public.dg_applicants(uuid),
  public.dg_release(uuid), public.dg_people(uuid), public.dg_shift(uuid,boolean,uuid), public.dg_moderate_report() from public, anon, authenticated;
grant execute on function public.is_delegate(uuid), public.dg_item_delegation(uuid), public.dg_session_delegation(uuid), public.dg_own_file(text),
  public.dg_apply(uuid,jsonb,boolean), public.dg_withdraw(uuid), public.dg_respond(uuid,boolean), public.dg_applicants(uuid),
  public.dg_release(uuid), public.dg_people(uuid), public.dg_shift(uuid,boolean,uuid) to authenticated;
grant execute on function public.dg_can_read_file(text) to anon, authenticated;

do $$ declare r record; begin
  for r in select policyname, tablename from pg_policies where schemaname = 'public' and tablename like 'delegation%' loop
    execute format('drop policy %I on public.%I', r.policyname, r.tablename); end loop;
end $$;

create policy "visitors read delegations" on public.delegations for select to anon using (status <> 'draft');
create policy "read delegations" on public.delegations for select to authenticated using (status <> 'draft' or (select public.is_team()));
create policy "team adds delegations" on public.delegations for insert to authenticated with check ((select public.is_team()));
create policy "team edits delegations" on public.delegations for update to authenticated using ((select public.is_team())) with check ((select public.is_team()));
create policy "team deletes delegations" on public.delegations for delete to authenticated using ((select public.is_team()));

create policy "visitors read about items" on public.delegation_items for select to anon
  using (section = 'about' and exists (select 1 from public.delegations d where d.id = delegation_id and d.status <> 'draft'));
create policy "read items" on public.delegation_items for select to authenticated
  using ((section = 'about' and exists (select 1 from public.delegations d where d.id = delegation_id and d.status <> 'draft')) or public.is_delegate(delegation_id));
create policy "team adds items" on public.delegation_items for insert to authenticated with check ((select public.is_team()));
create policy "team edits items" on public.delegation_items for update to authenticated using ((select public.is_team())) with check ((select public.is_team()));
create policy "team deletes items" on public.delegation_items for delete to authenticated using ((select public.is_team()));

create policy "own application or team" on public.delegation_applications for select to authenticated using (user_id = (select auth.uid()) or (select public.is_team()));
create policy "team deletes applications" on public.delegation_applications for delete to authenticated using ((select public.is_team()));
create policy "team only decisions" on public.delegation_decisions for all to authenticated using ((select public.is_team())) with check ((select public.is_team()));
create policy "team reads reviews" on public.delegation_reviews for select to authenticated using ((select public.is_team()));
create policy "team adds own review" on public.delegation_reviews for insert to authenticated with check ((select public.is_team()) and reviewer_id = (select auth.uid()));
create policy "team edits own review" on public.delegation_reviews for update to authenticated
  using ((select public.is_team()) and reviewer_id = (select auth.uid())) with check ((select public.is_team()) and reviewer_id = (select auth.uid()));
create policy "team deletes own review" on public.delegation_reviews for delete to authenticated using ((select public.is_team()) and reviewer_id = (select auth.uid()));

create policy "own membership or team" on public.delegation_members for select to authenticated using (user_id = (select auth.uid()) or (select public.is_team()));
create policy "team adds delegates" on public.delegation_members for insert to authenticated with check ((select public.is_team()));
create policy "team edits delegates" on public.delegation_members for update to authenticated using ((select public.is_team())) with check ((select public.is_team()));
create policy "team removes delegates" on public.delegation_members for delete to authenticated using ((select public.is_team()));

create policy "own ticks or team" on public.delegation_ticks for select to authenticated using (user_id = (select auth.uid()) or (select public.is_team()));
create policy "tick own" on public.delegation_ticks for insert to authenticated with check (user_id = (select auth.uid()) and public.is_delegate(public.dg_item_delegation(item_id)));
create policy "untick own" on public.delegation_ticks for delete to authenticated using (user_id = (select auth.uid()));

create policy "own uploads or team" on public.delegation_uploads for select to authenticated using (user_id = (select auth.uid()) or (select public.is_team()));
create policy "add own upload" on public.delegation_uploads for insert to authenticated
  with check (user_id = (select auth.uid()) and public.dg_own_file(file_path) and split_part(file_path, '/', 1) = public.dg_item_delegation(item_id)::text);
create policy "delete own upload or team" on public.delegation_uploads for delete to authenticated using (user_id = (select auth.uid()) or (select public.is_team()));

create policy "own travel or team" on public.delegation_travel for select to authenticated using (user_id = (select auth.uid()) or (select public.is_team()));
create policy "add own travel" on public.delegation_travel for insert to authenticated with check (user_id = (select auth.uid()) and public.is_delegate(delegation_id));
create policy "edit own travel" on public.delegation_travel for update to authenticated using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()) and public.is_delegate(delegation_id));
create policy "delete own travel or team" on public.delegation_travel for delete to authenticated using (user_id = (select auth.uid()) or (select public.is_team()));

create policy "delegates read sessions" on public.delegation_sessions for select to authenticated using (public.is_delegate(delegation_id));
create policy "team adds sessions" on public.delegation_sessions for insert to authenticated with check ((select public.is_team()));
create policy "team edits sessions" on public.delegation_sessions for update to authenticated using ((select public.is_team())) with check ((select public.is_team()));
create policy "team deletes sessions" on public.delegation_sessions for delete to authenticated using ((select public.is_team()));
create policy "delegates read rota" on public.delegation_shifts for select to authenticated using (public.is_delegate(public.dg_session_delegation(session_id)));

create policy "delegates read reports" on public.delegation_reports for select to authenticated using (public.is_delegate(delegation_id));
create policy "delegates write reports" on public.delegation_reports for insert to authenticated with check (user_id = (select auth.uid()) and public.is_delegate(delegation_id));
create policy "edit own report" on public.delegation_reports for update to authenticated using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()) and public.is_delegate(delegation_id));
create policy "delete own report or team" on public.delegation_reports for delete to authenticated using (user_id = (select auth.uid()) or (select public.is_team()));

-- ---------- private file store ----------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('delegations', 'delegations', false, 20971520,
  array['application/pdf','image/jpeg','image/png','image/webp','application/msword','application/vnd.openxmlformats-officedocument.wordprocessingml.document',
        'application/vnd.ms-powerpoint','application/vnd.openxmlformats-officedocument.presentationml.presentation',
        'application/vnd.ms-excel','application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'])
on conflict (id) do nothing;
drop policy if exists "read delegation files" on storage.objects;
drop policy if exists "add delegation files" on storage.objects;
drop policy if exists "delete delegation files" on storage.objects;
create policy "read delegation files" on storage.objects for select to anon, authenticated using (bucket_id = 'delegations' and public.dg_can_read_file(name));
create policy "add delegation files" on storage.objects for insert to authenticated
  with check (bucket_id = 'delegations' and ((select public.is_team()) or public.dg_own_file(name)));
create policy "delete delegation files" on storage.objects for delete to authenticated
  using (bucket_id = 'delegations' and ((select public.is_team()) or (split_part(name, '/', 2) = 'people' and split_part(name, '/', 3) = (select auth.uid())::text)));


-- ---------- calendar: last day of longer events, and one members-only joining link for all network meetings ----------
alter table public.events add column if not exists ends_on date;
alter table public.events drop constraint if exists events_ends_after_start;
alter table public.events add constraint events_ends_after_start check (ends_on is null or ends_on >= starts_on);
create table if not exists public.meeting_link (
  one boolean primary key default true check (one),
  url text check (url is null or url ~ '^https://'),
  updated_at timestamptz not null default now()
);
alter table public.meeting_link enable row level security;
revoke all on public.meeting_link from public, anon, authenticated;
grant select, insert, update on public.meeting_link to authenticated;
drop policy if exists "members read meeting link" on public.meeting_link;
drop policy if exists "team adds meeting link" on public.meeting_link;
drop policy if exists "team edits meeting link" on public.meeting_link;
create policy "members read meeting link" on public.meeting_link for select to authenticated using ((select public.is_member()));
create policy "team adds meeting link" on public.meeting_link for insert to authenticated with check ((select public.is_team()));
create policy "team edits meeting link" on public.meeting_link for update to authenticated using ((select public.is_team())) with check ((select public.is_team()));


-- ---------- exact age at sign-up (the age group is worked out from it; members from before only have a group) ----------
alter table public.profiles add column if not exists age smallint check (age between 18 and 120);
create or replace function public.show_age(p public.profiles) returns text language sql stable set search_path = '' as $$
  select coalesce((p.age + extract(year from age(now(), p.created_at))::int)::text, p.age_band) $$;
revoke all on function public.show_age(public.profiles) from public, anon, authenticated;
create or replace function public.handle_new_user() returns trigger language plpgsql security definer set search_path = 'public' as $function$
declare m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb); chk text; ok boolean; yrs int; band text;
begin
  if m->>'age' ~ '^\d{1,3}$' then
    yrs := (m->>'age')::int;
    if yrs < 18 then raise exception 'The Island Youth Network is for people aged 18 and over.'; end if;
    if yrs > 120 then raise exception 'Please check your age.'; end if;
    band := case when yrs <= 24 then '18–24' when yrs <= 30 then '25–30' else 'Over 30' end;
  elsif m->>'age_band' in ('18–24', '25–30', 'Over 30') then band := m->>'age_band'; -- a page opened before the question changed
  else raise exception 'The Island Youth Network is for people aged 18 and over.'; end if;
  if coalesce(m->>'from_island', '') not in ('lives', 'from') then
    raise exception 'The Island Youth Network is only for people from island communities.';
  end if;
  chk := public.island_status(m->>'island');
  ok := chk = 'recognised' and new.email_confirmed_at is not null;
  insert into public.profiles (id, name, island, region, age, age_band, interests, join_reason, country, from_island, island_check, status, auto_approved)
  values (new.id,
          coalesce(nullif(m->>'name',''), 'New member'),
          coalesce(nullif(m->>'island',''), 'Unknown'),
          coalesce(nullif(m->>'region',''), 'Other'),
          yrs,
          band,
          coalesce(array(select jsonb_array_elements_text(m->'interests')), '{}'),
          left(nullif(m->>'join_reason',''), 600),
          left(nullif(m->>'country',''), 80),
          m->>'from_island',
          chk,
          case when ok then 'approved' else 'pending' end,
          ok);
  return new;
end $function$;
-- protect_profile keeps age fixed; review_queue, dg_applicants and member_sync show show_age(p) as age_band
do $$
declare r record; d text;
begin
  for r in select * from (values
      ('public.protect_profile()', 'new.age_band := old.age_band;', 'new.age_band := old.age_band; new.age := old.age;'),
      ('public.review_queue()', 'p.region, p.age_band,', 'p.region, public.show_age(p),'),
      ('public.dg_applicants(uuid)', '''age_band'', p.age_band', '''age_band'', public.show_age(p)'),
      ('public.member_sync(text,text,uuid)', '''age_band'', p.age_band', '''age_band'', public.show_age(p)')) v(fn, a, b) loop
    if to_regprocedure(r.fn) is not null then
      d := pg_get_functiondef(r.fn::regprocedure);
      if position(r.b in d) = 0 then execute replace(d, r.a, r.b); end if;
    end if;
  end loop;
end $$;


-- ---------- ages 15 to 17: videos-only accounts with a parent's consent (switched off until opened in admin.html) ----------
-- Videos-only accounts for 15 to 17 year olds, with a parent's consent.
-- They are kept out of public.profiles on purpose: is_member() is then false for them, so chat, names, photos,
-- delegations and the meeting link stay shut. Nobody can ask for an account until settings.is_open is true.
create schema youth;
revoke all on schema youth from public, anon, authenticated;

create table youth.settings (
  one boolean primary key default true check (one),
  is_open boolean not null default false,
  lead_name text, lead_email text, deputy_name text, deputy_email text, statement_url text check (statement_url is null or statement_url ~ '^https://'),
  key_hash text not null, next_try timestamptz not null default now(), last_error text);
-- who may see families' details and approve accounts. Being on the team is not enough.
create table youth.people (user_id uuid primary key references public.profiles(id) on delete cascade);
create table youth.requests (
  id uuid primary key default gen_random_uuid(),
  status text not null default 'new' check (status in ('new','confirmed','approved','active')),
  parent_name text not null, parent_email text not null, parent_phone text, relation text not null check (relation in ('parent','guardian')),
  child_name text not null, child_email text not null, birth_month date not null, island text not null, country text not null,
  consent_version text not null,
  requested_at timestamptz not null default now(), confirmed_at timestamptz, checked_at timestamptz, checked_by uuid references auth.users(id) on delete set null, activated_at timestamptz, adult_mail_at timestamptz,
  parent_token text not null unique default encode(extensions.gen_random_bytes(24), 'hex'),
  invite_token text unique,
  user_id uuid unique references auth.users(id) on delete cascade);
create unique index youth_one_per_child on youth.requests (lower(child_email));
create index youth_checked_by on youth.requests (checked_by);
-- what stays after an account or request ends: dates only, nobody's name or email
create table youth.records (id uuid primary key, requested_at timestamptz, confirmed_at timestamptz, checked_at timestamptz, activated_at timestamptz, closed_at timestamptz not null default now(), consent_version text);
-- emails waiting to go. A row is deleted as soon as it is sent.
create table youth.outbox (id bigint generated always as identity primary key, kind text not null, to_email text not null, data jsonb not null default '{}', created_at timestamptz not null default now(), claimed_at timestamptz);
-- counts requests per day so the form can't be used to send lots of email
create table youth.daily (day date primary key, n int not null default 0);
do $$ declare t text; begin foreach t in array array['settings','people','requests','records','outbox','daily'] loop execute format('alter table youth.%I enable row level security', t); end loop; end $$;

do $$
declare k text := encode(extensions.gen_random_bytes(32), 'hex');
begin
  perform vault.create_secret(k, 'youth_key');
  insert into youth.settings (key_hash, lead_name, lead_email, deputy_name) values (encode(sha256(convert_to(k, 'UTF8')), 'hex'), 'Adam Ó Ceallaigh', 'adam@oilean.ie', 'Catriona McManus');
end $$;
insert into youth.people select p.id from public.profiles p join auth.users u on u.id = p.id where u.email = 'adam@oilean.ie' and p.role = 'team';

create function youth.dispatch(p_mode text default 'run') returns bigint language plpgsql security definer set search_path = '' as $$
begin
  if p_mode <> 'test' and not exists (select 1 from youth.settings s, youth.outbox o where s.next_try <= now() and o.claimed_at is null) then return null; end if;
  return net.http_post(
    url := 'https://dgejhhpormanptclaadm.supabase.co/functions/v1/youth',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-youth-key', (select decrypted_secret from vault.decrypted_secrets where name = 'youth_key')),
    body := jsonb_build_object('action', 'mail', 'mode', p_mode), timeout_milliseconds := 90000);
end $$;
create function youth.mail(p_kind text, p_to text, p_data jsonb) returns void language sql security definer set search_path = '' as $$
  insert into youth.outbox (kind, to_email, data) values (p_kind, p_to, p_data) $$;
-- certainly 15 or more, and certainly still under 18, knowing only the month of birth
create function youth.age_ok(m date) returns boolean language sql stable set search_path = '' as $$
  select m + interval '15 years 1 month' <= (now() at time zone 'Europe/Dublin')::date and m + interval '18 years' > (now() at time zone 'Europe/Dublin')::date $$;
create function youth.is_checker() returns boolean language sql stable security definer set search_path = '' as $$
  select public.is_team() and exists (select 1 from youth.people where user_id = auth.uid()) $$;
create function youth.close(p_id uuid, p_mail text default 'closed') returns void language plpgsql security definer set search_path = '' as $$
declare r youth.requests;
begin
  select * into r from youth.requests where id = p_id for update;
  if r.id is null then return; end if;
  delete from youth.outbox where data->>'id' = r.id::text;
  if p_mail is not null then perform youth.mail(p_mail, r.parent_email, jsonb_build_object('parent', r.parent_name, 'child', r.child_name)); end if;
  delete from youth.requests where id = r.id;
  if r.user_id is not null then delete from auth.users where id = r.user_id; end if;
end $$;
-- however a request ends, keep only its dates
create function youth.keep_record() returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if old.confirmed_at is not null then
    insert into youth.records (id, requested_at, confirmed_at, checked_at, activated_at, consent_version)
    values (old.id, old.requested_at, old.confirmed_at, old.checked_at, old.activated_at, old.consent_version) on conflict do nothing;
  end if;
  return old;
end $$;
create trigger keep_record after delete on youth.requests for each row execute function youth.keep_record();

-- ---------- what the public pages call ----------
create function public.youth_info() returns jsonb language sql stable security definer set search_path = '' as $$
  select case when is_open then jsonb_build_object('open', true, 'lead', lead_name, 'lead_email', lead_email, 'deputy', deputy_name, 'statement', statement_url)
    else '{"open": false}'::jsonb end from youth.settings $$;

create function public.youth_request(p jsonb) returns boolean language plpgsql security definer set search_path = '' as $$
declare pn text := btrim(regexp_replace(coalesce(p->>'parent_name',''), '\s+', ' ', 'g')); pe text := lower(btrim(coalesce(p->>'parent_email',''))); ph text := btrim(coalesce(p->>'parent_phone',''));
  cn text := btrim(coalesce(p->>'child_name','')); ce text := lower(btrim(coalesce(p->>'child_email',''))); isl text := btrim(coalesce(p->>'island','')); co text := btrim(coalesce(p->>'country',''));
  bm date; c int; r youth.requests;
  nm constant text := '^[[:alpha:]][[:alpha:] .''’-]*$'; em constant text := '^[^\s@<>"]+@[^\s@<>"]+\.[^\s@<>"]+$';
begin
  if not (select is_open from youth.settings) then raise exception 'Accounts for 15 to 17 year olds aren''t open yet.'; end if;
  if (p->>'consent') is distinct from 'true' or coalesce(p->>'relation','') not in ('parent','guardian') then raise exception 'Only a parent or guardian can ask for this account, and both boxes need a tick.'; end if;
  if pn !~ nm or cn !~ nm or char_length(pn) > 80 or char_length(cn) > 40 then raise exception 'Please check the names: letters only.'; end if;
  if pe !~ em or ce !~ em or char_length(pe) > 200 or char_length(ce) > 200 then raise exception 'Please check the email addresses.'; end if;
  if pe = ce then raise exception 'The parent and the young person need different email addresses.'; end if;
  if ph !~ '^[+0-9][0-9 ()-]{6,24}$' then raise exception 'Please check the phone number.'; end if;
  if isl = '' or co = '' or char_length(isl) > 80 or char_length(co) > 80 or (isl || co) ~ '[<>]|://' then raise exception 'Please add the island and country.'; end if;
  if coalesce(p->>'birth_month','') !~ '^(19|20)\d\d-(0[1-9]|1[0-2])$' then raise exception 'Please choose the month and year of birth.'; end if;
  bm := ((p->>'birth_month') || '-01')::date;
  if bm + interval '18 years' <= (now() at time zone 'Europe/Dublin')::date then raise exception 'These accounts are only for people under 18. Anyone who is 18 can join the network themselves.'; end if;
  if not youth.age_ok(bm) then raise exception 'These accounts are for ages 15 to 17. If they turn 15 this month, please come back next month.'; end if;
  insert into youth.daily (day, n) values (current_date, 1) on conflict (day) do update set n = youth.daily.n + 1 returning n into c;
  if c > 40 or (select count(*) from youth.requests where parent_email = pe) >= 5 then raise exception 'We''ve had a lot of requests. Please try again tomorrow.'; end if;
  -- say nothing about who already has an account; the answer on screen is always the same
  delete from youth.requests where lower(child_email) = ce and status = 'new' and requested_at < now() - interval '10 minutes';
  insert into youth.requests (parent_name, parent_email, parent_phone, relation, child_name, child_email, birth_month, island, country, consent_version)
  select pn, pe, ph, p->>'relation', cn, ce, bm, isl, co, '2027-01' where not exists (select 1 from auth.users where lower(email) = ce)
  on conflict do nothing returning * into r;
  if r.id is not null then
    perform youth.mail('consent', pe, jsonb_build_object('id', r.id, 'parent', pn, 'child', cn, 'token', r.parent_token));
    perform youth.dispatch();
  end if;
  return true;
end $$;

create function public.youth_parent(p_token text, p_action text) returns jsonb language plpgsql security definer set search_path = '' as $$
declare r youth.requests; s youth.settings;
begin
  select * into r from youth.requests where parent_token = p_token for update;
  if r.id is null then return null; end if;
  select * into s from youth.settings;
  if p_action = 'confirm' and r.status = 'new' then
    update youth.requests set status = 'confirmed', confirmed_at = now() where id = r.id returning * into r;
    perform youth.mail('alert', coalesce(s.lead_email, 'adam@oilean.ie'), jsonb_build_object('id', r.id));
    perform youth.dispatch();
  elsif p_action = 'withdraw' then
    perform youth.close(r.id); perform youth.dispatch();
    return '{"status": "closed"}'::jsonb;
  elsif p_action not in ('view', 'confirm') then raise exception 'Unknown action.'; end if;
  return jsonb_build_object('status', r.status, 'parent', r.parent_name, 'child', r.child_name, 'child_email', r.child_email, 'lead', s.lead_name, 'lead_email', s.lead_email, 'deputy', s.deputy_name);
end $$;

create function public.youth_invite(p_token text) returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('name', child_name, 'email', child_email) from youth.requests
   where invite_token = p_token and status = 'approved' and checked_at > now() - interval '30 days' $$;

create function public.is_youth() returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from youth.requests where user_id = auth.uid() and status = 'active') $$;
create function public.youth_me() returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object('name', r.child_name, 'turned_18', r.birth_month + interval '18 years 1 month' <= current_date, 'lead', s.lead_name, 'lead_email', s.lead_email, 'deputy', s.deputy_name, 'statement', s.statement_url)
    from youth.requests r, youth.settings s where r.user_id = auth.uid() and r.status = 'active' $$;
create function public.youth_leave() returns void language plpgsql security definer set search_path = '' as $$
declare r youth.requests;
begin
  select * into r from youth.requests where user_id = auth.uid();
  if r.id is null then raise exception 'Not signed in.'; end if;
  perform youth.close(r.id, case when r.birth_month + interval '18 years 1 month' <= current_date then null else 'closed' end);
  perform youth.dispatch();
end $$;

-- ---------- what the team calls ----------
create function public.youth_team() returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare s youth.settings; out jsonb;
begin
  if not public.is_team() then raise exception 'Team only.' using errcode = '42501'; end if;
  select * into s from youth.settings;
  out := jsonb_build_object('checker', youth.is_checker(), 'open', s.is_open, 'active', (select count(*) from youth.requests where status = 'active'),
    'waiting', (select count(*) from youth.requests where status = 'confirmed'), 'videos', (select count(*) from public.talks where youth and published),
    'islands', (select count(distinct public.norm_island(island)) from youth.requests where status = 'active'),
    'seen_30d', (select count(*) from youth.requests r join auth.users u on u.id = r.user_id where u.last_sign_in_at > now() - interval '30 days'));
  if youth.is_checker() then
    out := out || jsonb_build_object('settings', jsonb_build_object('lead_name', s.lead_name, 'lead_email', s.lead_email, 'deputy_name', s.deputy_name, 'deputy_email', s.deputy_email, 'statement_url', s.statement_url, 'last_error', s.last_error),
      'requests', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'status', status, 'parent_name', parent_name, 'parent_email', parent_email, 'parent_phone', parent_phone, 'relation', relation, 'child_name', child_name, 'child_email', child_email,
        'birth_month', birth_month, 'island', island, 'country', country, 'island_check', public.island_status(island), 'requested_at', requested_at, 'confirmed_at', confirmed_at, 'checked_at', checked_at, 'activated_at', activated_at) order by requested_at desc) from youth.requests), '[]'));
  end if;
  return out;
end $$;

create function public.youth_review(p_id uuid, p_action text, p_called boolean default false) returns void language plpgsql security definer set search_path = '' as $$
declare r youth.requests;
begin
  if not youth.is_checker() then raise exception 'Only the safeguarding people can do this.' using errcode = '42501'; end if;
  select * into r from youth.requests where id = p_id for update;
  if r.id is null then raise exception 'This request no longer exists.'; end if;
  if p_action = 'approve' then
    if r.status <> 'confirmed' then raise exception 'The parent hasn''t confirmed by email yet.'; end if;
    if p_called is not true then raise exception 'Please speak to the parent first, then tick the box.'; end if;
    -- the phone number was only for that call
    update youth.requests set status = 'approved', checked_at = now(), checked_by = auth.uid(), parent_phone = null, invite_token = encode(extensions.gen_random_bytes(24), 'hex') where id = r.id returning * into r;
    perform youth.mail('invite', r.child_email, jsonb_build_object('id', r.id, 'child', r.child_name, 'token', r.invite_token));
    perform youth.mail('approved', r.parent_email, jsonb_build_object('id', r.id, 'parent', r.parent_name, 'child', r.child_name, 'token', r.parent_token));
  elsif p_action = 'decline' and r.status in ('new', 'confirmed') then perform youth.close(r.id, case when r.status = 'confirmed' then 'declined' end);
  elsif p_action = 'close' then perform youth.close(r.id);
  else raise exception 'Unknown action.'; end if;
  perform youth.dispatch();
end $$;

create function public.youth_settings(p jsonb) returns void language plpgsql security definer set search_path = '' as $$
begin
  if not youth.is_checker() then raise exception 'Only the safeguarding people can do this.' using errcode = '42501'; end if;
  if (p->>'open')::boolean and (coalesce(btrim(p->>'lead_name'), '') = '' or coalesce(btrim(p->>'lead_email'), '') !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' or coalesce(btrim(p->>'deputy_name'), '') = '') then
    raise exception 'Add the safeguarding person, their email and the deputy before opening.'; end if;
  update youth.settings set is_open = coalesce((p->>'open')::boolean, is_open), lead_name = nullif(btrim(p->>'lead_name'), ''), lead_email = nullif(btrim(p->>'lead_email'), ''),
    deputy_name = nullif(btrim(p->>'deputy_name'), ''), deputy_email = nullif(btrim(p->>'deputy_email'), ''), statement_url = nullif(btrim(p->>'statement_url'), '') where one;
end $$;

-- ---------- what the email sender calls (needs the key) ----------
create function public.youth_mail(p_key text, p_action text, p_id bigint default null, p_note text default null) returns jsonb language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  if p_key is null or not exists (select 1 from youth.settings s where s.key_hash = encode(sha256(convert_to(p_key, 'UTF8')), 'hex')) then raise exception 'Not allowed.' using errcode = '42501'; end if;
  if p_action = 'list' then return coalesce((select jsonb_agg(to_jsonb(x)) from (select id, kind, to_email, data from youth.outbox where claimed_at is null order by id limit 20) x), '[]'::jsonb);
  elsif p_action = 'claim' then update youth.outbox set claimed_at = now() where id = p_id and claimed_at is null; -- claimed before sending, so nothing goes twice
  elsif p_action = 'sent' then delete from youth.outbox where id = p_id;
  elsif p_action = 'release' then update youth.outbox set claimed_at = null where id = p_id;
  elsif p_action = 'ok' then update youth.settings set last_error = null, next_try = now() where one;
  elsif p_action = 'failed' then update youth.settings set last_error = left(p_note, 200), next_try = now() + interval '30 minutes' where one;
  else raise exception 'Unknown action.'; end if;
  get diagnostics n = row_count; return to_jsonb(n = 1);
end $$;

-- ---------- every night: 18th birthdays, and deleting what is no longer needed ----------
create function youth.tidy() returns void language plpgsql security definer set search_path = '' as $$
declare r record;
begin
  for r in select * from youth.requests where status = 'active' and adult_mail_at is null and birth_month + interval '18 years 1 month' <= current_date loop
    perform youth.mail('adult', r.child_email, jsonb_build_object('id', r.id, 'child', r.child_name));
    update youth.requests set adult_mail_at = now() where id = r.id;
  end loop;
  for r in select id from youth.requests where adult_mail_at < now() - interval '60 days' loop perform youth.close(r.id, null); end loop;
  for r in select id, status from youth.requests where (status = 'new' and requested_at < now() - interval '14 days') or (status = 'confirmed' and confirmed_at < now() - interval '60 days') or (status = 'approved' and checked_at < now() - interval '30 days') loop
    perform youth.close(r.id, case when r.status = 'new' then null else 'expired' end); end loop;
  delete from youth.daily where day < current_date - 7;
  delete from youth.outbox where created_at < now() - interval '14 days';
  perform youth.dispatch();
end $$;

-- ---------- videos: only the ones the team ticks ----------
alter table public.talks add column youth boolean not null default false;
comment on column public.talks.youth is 'Also shown to 15 to 17 year olds with a videos-only account';
create policy "15 to 17s watch chosen talks" on public.talks for select to authenticated using (published and youth and (select public.is_youth()));

-- ---------- sign-up: an invited 15 to 17 year old gets no member profile ----------
create or replace function public.handle_new_user() returns trigger language plpgsql security definer set search_path = 'public' as $function$
declare m jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb); chk text; ok boolean; yrs int; band text;
begin
  if m ? 'youth_token' then
    update youth.requests set user_id = new.id, status = 'active', activated_at = now(), invite_token = null
     where invite_token = m->>'youth_token' and status = 'approved' and checked_at > now() - interval '30 days' and lower(child_email) = lower(new.email);
    if not found then raise exception 'That invitation has been used or has expired.'; end if;
    return new;
  end if;
  if m->>'age' ~ '^\d{1,3}$' then
    yrs := (m->>'age')::int;
    if yrs < 18 then raise exception 'The Island Youth Network is for people aged 18 and over.'; end if;
    if yrs > 120 then raise exception 'Please check your age.'; end if;
    band := case when yrs <= 24 then '18–24' when yrs <= 30 then '25–30' else 'Over 30' end;
  elsif m->>'age_band' in ('18–24', '25–30', 'Over 30') then band := m->>'age_band'; -- a page opened before the question changed
  else raise exception 'The Island Youth Network is for people aged 18 and over.'; end if;
  if exists (select 1 from youth.requests r where lower(r.child_email) = lower(new.email)) then raise exception 'The Island Youth Network is for people aged 18 and over.'; end if;
  if coalesce(m->>'from_island', '') not in ('lives', 'from') then
    raise exception 'The Island Youth Network is only for people from island communities.';
  end if;
  chk := public.island_status(m->>'island');
  ok := chk = 'recognised' and new.email_confirmed_at is not null;
  insert into public.profiles (id, name, island, region, age, age_band, interests, join_reason, country, from_island, island_check, status, auto_approved)
  values (new.id,
          coalesce(nullif(m->>'name',''), 'New member'),
          coalesce(nullif(m->>'island',''), 'Unknown'),
          coalesce(nullif(m->>'region',''), 'Other'),
          yrs,
          band,
          coalesce(array(select jsonb_array_elements_text(m->'interests')), '{}'),
          left(nullif(m->>'join_reason',''), 600),
          left(nullif(m->>'country',''), 80),
          m->>'from_island',
          chk,
          case when ok then 'approved' else 'pending' end,
          ok);
  return new;
end $function$;

-- ---------- who may call what ----------
revoke all on all functions in schema youth from public, anon, authenticated;
revoke all on function public.youth_info(), public.youth_request(jsonb), public.youth_parent(text, text), public.youth_invite(text), public.is_youth(), public.youth_me(), public.youth_leave(), public.youth_team(), public.youth_review(uuid, text, boolean), public.youth_settings(jsonb), public.youth_mail(text, text, bigint, text) from public, anon, authenticated;
grant execute on function public.youth_info(), public.youth_request(jsonb), public.youth_parent(text, text), public.youth_invite(text) to anon, authenticated;
grant execute on function public.is_youth(), public.youth_me(), public.youth_leave(), public.youth_team(), public.youth_review(uuid, text, boolean), public.youth_settings(jsonb) to authenticated;
grant execute on function public.youth_mail(text, text, bigint, text) to anon;
select cron.schedule('youth-mail', '4-59/5 * * * *', 'select youth.dispatch()');
select cron.schedule('youth-tidy', '20 3 * * *', 'select youth.tidy()');
