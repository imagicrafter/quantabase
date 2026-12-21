# Changelog

All notable changes to Quantabase are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

To update a running Engine, open **Settings > Updates**: it shows
the version you run, the latest on `stable` and what changed in between. An
entry says so when updating needs more than the steps in
[`docs/operations.md`](docs/operations.md#updates).

## 1.1.0-rc.1 - 2026-12-20

Sharing. Your pages are yours: a page is read by someone else only after you say yes to that
page. This release candidate adds the whole story, from the first topic a Member makes to the
administrator's view of who sees what. The pages themselves are not changed.

The story in ten lines:

1. A Member makes topics of their own and shares a topic with a person, after a preview of what
   that person would read. Stop and Leave undo it.
2. A page joins a topic of yours only after your yes, one page or many at once. A new source
   never shares a page by itself: the page waits for your yes.
3. **Find pages for this topic** suggests the pages that fit, with the Engine's cheap model.
4. On a page, one line says who reads it, and you can put it in a topic or take it out.
5. A Personal page and a private page are never shared.
6. Pages shared with you are under **Shared with me**.
7. A Viewer is a person who only reads.
8. Administrators read only what is shared with them. They manage people and can stop any share.
9. **Settings > People** lists people; **Settings > Who sees what** says who reads which topic.
10. The Guide has a Sharing section for people who have never seen the product.

**Updating:** Force Rebuild and Deploy. This release has twelve database updates (migrations 0110
to 0121). When automatic database updates are on, the deploy applies them; otherwise apply them
on **Settings > Database**. The app keeps working before they are applied; each new feature
waits for its own update. What changes on update, and what does not:

- Nothing is shared that was not shared before. Every person reads exactly what they read the
  moment before, and every share you had keeps working.
- Administrators keep what they read: each administrator is given a normal share for every topic
  they read today. From then on those shares can be stopped on **Who sees what**, and a new
  administrator reads nothing until a topic is shared with them.
- Pages that other people already read in a topic of someone's own keep that sharing; new
  sources tagged for such a topic wait for their owner's yes.

After updating: reconnect the Quantabase connector in Claude (Settings > Connectors), because a
Viewer now gets a shorter list of tools. The plugin is unchanged at **0.7.0**; there is nothing
to update there. Read **Sharing** in the Guide.

What changed:

- **Who sees what is light, and fit for many people.** A cell is one word and one small link: "reads"
  with a small Stop, or a small Share. The table is used for up to 6 people and 12 topics; beyond that
  each topic is one line ("Shared with Bea, Dan, +5 more"), and a topic's page and a person's page can
  be searched by name and paged. Agents are not columns: they are a line under the table, and the Agents
  screen shows what each one reads, with Share and Stop. The second yes for a restricted topic is asked
  on the confirm step, with one box naming the person. "Restricted" is a short label, explained once.
  The list for many people is a plain table (topic, how many people, the first three and "open"), with
  a search by topic name. The text of a change waiting for a yes is wrapped, in the normal font, one
  sentence a line, on every confirm page.
- **A Personal topic is never shared.** Sharing one is refused ("A Personal topic is yours alone and
  cannot be shared"), Who sees what shows Personal topics as one short line with no Share, and a share
  already standing on one ends on update (the share log says why). Nobody gains access to anything
  (migration 0121).
- **Fixed: a delete, restore or left-out preview names a page only for someone who can read it.**
  For a page or a source item that is not shared with the administrator, the preview says whose it
  is and that it is not shared with them, with no title. Deleting and restoring work as before
  (migration 0120).
- **A page says who reads it in one line.** On a page, "Who reads this" now says it in
  plain words: "Only you.", "Private page: only you.", "Personal: only you.", "Shared in
  Clients with Bea and Dan.", "In Clients, waiting for your yes." or "In Clients, not shared:
  a source is not in this topic." It has two actions: **Put this page in a topic** (your own
  topics, and team topics the page is already filed in) and **Take this page out of** a topic
  of yours. Taking it out keeps the topic on its sources. Nobody gains access to anything
  (migration 0119).
- **Adding a person tells you what is next.** After Add person, a short numbered list fits
  your sign-in level, and each preview says in one sentence what the person can and cannot do.
- **Plainer words on the sharing screens.** "Share via tag", "grant" and "sensitive" are gone
  from the screens people read, and each of Sharing, Who sees what and Topics says what the
  others are for.
- **Fixed: a page filed under a Personal topic is read by its owner only.** A page
  built from source items stayed readable by the people of its other topics after
  its owner moved it into a Personal topic. Now its share list is empty while it is
  Personal, and it is shared again when it is no longer Personal. The page screen
  says so and offers no Share via tag for it (migration 0118).
- **Find pages for a topic of your own.** On the Sharing screen, a topic you made
  has a **Find pages for this topic** button. The Engine's cheap model reads your
  pages (up to 300, never a private one) and suggests the ones that fit. You see
  the list, all ticked; untick any, then review. The review says in words who will
  read the pages right now ("Only you for now", or "Bea and Dan, who this topic is
  shared with"), and lists pages that cannot be shared and why. One yes shares the
  pages you ticked. The "not shared" list uses the same review. Nothing is filed
  or shared by the search itself. Needs migration `0117`; on an older database the
  button shows "Database update needed". The Costs screen shows the cost as
  **Sorting and finding for members**.
- **A page is shared in a topic of your own only after your yes.** A new source
  tagged for your topic never shares a page by itself, new page or old: the page
  waits ("A source in this topic was added to this page. It is waiting for your
  yes.") in the topic's not-shared list. A page you said yes to stays shared when
  new mail the source rule tagged arrives, and stops being shared at once when
  untagged mail arrives (it waits for your yes again; the topic line counts them).
  To keep a shared page shared when new mail arrives, add a source rule that puts
  that mail in this topic. Pages shared today keep their sharing. For the Engine's
  writer an own topic is a label: a new source for the same page updates that page
  and never makes a twin. Team topics work exactly as before. One change you may
  notice: an automatically filed item that you tag only with a topic of your own
  now updates a team-shared page instead of making a twin, and so stops that page
  being shared with the team (as an untagged item already did).
- **New pages are filed into a member's own topics.** When a Member (or an
  administrator who is not the Engine owner) has topics of their own, the writer
  now looks at each new page once and files it under the topic it belongs in.
  This only organises: nothing is shared by it. A filed page shows in the topic's
  "not shared" list until its owner shares it. Pages made before the update are
  not touched. The writer never shows one person's topics or pages to another,
  and the database keeps only the page owner's own topics whatever the model says.
  Costs shows this work as its own line, "(members)". Nothing to set up.
- **Administrators read only what is shared with them.** On update nothing
  changes: each administrator is given an explicit grant for every topic they
  read today, in the same step, so everyone reads exactly what they read before.
  From then on those grants are ordinary shares: they show on **Settings > Who
  sees what**, and a topic can be taken away from an administrator with Stop.
  A new administrator, or a Member made an administrator, reads nothing new.
  A topic an administrator makes is held by them only; a topic from the config
  is held by the Engine owner. "Sensitive" topics are now shown as Restricted:
  they need a second yes to share.

- **A Viewer reads only.** A third kind of person, shown as Viewer, signs in and reads what is
  shared with them through Claude or the app. The database refuses every write they try. Their
  Claude gets the read tools and report_issue. An administrator changes a person's kind on
  **People** (preview first, then a yes); nothing is deleted when someone becomes a Viewer
  (migration 0110).
- **Shared with me.** The pages other people shared with you have their own place in the Reading
  room, one line per person, with a person and topic filter. It shows exactly what the read tools
  already show you, and nothing more (migration 0111).
- **Topics have an owner, and every share is logged.** A topic can belong to a person. Each time a
  topic is given or taken away, a row says when, who and what; only administrators read it
  (migration 0112).
- **Members make topics of their own.** On **Sharing**, a Member makes a topic, shares it with a
  person after a preview of what that person would read (the list, and the pages they would not
  read and why), stops sharing, and removes it. A person can Leave a topic someone shared with
  them. Nobody but the owner and the people it is shared with reads its name or its pages (migration
  0113).
- **People and Who sees what.** **Settings > People** now lists people only (kind, switched off,
  whether they connected Claude, topics, source rules). **Settings > Who sees what** is one place
  to see who can read which topic, with Stop and Share. A member's own topic shows there as "a topic
  of Ona Owner", never its name or a page count (migration 0114).

## 1.0.0 - 2026-12-20

The first full release. It was tried as `1.0.0-rc.15` on `development`; that
trial build was never put on `stable`, so this entry is the whole change since
`1.0.0-rc.14`.

This release makes the app easier to read, adds your own shelves, links Drive
files instead of copying them, and adds tools to fix what the writer got
wrong. The pages themselves are not changed.

**Updating:** Force Rebuild and Deploy. This release has sixteen database
updates (migrations 0094 to 0109). When automatic database updates are on, the
deploy applies them; otherwise apply them on **Settings > Database**. The app
keeps working before they are applied. These features wait for them:
the "Not checked yet" filter (0102), search inside page text (0103), the budget
pause choice (0104), Drive file links (0105), Layouts and the house style
(0106, 0107), the support views (0108), the Agents screen and last used
(0109), and the repair tools (0094 to 0100) and agent logins (0101). Then update the
plugin to **0.7.0** (Claude: Plugins > Manage marketplaces > Check for
updates), and reconnect the Claude connector once, because tools were added.
If you want software agents to log in (see "Agents" below), run the Cloudflare
step of **Settings > Sign-in** once more, so your Engine gets the new agents
rule. Nobody else needs to.

### Reading room

- **One list per shelf.** A shelf is one list. Click a row and the page opens
  on its own, with a Back link. Pinned pages and recently changed pages are on
  the front page; empty shelves come last.
- **One search that looks inside pages.** The box on Home and in the Reading
  room finds words in the title, other names, the description and the text,
  with title matches first. Before database update 0103 it finds titles only.
  The old "Find a page" screen and the "Recent" list in the menu are gone.
- **Checked, not status.** A page says "Checked 3 Dec 2026.", "Checked 3 Dec
  2026, changed since." or "Not checked yet.". Only a person makes a page
  Checked, with **Mark as checked**. A shelf has a "Not checked yet" filter
  (needs 0102). The edit form no longer has a Status field.
- **Plain words.** Shelf and page everywhere, plain field names, plain dates,
  and "Other names" for aliases. **Details** is a closed block at the bottom of
  a page. Page, edit and save results all carry a Back link.
- **Projects.** Start date and Due date are gone. Projects have Stage, Next
  step and Follow up on. Old dates stay on the page under Details. The
  projects list "active" is now "By stage". This also changes what the writer
  is shown for projects on every Engine.
- **Labels come from the templates.** A field or list can carry a plain label
  (Follow up on, Last contact, Next step). Nothing stored changes.
- **Claude can open any page search returns.** Opening a page by its id or
  title now works for curated pages, not only for source documents.

### Home, To do and the menu

- **Home** answers "what needs me today": the search box, what needs you, the
  week's follow-ups and what changed lately.
- **To do** lists follow-ups first. A look-alike pair is shown once and is not
  counted in the headline ("7 things need you. 12 pairs of pages may be the
  same.").
- **In the menu,** Ledger is now **Costs** and Staff & settings is now
  **Settings**. The addresses are the same.

### Your own shelves

- **Layouts** (Settings > Layouts, needs 0106 and 0107). The Engine owner can
  add a shelf, add sections and fields to any shelf, change the names people
  see, hide a field or section from new writing, and go back to the shipped
  layout. Every change shows a preview in plain words first, every version is
  kept and can be restored, and administrators who are not the owner can look.
  The owner's Claude has the same steps. The nightly backup keeps your layout
  in one file, and a restore brings back pages on your own shelves.
- **House style.** One short note about tone and form (600 characters) that the
  writer follows on every page. It changes only how pages are worded, never who
  sees what.

### Drive files as links

- **Plugin 0.7.0 sends where a Drive file is, not what it says.** The `ingest`
  skill never opens a Drive file, so a Drive run is quick and cheap and no file
  text reaches your Engine. An older plugin keeps working.
- **Pages link the files.** The Engine matches a file to your organisation,
  project, deal and meeting pages without a model and adds one line to a
  **Files** section: name, folder and the day it changed. A page that more
  people can read than can read the file is never written to. A file that
  matches no page, or two, is left unlinked, and the reason shows under "left
  out". Until 0105 is applied, files wait and are linked later.

### Running it safely

- **A budget that can pause the writer.** On Costs, "Then" has a third choice,
  **Pause the curator**. When the month's spend reaches your rule, nothing new
  is read or written until the 1st, or until you raise the budget. Mail and
  meetings that arrive wait. The light turns red and the Pipeline screen says
  why. Before 0104 the two old choices work as before.
- **A backup light, and a restore that was tried.** The owner sees on Home when
  the nightly page backup is off, has failed or is over 48 hours old, and on
  the Updates screen before updating. A test restores one person from a backup.
  The manual now says what a backup holds and what it does not, and how to
  leave or move to a new Engine.
- **An Agents screen** (Settings > Agents, needs 0109). Every software agent
  that can reach your Engine: what it may read, when it last called, who
  answers for it, and a **Switch off** that stops it at once. Agents can only
  read. They log in with a Cloudflare service token (see Updating).
- **A support login for a helper** (needs 0108). A helper can see tickets,
  health, version and cost, and add a note to a ticket. The four new views hold
  ids, codes, counts and times only: no page title, name, topic, file name or
  note, and a test fails if one shows. The older support inbox still shows
  error messages, with addresses and link details removed. Runbook:
  `docs/support-access.md`.
- **Updates shows the running version's commit,** and says to reconnect the
  connector after an update that adds tools.

### Fixing what the writer got wrong

- **Settings > Repair** (and an admin-only Repair button on each page): add a
  page rule (for example "never make a page for bulk mail"), rebuild one item, fetch a
  meeting again, delete or restore a page, and see why something was left out.
  Every change shows a preview first and needs a confirm code. The owner's
  Claude has the same tools.
- **The writer follows your rules.** Each rebuild asks what was wrong, and can
  keep the answer as a rule for one shelf or all pages (up to 25). The first
  change under a new rule waits for your yes, once. A rebuild replaces what the
  item wrote; it no longer stacks a second copy on the page.

### Meetings

- **Every Fireflies meeting gets a page, in one fixed shape:** summary,
  overview, notes, topics, action items, keywords, attendees, transcript and
  source, keyed by the meeting, so a recap mail finds it and does not make a
  second page.

### A guide for new users

- **Guide** (a quiet link under the menu) opens `docs/guide.md`: find, read,
  check and change a page, what needs you, and one short part each for Costs,
  the backup light, Layouts, Agents and the support login.
- **Command line:** the command is now `python -m qbe` (`python -m kbe` still
  works and says it was renamed).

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
