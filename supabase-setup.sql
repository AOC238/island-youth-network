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
