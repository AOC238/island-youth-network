# Island Youth Network

The members app for the Island Youth Network, run by Oileán: talks, courses, opportunities, events and a moderated community for young island leaders.

- `index.html`: the app
- `admin.html`: the content manager (team only)
- `config.js`: the Supabase address and *publishable* key. This key is meant to be public; the database's security rules protect members' data.
- `supabase-setup.sql` and `SETUP.txt`: database setup and the go-live guide

Content (news, talks, events, opportunities, front-page text) lives in the database and is edited through the content manager, so it doesn't need a new upload here.
