# Changelog

All notable changes to Quantabase are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

To update a running Engine, open **Settings > Updates**: it shows
the version you run, the latest on `stable` and what changed in between. An
entry says so when updating needs more than the steps in
[`docs/operations.md`](docs/operations.md#updates).

## Unreleased

**Updating:** Force Rebuild and Deploy. If automatic database updates are on,
the eight new updates (migrations 0102 to 0109) are applied by the deploy;
otherwise apply them on the Database screen.

- **A guide for a person with no training.** `docs/guide.md` is a short
  "Using your Quantabase": find, read, check and change a page, what needs you,
  and one short part each for Costs, the backup light, Layouts, Agents and the
  support login. The app serves it at **Guide** (a quiet link under the menu),
  behind sign-in, and the image now carries the file. A test keeps its words
  and the labels it quotes true to the screens. Words fixed to match the
  screens: shelf, Costs, Settings, Checked. No database update.
- **An Agents screen (migration 0109).** Settings > Agents lists every
  software agent that can reach this Engine: what it may read, when it last
  called and who answers for it, with a one-click **Switch off** (its next call
  is refused at once; **Switch on** gives back the same topics) and an
  **Add an agent** form. No delete, so history stays. Also: the status page's
  "care plan on" no longer reads true on PostgreSQL 16 and later just because
  the database owner is a member of the support role.
- **A support login that reads no content (migration 0108).** The support
  login can now see four more read-only views (tickets, health, version and
  cost) and add a note to a ticket, and still read nothing a person wrote. A
  test lists everything the login can reach and fails if any seeded page
  title, name, topic, file card, note or layout text shows. Runbook:
  `docs/support-access.md`. Update the database to get the views; nothing
  else changes before that.
- **House style note.** On Settings > Layouts, one short note about tone and
  form (600 characters, plain words) that the page writer follows on every
  page. It is kept with the layout history, previewed before it is applied, and
  can be set by the owner's Claude (`admin_layout_apply` with `house_style`). It
  changes only how pages are worded: never who sees what, where facts come from,
  or how they are checked. No database update is needed beyond 0106/0107.
- **Layouts: your own shelves, fields and sections, with no code.** On
  Settings > Layouts the Engine owner can add a shelf, add sections and fields
  to any shelf, change the names people see, hide a field or section from new
  writing, and go back to the shipped layout. Every change shows a preview in
  plain words first; every version is kept and can be restored. Administrators
  who are not the owner can look. The owner's Claude has the same four steps
  (admin_layout_get, _preview, _apply, _restore). The nightly backup keeps your
  layout in one file, engine-layout.json, and a restore brings pages on your own
  shelves back. Migrations 0106 and 0107.
- **Drive files are linked, not copied (plugin 0.7.0).** The ingest plan for
  Drive now asks for a card and no file text, and the `ingest` skill never
  opens a Drive file, so a Drive run is quick and cheap and no file text
  reaches your Engine. Update the plugin to 0.7.0. An older plugin that still
  sends the text keeps working, and the new plugin on an older Engine reads
  the text as before.
- **Drive files can be linked from your pages.** `record_source_item` takes a
  Drive file card (`card`): the file's name, folders, date, owner and editors,
  description, link and Drive id, never its text. The Engine keeps one line,
  and a body sent with a card is ignored. The curator, with no model, matches
  the card to your own organisation, project and deal pages (a folder or the
  file name says its name, or an editor belongs to the organisation), and to a
  meeting page for a recap file. It adds one line to a new `Files` section:
  `- [name](link) · folder · modified day`. A page that matches twice, or not
  at all, gets nothing and the reason shows under "left out". A re-sent card
  replaces its own line; Repair does not stack lines. A page that more people
  can read than can read the file is never written to. Nothing is read from
  Drive. Until migration 0105 is applied, cards wait with the reason "needs
  database update 0105" and are queued again when it is.

- **A backup light, and a restore that was tried.** The Engine owner sees
  whether the nightly page backup worked: a line on Home when it is off,
  failed or is over 48 hours old, a line on Updates ("Run a backup before you
  update."), and a row on Health. Nobody else sees it. A test now restores
  one person from a backup checkout and runs it twice. The manual says plainly
  what a backup holds, what it does not (people, topic grants, review
  decisions, the issue log), and how to leave or move to a new Engine.
- **Home, To do and menu names.** Home answers "what needs me today": the
  search box, what needs you, the week's follow-ups and what changed lately.
  To do lists follow-ups first, shows each look-alike pair once and keeps
  them out of the headline count ("7 things need you. 12 pairs of pages may
  be the same."). In the menu, Ledger is now **Costs** and Staff & settings is
  now **Settings**; the addresses do not change.
- **The budget rule can pause the curator.** On the Ledger, "Then" has a
  third choice, *Pause the curator*. When this month's spend reaches the rule,
  nothing new is read or written (summaries included) until the 1st, or until
  you raise the budget or the percent. Mail and meetings that arrive wait; the
  curator picks them up when it starts again. The Ledger light turns red and
  the Pipeline screen says why. On a database without the update (0104) the
  two old choices work as before and the third says it needs the update.
- **Plain labels come from the templates.** A field and a list view may carry
  a `label` (for people only; names and stored data do not change). The app
  and `get_entity_schema` show it. `next_date` reads "Follow up on",
  `last_contact` "Last contact" and `next_step` "Next step". A grouped list's
  empty group reads "No stage set" and is closed.
- **Projects no longer have Start date and Due date; they have Follow up on.**
  Old values are kept on the page under Details. The projects list view
  `active` is now `by_stage` ("By stage"); `list_entities` with `view:
  "active"` on projects is refused and names the views projects has now. A
  curator reply that still sends `start_date` or `due_date` for a project
  has those two fields left out; the run is not affected. This changes what
  the curator and `get_entity_schema` see on every Engine.

## 1.0.0-rc.14 - 2026-12-02

**Updating:** Force Rebuild and Deploy. No database update in this release.

- **The Quantabase logo.** The sidebar shows the Quantabase mark and
  wordmark (white in dark mode, black in light mode), and every app and
  setup page has a Quantabase browser-tab and home-screen icon.
- **Development happens in this repository.** Pull requests go into the
  `development` branch; releases go from `development` to `main` and then
  `stable`. See [`docs/releasing.md`](docs/releasing.md).
- **A pre-push check for contributors.** `sh scripts/dev/setup-hooks.sh`
  turns on a hook that blocks a push carrying your own private names (from a
  git-ignored list you keep), an `.env` or key file, or a secret. See
  "Contributing, and keeping your data out of the repo" in the README and
  [`CONTRIBUTING.md`](CONTRIBUTING.md).
- **Name and logos.** The code stays MIT licensed; the Quantabase name and
  logos are covered by [`TRADEMARKS.md`](TRADEMARKS.md).

## 1.0.0-rc.13 - 2026-12-01

**Updating:** Force Rebuild and Deploy. If automatic database updates are on,
the four new updates (migrations 0090 to 0093) are applied by the deploy;
otherwise apply them on the Database screen.

- **Source tags decide who reads a page.** Topics now say what a page is
  about, and the curator files freely. Who else can read a page comes only
  from its sources' tags: a page is shared with a topic only when every
  source item carries that tag (or, for a page you wrote by hand, when you
  chose the topic). Automatic filing never shares anything. In a topic you
  see an "only you" badge on pages others cannot read, and **Share via tag**
  tags the sources after listing every page it would share. Each page shows
  how it was shared, and **Remove source** unlinks a wrong source (it asks
  first if that would let more people read the page).
- **Topics that work.** Each page is filed by meaning under up to two
  topics; a new topic needs a few pages first and is checked against your
  existing topics; a dry run shows the plan before anything is filed; items
  that cannot be filed yet retry, and stuck ones show on the Topics screen
  with **Try again**.
- **No duplicate pages across topics.** When you already have a page on the
  same thing in another topic, the curator adds to it if nothing could
  leak; content with different source tags gets its own page; anything
  unclear waits for your yes.
- **Curation fixes:** personal content stays personal unless clearly whole
  business; a private copy of a shared page is not made; deals are no longer
  moved to the wrong organisation; list lines are tidied; "<person> sent the
  <thing>" lines are kept factual.

## 1.0.0-rc.12 - 2026-11-29

**Updating:** Force Rebuild and Deploy. If automatic database updates are on,
the new update (migration 0089) is applied by the deploy; otherwise apply it
on the Database screen.

- **Topics are filed automatically.** The curator files each new item under
  one or two of your topics, makes a new topic only when a theme keeps
  coming back (at most 15), and learns from the topics you keep building and
  from your moves, renames, merges and deletes. A new topic is shared with
  no one. A Topics screen lets you move pages and rename, merge or delete
  topics, and file your existing pages once (cost shown first).
- **Personal stays personal.** A personal recording goes only under your
  private personal topic; small talk inside a business meeting is left out.
- **Private stays private.** A page built from a private email or meeting is
  visible only to you, whatever its topic; a private item never changes a
  page other people can read. Sharing or merging a topic shows its pages
  first and needs a confirm.
- **Cleaner curation:** a meeting that agrees new paid work makes or updates
  a deal for that organisation; meeting recaps update the meeting's page
  instead of making a second one; marketing mail makes no new pages; dated
  lines state the fact, not who emailed whom; meetings keep every attendee,
  so last contact moves from meetings too. When unsure, the curator keeps
  your text or asks you.

## 1.0.0-rc.11 - 2026-11-29

**Updating:** Force Rebuild and Deploy. If automatic database updates are on,
the two new updates (migrations 0086 and 0087) are applied by the deploy;
otherwise apply them on the Database screen. Optional: set `ENGINE_TIME_ZONE`
on the app (for example `America/Chicago`) so follow-up dates use your day.

- **Use the wiki as your CRM.**
  - **Last contact is kept without a model.** Every curated email or meeting
    moves "last contact" forward on the people and organisation pages it
    names, even when nothing is written to the page. It never moves back on
    its own, never counts your own address or domain, and never treats a
    free-mail domain as an organisation. Your own edit of the date wins.
  - **CRM changes get through when the story gets nothing.** A new deal
    stage or value, next step or date is saved as fields only. A new deal
    page from such an item waits for your yes.
  - **List views:** People get "Recent contact" and "Follow up"; Deals get
    "Pipeline" and "By value"; To do gets a Follow up card. Claude's
    `list_entities` can run a view by name and filter by date or number
    ranges ("due this week", "worth at least 10,000").
- **Cleaner pages:** new pages never get empty sections; links name the page
  instead of its key; a new line in a dated list copies the list's style;
  who is away and when is never written.
- `save_page` and `update_page` refuse field values that do not fit their
  kind (date, number, enum).

## 1.0.0-rc.10 - 2026-11-29

**Updating:** Force Rebuild and Deploy. If automatic database updates are on,
the new update (migration 0085) is applied by the deploy; otherwise apply it
on the Database screen.

- **Durable knowledge only.** The curator now also skips what is easy to find
  by searching the one email, meeting or file it came from: who sent what to
  whom, out-of-office replies and who is away, and "step done" notes that do
  not record a lasting decision or rule. The cheap first reader gets the same
  rules, so most of this stops before the writer runs.
- **Pages stay narrative.** The writer keeps a page's structure, headings and
  voice, and works a new fact into the section where it belongs as sentences.
  It no longer adds dated-entry sections or bullet logs, and does not rewrite
  text it is not changing. A check with no model refuses edits that add a
  dated log, rewrite most of a line or too much of the page, blank a prose
  line, or touch an old "Major updates" list. When it leaves nothing to write,
  the item ends as "no change" with the reason kept on the item.
- **No "Major updates" list.** Pages no longer get a dated list at the top.
  An existing list is left as it is; page history keeps every change.

## 1.0.0-rc.9 - 2026-11-28

**Updating:** Force Rebuild and Deploy. If automatic database updates are on,
the new update (migration 0084) is applied by the deploy; otherwise apply it
on the Database screen.

- **A ticket you close stays closed.** Closing a Pipeline ticket used to open
  a fresh copy a few seconds later while its cause was still the latest one.
  Now each ticket belongs to the problem it is about: closing it is final for
  that problem, and only a new one (a new failed run, a newly failed or held
  item, a new month's budget) opens a new ticket. A curator that keeps
  failing keeps one ticket, updated each run. The update closes a copy of the
  curator ticket that the old behaviour made; a copy of another kind stays
  open until you close it once.

## 1.0.0-rc.8 - 2026-11-28

**Updating:** Force Rebuild and Deploy. No database update in this release.

- **The screens say when the curator cannot run.** A run that stopped because
  no model key was saved was recorded as "ok", so every Pipeline card said
  "(ok)" and nothing seemed wrong. Such a run is now recorded as failed. The
  Pipeline, Timer and Health screens show a red banner ("The curator cannot
  run: no model key is saved") with a link to the Model screen, card footers
  say "stopped", and the curator's failed-run ticket is raised.

## 1.0.0-rc.7 - 2026-11-28

**Updating:** Force Rebuild and Deploy. No database update in this release.

- **The Pipeline screen says when the curator is off.** The New mail alert
  card used to say "Running" even when the curator was switched off, so new
  items and page summaries waited with no warning. It now says "Curator: Off"
  with a red "Needs you" badge and a "Turn the curator on" button (the Engine
  owner), and a red banner at the top counts what is waiting. The Health
  screen's Timer row says off too.

## 1.0.0-rc.6 - 2026-11-28

**Updating:** Force Rebuild and Deploy. If automatic database updates are on,
the new update (migration 0083) is applied by the deploy; otherwise apply it
on the Database screen, or turn automatic updates on there.

- **Turn on automatic database updates from the Database screen.** "Set it
  up for me": paste a DigitalOcean token (app read and update) and your
  Supabase database password once. The Engine checks the password, adds the
  `migrate-db` update job to your app (every other setting kept exactly as
  it was), and DigitalOcean encrypts the password and redeploys. Nothing you
  paste is stored. Delete the token afterwards. Or copy the ready-made block
  for your app and paste it into the App Spec yourself.
- **First deploy without crashing.** The Deploy button fills in placeholder
  values; until the three Supabase values are set, the Engine shows an
  "Almost there" page saying exactly what to add, instead of failing.
- **Clearer sign-in messages:** a warning when the Engine's address no longer
  matches its sign-in, a "try a private window" hint on the no-access page,
  and a next step after "already claimed".

## 1.0.0-rc.5 - 2026-11-28

**Updating:** after Force Rebuild and Deploy, apply the pending update
(migration 0082) on the Database screen, or turn on automatic database
updates (below) and let the next deploy apply it.

- **Automatic database updates (optional).** A `migrate-db` job runs before
  each deploy and applies pending database updates; if one fails, the deploy
  stops and the running version stays. Turn it on once: paste the block from
  `.do/migrate-job.yaml` into your app's App Spec (Settings, App Spec, Edit)
  with your Supabase session pooler address in place of the placeholder.
  The address is stored as an encrypted secret on the job only. Without it,
  the Database screen works as before. See `docs/operations.md`.
- **Fireflies:** the help text now points to the right places in Fireflies
  (Settings, MCP & API for the key; Integrations, Webhooks for the webhook),
  and meetings carry their id where the curator looks first.
- **Gmail rule helper:** people you only wrote to can be picked too, and the
  helper checks your Quantabase connector before it reads any mail.
- **One connector, not two:** the docs now give one path for the Claude app
  (your custom connector; the plugin brings the skills).
- **Sign-in tools:** `qbe access close` ends a reopened setup without changing
  settings; `qbe access add-bypass` adds a missing bypass (the curator timer,
  the Fireflies webhook) to an Engine that is already set up.
- **Plugin 0.6.1.**

## 1.0.0-rc.4 - 2026-11-28

**Updating needs two extra steps:** after Force Rebuild and Deploy, open the
Database screen and apply the pending update (migration 0081). Then run the
sign-in setup once more (the Sign-in screen, or `qbe access setup`) so
Fireflies can reach the new webhook address; see `docs/operations.md`,
"After 0081".

- **Fireflies by webhook, inside the Engine.** On the Sources screen,
  "Connect Fireflies": paste your Fireflies API key, then paste the webhook
  address and signing secret the Engine shows into Fireflies (Integrations,
  API, Webhooks). When a meeting is ready, Fireflies tells the Engine and the
  Engine fetches the full transcript with one call. No polling, no Claude
  tokens, and nothing is cut: very long transcripts are stored as linked
  parts. Your rules still decide what is kept. Missed meetings show on the
  account page with "Fetch again"; an optional one-time backfill brings in
  the last 30 or 90 days. Keys are kept in Supabase Vault.
- **Plugin 0.6.0.** The scheduled ingest skips a Fireflies account that is
  connected by webhook, so meetings are not stored twice.

## 1.0.0-rc.3 - 2026-11-28

**Updating needs one extra step:** after Force Rebuild and Deploy, open the
Database screen and apply the pending update (migration 0080).

- **Claude helps you set up Gmail rules.** Each Gmail account on the Sources
  screen has a prompt with a Copy button. Paste it into Claude: the new
  `/qb-engine:suggest-rules` skill reads only who wrote to whom and when
  (never subjects or text) from the last 90 days, asks a few short
  questions, and sends your picks to the Engine. On the account page the
  "Suggested from your mail" card has them ticked; you save the rule there.
  Claude never creates a rule. Update the plugin to 0.5.0 to get the skill.
- **"Subscriptions" is now "Sources"**, and the screen starts with a short
  note: rules decide what is kept (nothing is kept without an include rule)
  and they replace the older source tags.

## 1.0.0-rc.2 - 2026-11-26

**Updating needs one extra step:** after Force Rebuild and Deploy, open the
Database screen and apply the pending update (migration 0079).

- **Long pages are kept whole on import.** `qbe pages import` no longer cuts
  a page over the 200,000-character limit. It splits it into linked parts
  ("<title> (part 2)", ...), each pointing to the next and the previous. The
  dry run says "Split into linked parts, nothing cut".
- **Recurring meetings are no longer dropped on import.** Meetings with the
  same name on different dates used to match each other, so only the first
  was kept. Meetings now match only on their own key (date and title).
  Re-run the import after the update to add the missing ones; pages already
  there are left alone.

## 1.0.0-rc.1 - 2026-11-24

The first public release.

- **The Engine**: one DigitalOcean service, deployed with the README's
  "Deploy to DO" button from `stable`, that reads the sources each person
  chooses (a wiki repository, Google Drive, Fireflies, and items their own
  Claude sends), keeps curated pages per person, and serves them to Claude
  over MCP, filtered by who is asking. Sign-in through Cloudflare Access.
- **Setup in the browser**: claim the Engine with the one-time code from its
  run log, build the database from the Database screen, then add people and
  topics under Staff & settings.
- **The `qb-engine` Claude plugin**: `/qb-engine:ingest` copies new Gmail,
  Drive, Fireflies and Calendar items into your Engine;
  `/qb-engine:schedule-setup` schedules one ingest task per source;
  `/qb-engine:send-session` sends a short note of what a Claude Code session
  found. Install with `/plugin marketplace add imagicrafter/quantabase`, then
  `/plugin install qb-engine@quantabase`.
- **Updates screen**: shows the running version, the latest release and what
  is new, and links to the DigitalOcean app (Actions -> Force Rebuild and
  Deploy) and the Database screen.
- **Nightly backup** of every page to a GitHub repository of your own, and
  restore from it.
