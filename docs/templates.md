# Entity templates

Every rule about kinds of pages lives in YAML, in
`engine/templates/entities/`. The curator prompt, the app and the page tools
read these files; no drawer id, key rule, signal or link rule is written in
code. `base.yaml` holds the eight drawers every Quantabase has; each other
file is a business template that adds drawers. An Engine uses base plus the
templates chosen on **Settings > Template**; when two define the same drawer,
the first one wins.

In the app these are called shelves. The YAML, the tools and the database keep
the word `drawer`, so this page uses it for the schema.

## File

```yaml
name: consulting                 # must match the file name
label: Consulting
description: Consultants, agencies and partners. Adds Deals and Offers.
drawers:
  - id: deals                    # lower case, letters, digits, dashes
    label: Deals
    icon: dollar                 # an icon name from engine/src/app/icons.ts; unknown means a folder
    key_rule:
      kind: slug                 # email | domain | slug | source_id
      text: "deal: followed by the organisation domain and a short name."
      # sources: [fireflies]     # source_id only: sources whose items carry this key
      anchor:                    # slug only, optional: what a page belongs to
        field: organisation      # consensus compares pages by this field, not by the slug
        single_open: { field: stage, closed: [won, lost] }   # one open page per anchor: update it, never duplicate
    fields:
      - { name: stage, kind: enum, values: [lead, won, lost], label: Stage }   # text|date|number|enum|key|email|url
      - { name: value, kind: number }
      - { name: next_date, kind: date, label: Follow up on }   # label: what a person sees (1-40 characters), optional
    sections: [Summary, Need, Proposal, Timeline, Files, Notes]
    signals:                     # when the curator should make a page here ("make one when")
      - A request for a price, a proposal or a scope of work
    update_rules:
      auto: [stage, value]       # fields the curator may set on its own
      needs_yes: []              # fields whose change waits for the owner's yes
    default_topic: null          # optional
    curator:                     # optional
      new_page: auto             # auto (default) | needs_yes
      links_to: [organisations, people, projects]   # drawers this page links to ("related")
      required_when:             # case-insensitive regular expressions on the item's text
        - '\$\s?\d'
        - '\b(budget|price|quote|proposal|sow)\b'
      required_with:             # a page here is due with a page in these drawers whose text matches
        drawers: [decisions]
        when: ['\bretainers?\b', '\bproposals?\b']
      same_subject_days: 30      # a near page within this many days is shown to the writer once more
      notes:                     # extra one-line rules shown to the curator for this drawer
        - A project page does not replace the deal page; make both when both apply
    list_views:
      - { name: pipeline, label: Pipeline, filter: stage, sort: value, desc: true }   # label: the tab's name, optional
```

## Labels

A field and a list view may carry a `label` (1 to 40 characters). It is for
people only: the app shows it as a column heading, a row name on a page, a
form label and a tab name, and `get_entity_schema` returns it. Names,
view names and stored data never change. Without a `label` the name is shown
in plain words (`next_step` is "Next step"). The shipped templates name
`next_date` "Follow up on", `last_contact` "Last contact" and `next_step`
"Next step" everywhere.

The base drawers: **projects** have the fields `organisation`, `status`
(shown as "Stage"), `next_step` and `next_date` ("Follow up on", set by the
curator), and one list view, `by_stage`. They used to have `start_date`,
`due_date` and a view `active`; a page made before that keeps its two
dates, which show under Details on the page, and `list_entities` with the
view `active` on projects is refused with the names the drawer has now.

## List views

`list_views` name ready-made lists of a drawer. Each has a `name`, an
optional `sort` field (with `desc`) and an optional `filter` field. They run
in two places:

- **The app.** A shelf screen shows them as tabs after "All pages" (the
  name in plain words: `follow_up` is "Follow up"). They list the person's
  own pages, like the shelf list, up to 500. The database returns at most
  2000 pages per list; a due list (Follow up) and the To do card ask only
  for pages that hold the date, oldest first, so the most overdue are never
  the ones cut. When the cap is hit the list says so.
- **Claude.** `list_entities` takes `view: "<name>"`.

The rules, the same in both:

- Sorting by a field puts pages without a value last, in either direction.
  Date and number fields are parsed first: a date counts only as
  `YYYY-MM-DD` (or a timestamp starting with one, with a real time after the `T`), and a number written as
  text (`"12000"`, `"$12,000"`) sorts as a number. A value that does not
  parse (`12/05/2026`, `Dec 5`) is shown as it is, sorts last and is never
  due or overdue.
- "Today" is the Engine owner's time zone, `ENGINE_TIME_ZONE` (UTC when
  unset or not a real zone; see [configuration.md](configuration.md)). The
  Health screen shows it, and flags a value that is not a real zone.
- A view with a `filter` field groups by it: an enum in its value order,
  other values next, pages with no value after them, and the values that
  close a page (`key_rule.anchor.single_open.closed`, such as `won` and
  `lost` on deals) at the end, collapsed in the app. The group with no value
  is also collapsed in the app, and is named "No <field label> set" ("No
  stage set").
- A view with no `filter` that sorts a date field oldest first (base
  `people.follow_up`) is a due list: only pages with that date are listed,
  and a date before today is flagged overdue.
- A view sorting a date oldest first also flags overdue dates inside its
  groups (deals `pipeline`), except in closed groups.

The app's **To do** page also has a **Follow up** card: the person's pages
in drawers with a `next_date` date field whose `next_date` is within the
next 7 days or has passed (closed deals left out), soonest first, top 10.

`list_entities` also takes range filters on date and number fields:
`{"next_date": {"lte": "today+7"}}`, `{"value": {"gte": 10000}}`. A range has
`lt`, `lte`, `gt`, `gte` and `exists` (true or false); dates are
`YYYY-MM-DD`, or `today`, `today+N`, `today-N`. A date range compares
dates, never text, so a value that is not a real date never matches. Exact
filters (`{"stage": "proposal"}`) work as before.

`save_page` and `update_page` refuse a declared header field that does not
fit its kind (a date not `YYYY-MM-DD`, a number that is not a number, an
enum value not in its list), with the same check as the app's properties
form, except that a date may also be a timestamp starting with
`YYYY-MM-DD` (a meeting's date). Only values that differ from what the page
already stores are checked, so re-sending a page with an odd stored value
(an imported timestamp, an empty value, two lines) is not refused. Fields a
drawer does not declare are kept as they are.

`list_entities` reads at most 2000 pages (the pages you may see, as before)
and says `rows_truncated: true` when more matched. A due view, or a range
filter on a date field, asks only for pages holding that date, and the cap
keeps the end the query wants: oldest first for a due view or a range with
an upper bound (`lt`, `lte`), newest first for a range with only a lower
bound (`gt`, `gte`). Known edge: when two people hold pages on one key and
only one page has that date, the entity's fields come from that page alone. A number range reads
numbers written as text (`"$12,000"` is at least 10000); hex such as
`0x10` and exponents are not numbers.

## Keys

| `key_rule.kind` | Key |
|---|---|
| `email` | the person's email, lower case |
| `domain` | the organisation's web domain, without `www.` |
| `slug` | `<prefix>:<short-name>`; the prefix is read from the start of `text` |
| `source_id` | `<prefix>:<the item's id at its source>`, for items from `key_rule.sources` (or with `metadata.<prefix>_id`) |

A slug is a free name, so two curator runs rarely name the same deal the
same way. `key_rule.anchor` names the field that says what the page belongs
to (a deal's `organisation`). Consensus runs then compare these pages by
drawer and anchor value, and the key comes from the winning run. With
`single_open`, a new page whose organisation already has an open page on the
shortlist (stage not in `closed`) becomes an update of that page.

## What the curator does with it

- Each drawer becomes one line of the prompt: key, sections, fields,
  `link to`, `make one when` (signals) and `also` (notes). Links name only
  drawers the Engine uses.
- **`required_when`** is a hint. When a pattern matches the item's text,
  the prompt says the item may concern that drawer ("create or update one
  only if the item really is about one"). It is never a failure: the reply
  is applied as it is (since migration 0069).
Every check below follows one rule: deterministic code never deletes or
moves good content when it is unsure. When in doubt the text is kept as
written, no merge is made, or the change waits for the owner's yes.

- **`required_with`** is a check, with one retry. When the writer's reply
  makes or updates a page in one of `drawers` whose text matches one of
  `when`, or one of `owner_when` in a sentence on the owner's side, for one
  organisation that has a page (linked from that page, else the only one
  the item's addresses name), and the reply makes or updates no page in
  this drawer, the writer is asked once more. A sentence is on the owner's
  side when it says "we", "our", "us", a lone "I" (never "i.e." or "Phase
  I"), or the owner's or an account user's full or first name; when it
  offers, proposes, quotes, accepts or agrees the price; or when the item
  came from the owner or an account user. A client's own prices are no
  deal. There is no ask when that organisation's won deals already hold
  every phase number the text names, or, with no phase number, when the
  text renews, extends or continues a won deal whose title words it names.
  The second reply is kept only when it passes the check, adds the deal and
  keeps every page the first reply touched (matched one to one: a page
  renamed in the same drawer with at least three quarters of its title
  words counts as kept, and no drawer may end with fewer new pages); else
  the first stands.
  `consulting.yaml` uses it for deals (`engine/src/curator/deals.ts`,
  `retry.ts`).
- **A new deal names its organisation** (`curator/deal-links.ts`). A new
  page in a pipeline drawer (`stage` and `value` fields) whose key has an
  anchor field (deals: `organisation`) gets that field from the reply, else
  the organisation it links, else the only one the item's addresses name (a
  known domain counts), and a title "<Organisation>: <short description>".
  This runs before the open-deal check, so a new deal for an organisation
  with an open deal updates that deal. A deal with no organisation page, or
  with two the item names and none linked, waits for the owner's yes.
- **`same_subject_days`** (base: decisions, 30). No code merges two
  decisions: whether they are one is a judgement. When the reply makes a
  new page in this drawer and an existing page of the drawer shares at
  least two title words with it (small words and the organisation's and
  project's own names left out), names the same project or organisation and
  is dated at most this many days from the item, that page is added to the
  writer's shortlist and the writer is asked once more, with a note to
  update it if it is the same decision (`curator/decisions.ts`, `retry.ts`).
- **One meeting, one page.** A meeting tool's recap is mail from an
  address that sends only recaps (Fireflies, Zoom, Teams, Google Meet,
  Otter, Granola, Grain, Avoma, Fellow, Supernormal, Webex, Read and the
  like), or mail from a meeting tool's domain with a recap subject (Google
  and Microsoft count only by their recap-only addresses) ("Your
  meeting recap - <title>"). A tool's newsletter (news@ the tool) or a
  "Recap:" subject from anyone else is not one. For a recap, a new meeting
  page is filed on the existing meeting page with the same title and a
  date within one day that shares an organisation, project or attendee
  with the item (exact date first, then closest); with nothing shared,
  only on the one same-title page of the exact date, unless both name
  organisations and none match. A tie makes no merge (`curator/meetings.ts`).
- **Bulk mail makes no new page.** A Gmail item that Gmail filed under
  Promotions, or whose own text (quoted mail left out) has an unsubscribe
  or opt-out line and came from a no-reply, newsletter or marketing sender,
  makes no new page; info@, hello@, team@ or billing@ alone are not
  marketing. An update to an existing page still goes through the
  durability rules, and a Promotions mail from an organisation with a page
  may still open a deal. (The Engine keeps a message's label ids, not its
  List-Unsubscribe header: `curator/bulk.ts`.)
- **Dated lines state the fact** (`curator/activity.ts`). A new dated line
  that opens "<Person> emailed, forwarded, cc'd, sent or shared <Person>"
  loses that clause when what follows (after a colon, a dash, "that" or the
  first sentence) stands alone with its own subject. Only a pure activity
  line ("Ann emailed Pat the link.") with no number, $, date or deal word
  (signed, paid, proposal, contract, offer, invoice) is left out. Any other
  line ("Acme sent the signed contract", "Acme shared that it will not
  renew") is kept exactly as written.
- **Sections stand alone** (`curator/opening.ts`). A first sentence that
  opens "They ..." or "This/These + verb" with no number, $ or date in it,
  on a page that is not a person or organisation page, is left out. Sentences are never
  split at an abbreviation (Co., Inc., Dr., e.g. and the like).
- **Narrative pages.** Pages read like an encyclopedia article: prose in
  sections, not a changelog. The writer keeps a page's structure, headings,
  voice and prose; weaves a new fact into the section where it belongs as
  full sentences (dates inside the sentence where they matter, "In November
  2026 the team linked ..."), editing the paragraph rather than appending;
  never adds a dated-entry section, changelog or bullet log; and never
  rewrites, shortens or reorders text it is not changing. A check with no
  model (`engine/src/curator/narrative.ts`) then leaves out, alone and with
  the reason, any patch that: adds a section with a date in its heading;
  adds a section, or appends to a prose section, as dated entries (most
  lines start `YYYY-MM-DD`); rewrites an existing line (keeps less than 60%
  of its words, in order; lines of 10 words or fewer may be replaced whole;
  a correction is allowed when it keeps the line's first three words, its
  first three content words and at least 30% of its content words in
  order, stopwords such as "the", "and", "on" never counting); blanks a
  prose line of more than five words; edits or adds to the Engine's updates
  list ("Major updates" included, also when the patch names a section the
  page lacks and the line is found elsewhere); or takes one item's rewrites
  past 20% of the page's words (at least 25 words). A real
  date in a heading is an ISO year-month(-day), m/d with a year, or a month
  name with a year ("24/7 Support" and "Windows 10/11" are not dates). When
  only content judgements (a dated heading, dated entries, the Engine's own
  list) leave nothing of a reply, the item ends as `no_change` with the
  reasons, never as a failure or a retry; the item keeps the reason
  (`source_items.curator_error`, migration 0085; failure lists and the
  `items_failed` ticket read only `failed` items), and the run counts it as
  `narrative_dropped` and keeps the latest reason in
  `last_narrative_reason`. A refused rewrite, blank or budget overrun still
  refuses the reply as before (it is often a real correction). Only a line in the page's own
  dated list (Key Interactions, Timeline) must start with its date, also
  after a patch for a missing section is moved there.
- **Page shape** (`curator.page_shape`). A new page's title is at most
  `title_max` characters. With an `updates_heading`, every page the curator
  changes also gets one dated line at the top under it, newest first, at
  most `updates_max` lines; the model writes the line (`update_line`) and
  the Engine dates and places it. `updates_heading: ""` (the default in
  `base.yaml`) turns only that list off: the model is not asked for an
  `update_line`, and the title and events rules below still apply. A
  "Major updates" section a page already has is left as it is (never
  deleted, never a patch target); the page's history still records every
  change. A page's own sections (Key Interactions, Timeline) are kept.
  Dated events go in the first of `events_sections` (default `[Key
  Interactions, Timeline]`) the page has: a patch to a section the page
  lacks, or a new "Timeline"-like section, goes there instead. A page with
  none of them may get a section the drawer's template names; any other
  unknown section is refused (that patch only, not the item).
- **Update first, never the owner** (round 4). A proposed page that is an
  existing page under another name (the same name or alias, a title sharing
  almost every word and the same numbers, or another drawer's page that
  already has the name as an alias) becomes a patch to that page. No person
  page is made for the Engine's owner or any account user (read from
  `workspace.principals`, migration 0070). With triage on, the triage model
  also fact-checks the writer's new sentences against the source and cuts
  the ones it does not support (listed in the item's "left out" lines).
- **One writer** (the default since migration 0069). With consensus off, a
  cheap triage model reads the item and a compact page index first; an item
  with nothing durable stops there as "no change". Otherwise one writer
  (`curator_settings.writer_model`) reads only the pages triage named (and
  pages the item's addresses match), up to 20 other page titles, and the
  item whole when short or as triage's excerpts and summary when long. See
  `engine/src/curator/writer.ts` and docs/operations.md.
- **Consensus.** With `curator_settings.consensus` on (off by default since 0069), each
  item is curated twice and, when the decisions differ, once more with
  `curator_settings.tiebreak_model`; see `engine/src/curator/consensus.ts`.
  Runs are compared on decisions only (which page, create or update, field
  values), never wording or order; page keys ignore case, and a field only
  one run set is not a disagreement.
  The `required_when` check runs on the merged result.
- **`update_rules.needs_yes`** and **`curator.new_page: needs_yes`** opt a
  drawer in to more caution; the shipped templates use neither.

## Curator quality (migration 0067)

The curator works to the same bar as a careful person filing a wiki by hand.
All of it is set in YAML; `base.yaml` holds the defaults.

```yaml
# template level (first template that sets a value wins, base first)
curator:
  durability: ["Durable: still relevant six months from now", ...]
  skip: ["Out-of-office and auto-replies; who is away or available", ...]
  match_threshold: 0.9        # name/embedding score that files a new page on an existing one
  duplicate_threshold: 0.92   # summary similarity for the nightly "Possible duplicates" list
  index_tokens: 1500          # budget of the page index shown to the curator
  low_agreement: 0.5          # primary runs agreeing on less than this share go to the strong model
  page_shape:                 # title length, events sections, optional updates list
    updates_heading: ""       # "" = no dated list at the top (default); e.g. "Major updates" turns it on
    updates_max: 5
    title_max: 60
    events_sections: [Key Interactions, Timeline]   # where dated events go
drawers:
  - id: people
    key_rule:
      kind: email
      identities: emails      # email/domain keys only: field holding the other addresses
      fallback: person        # email/domain keys only: person:<name> when no address is known
    curator:
      judgement: high         # a new page here is decided by the strong model
      durability: [...]       # replaces the template-wide rule for this drawer
      match_threshold: 0.85
```

- **Durability.** The bar: keep only durable knowledge that cannot be
  inferred from the codebase or source system and cannot easily be found by
  searching the one email, meeting or file it came from. Decisions and their
  reasons, lasting rules and lasting facts (prices, results, agreements)
  count. Activity logs (who sent, forwarded, shared or emailed what to whom),
  out-of-office and auto-replies, availability, scheduling and announcements
  of a step done (unless they record a lasting decision or rule) do not.
  The same `durability` and `skip` lists go to the triage model and the
  writer (`durabilityBlock`), so most junk stops at triage. An item with
  nothing that passes is answered with no changes and recorded as
  `no_change` (counted, never failed), with the model's reason. Who is
  away, on holiday or out of office, and when, is skipped even when it is
  said in a meeting; only a lasting decision it led to is kept.
- **CRM fields.** The durability rules are for the page text (patches and
  new page sections). Fields follow `update_rules`: an update with only
  `fields` is a valid answer. Triage also answers `crm` (with
  `crm_reason`): true when the item states a CRM change (a deal stage or
  value, a next step or date, a role or organisation, a new client or
  prospect). With `durable: false` and `crm: true` the writer runs in a
  fields-only mode (`engine/src/curator/crm.ts`): it may set fields on
  pages in the drawers with a `last_contact` field, and propose a page only
  in a drawer with both `stage` and `value` (a pipeline such as `deals`).
  Such a page is never made on its own: it waits in the review queue for
  the owner's yes, and only when its `organisation` already has a page (a
  price in a promotion is not a deal). The `required_when` hint is not
  shown in this mode. Every patch, link, `update_line` and other new page is
  left out, whatever the model answered, also after a create became an
  update of an existing page. `update_rules.needs_yes` still holds. The
  normal durable path is unchanged: a meeting that agrees a new retainer
  still makes its deal page as before. Runs count these as
  `crm_fields_only`.
- **Last contact** (migration 0086, `engine/src/curator/contacts.ts`). After
  every item that ends applied, queued, mixed or `no_change`, the curator
  calls `curator_contact_touch` with the drawers that have a `last_contact`
  date field and an identities list (`people`, `organisations`). The
  database reads the item's addresses (Gmail `from`/`to`/`cc`, Fireflies
  `participants`, as stored by the source rules) and their domains. It
  leaves out the item owner's and the Engine owner's address, the mailbox
  the item came from (`metadata.account`), and the domains of those
  addresses (your own organisation is never your contact). Free-mail
  domains (`_src_free_mail`, migration 0080; the same list as
  `FREE_MAIL_DOMAINS` in `engine/src/sources/mail-contacts.ts`, kept equal
  by a test) are never an organisation, and the curator never adds one as
  an organisation's identity. Anyone else counts, a partner with a reader
  account included. It sets `fields.last_contact` to the item's date on the
  owner's pages in exactly the item's topics whose key or identities match,
  only when that is later than the date already there (a date more than a
  day ahead is ignored). A private item therefore only reaches private
  pages, like any curator write. Exact topic equality means a contact is
  sometimes missed (the person's page is filed under other topics than the
  item), never written where it should not be. Only the field changes: no
  body change, no `updated_at`, no summary queued and no page history row
  (a snapshot per mail would bury real edits; the next save snapshots the
  date). Runs count pages touched as `contacts_touched`.
- **Content hash and last contact.** The page content hash leaves
  `last_contact` out (`_page_hash`, 0086), so a touch never makes a page
  "changed since it was read": the app editor, a history restore, a
  duplicates merge, an MCP save with `expected_hash` and a queued review
  all still go through. A curator save keeps the later of the stored and
  the incoming `last_contact` (a model never moves it back), and so does a
  history restore; a merge reads both pages as they are when it merges. A
  person's own edit in the app or over MCP wins: an earlier date, or
  clearing the field, sticks. A stored date more than a day ahead is never
  kept, and the curator leaves out a model's `last_contact` more than a day
  ahead, so a typo can always be fixed. 0086 gives pages saved before it
  the new hash once (no history row, `updated_at` and the summary
  untouched), so their next save is not an extra version.
- **New pages and lists.** A new page never gets an empty section (blank,
  a dash or a placeholder such as "TBD"): the check and the save both
  leave it out, and the writer is told to write each section as
  self-contained prose ("None." and "Unknown" are kept as written; only a
  blank, dashes or a TBD/TBC/TODO placeholder is empty). A link written in
  text as a key (`[[meeting:...]]`, `[[ann@example.com]]`) is rewritten to
  the page's title (`[[Weekly sync]]`, an anchor kept: `[[Acme#Notes]]`) when the key is a page the owner has
  in the item's topics (the shortlist, the index, the reply's new pages, or
  one lookup of the rest); any other link, and all text around it, is left
  exactly as written. A new line in a dated list takes the form of the lines
  already there: when every dated line shares a bold-date form (`-
  **2026-10-01 (Weekly sync):** ...` or `- **2026-10-01:** ...`), the new
  line's date is bolded the same way. A "(label)" is added only when the
  label is exactly a known title (the item's, a page's); a date range is
  left as written. The writer is shown the list's last two lines as the
  form to copy.
- **Page index.** Before deciding, the curator reads one line per page the
  owner has in the item's topic (key, drawer, title, aliases and known
  addresses, description), ranked by key, words and embedding
  (`curator_page_index`), cut to `index_tokens`. Key matches always stay.
- **Model routing.** New pages in, and updates to pages in, `judgement: high`
  drawers, items whose consensus runs were uncertain, and items whose two
  primary runs agreed on less than `low_agreement` of their decisions go to
  `curator_settings.strong_model` (docs/operations.md). Routine drawers stay
  on the primary model. Each item logs why it was, or was not, escalated.
- **Sections.** The prompt lists each shortlist page's own headings
  (imported pages rarely use the template's). A patch to a section the page
  lacks becomes a new section after the template's nearest earlier section
  the page has, else after its last section. A patch, field, link or page
  that still does not fit is left out alone, with the reason on the item
  result; the rest of the reply is applied. A new page key written loosely
  (capitals, spaces, `www.`) is normalised, or filed on the page that already
  has that name, alias or address, before it is refused.
- **Duplicates**, in layers: (a) the key; (b) identities: a person page's
  `fields.emails`, an organisation's `fields.domains`, matched like the key;
  the curator may add one when the item names the page's name and, for an
  address, its organisation, and never merges; (c) before a page without a
  strong key (a slug, or a `fallback` key) is made, a page in the same drawer
  with the same normalised title or alias, or an embedding score at least
  `match_threshold`, gets the update instead and the new name as an alias
  (the score is logged); (d) the nightly look-alike list, merged only by the
  owner (`/app/duplicates`; the merged page keeps both histories, the old key
  leads to the kept page); (e) `qbe pages import` uses the same matching and
  reports a match instead of making a page.
- **A/B harness.** `scripts/eval/curator_ab.ts` runs the curator on a folder
  of items against a page snapshot and writes the proposed changes as
  Markdown, optionally paired blind with `/update-docs wiki` output.
  `--writer-model`, `--triage on|off` and `--triage-model` run the default
  one-writer pipeline; `--consensus`, `--tiebreak-model`, `--strong-model`
  and `--max-tokens` run the consensus one. `OUT/stats.json` has each
  item's outcome, consensus label, agreement, routing, tokens and USD per
  model, and the run's agree rate, USD and USD per item.

A template that does not parse stops the service at start with the file
name and the reason. `engine/tests/entities/templates.test.ts` checks every
shipped file: list views name real fields, icons exist, `links_to` names real
drawers.

## Topics (migration 0089)

Templates decide drawers, not topics. Which topics a page is filed under is
decided per item by the curator's cheap model from the owner's topic list,
with the database's safety rules, and corrected by the owner on the Topics
screen. [manual.md, 4.5](manual.md#45-topics-how-pages-are-filed) has the
rules: how topics are chosen, what keeps them safe and how the curator
learns from the owner.

## The owner's layout (overlay)

The shipped templates are the defaults for every Engine. On top of them the
Engine owner can keep a **layout**: their own shelves, extra sections and
fields on any shelf, new names on screen, and fields or sections hidden from
new writing. It is stored by migration 0106 as one JSON document per saved
version (`engine_layout_versions`, append only), and holds **only what the
owner changed**, never a copy of the templates. `effectiveLayout(shipped,
overlay)` (`engine/src/entities/layout.ts`) merges the two; every reader of
templates (the tools, the app screens, the curator, the backup) takes its
schema from that one function, so a new release's template changes still
arrive for everything the owner did not touch. With no layout saved nothing
changes anywhere.

What a layout may do: add a shelf (a lower-case id of letters and hyphens, a
name, an icon from the app's set, fields, sections, list views, one plain
sentence saying when to make a page); on any shelf add a section or field,
change the name shown for a field, list view or the shelf, reorder sections,
add a list view, hide a field or section from new writing (old values stay on
pages and show under Details).

What it may never do: change a shelf's id or key rule once it exists; change a
field's name or kind once any page holds a value for it; remove a shelf that
holds pages; touch the page shape of a shelf whose key comes from a source id
(meetings); change the key rule of a shipped shelf. An owner's shelf always
has a `slug` key (`<id>:<name>`), made by code; a shelf id may not be a
shipped shelf, a key prefix any template uses, or a word the app uses in its
addresses. Every name and sentence is plain text (no markup) because some of
it reaches the writer prompt.

The merged result is checked by the same schema as the YAML files plus those
rules; any problem refuses the whole save with one reason per line
(`engine/src/entities/layout-check.ts`). Only the Engine owner can save a
layout or restore a version, checked in the database; administrators can read
it. The Engine reads the layout with one call (`engine_layout_get`), cached for
30 seconds per process and dropped when this process saves one, so a second
running Engine catches up within 30 seconds. A stale Engine can, for those
seconds, accept a page on a shelf that was just removed or a value for a field
that was just hidden; the page stays and the value shows under Details.
Before migration 0106 the Engine runs on the shipped templates exactly as
before.

The nightly backup keeps the layout as one file, `engine-layout.json`, in the
vault, and `pages import --from-backup` reads the shelves named in it (see the
restore steps in the operations guide). A plain wiki import still reads only
the shipped templates folder.

The owner changes the layout on **Settings > Layouts** (one job per page: the
shelves, one shelf, Add a shelf, Preview, History) or through the four tools
`admin_layout_get`, `admin_layout_preview`, `admin_layout_apply` and
`admin_layout_restore`. Every change shows a preview in plain words first, and
Apply carries exactly the previewed content and the version it was made
against; a newer version is refused with a reload message. Administrators who
are not the owner can look, not change.

## House style

On **Settings > Layouts**, the card **House style** holds one short note, up
to 600 characters of plain words (no markup, no line breaks), about tone and
form. The page writer reads it on every page it writes, in its system prompt,
after the core rules, in a fenced block labelled as the owner's guidance and
followed by one fixed line. Only the Engine owner changes it (preview first,
then Apply; every change is a version in the history, with the layout); the
owner's Claude can do the same with `admin_layout_preview` and
`admin_layout_apply` (send only `house_style`). An empty note adds nothing.

Two good notes:

- `Short sentences. Plain words. Put the date first on every timeline line.`
- `Write for a busy reader: one clear sentence at the top of each page, then details. Use "we" for our own team.`

What it cannot do: it is guidance on wording, tone and layout only. It cannot
change who may see a page, what counts as a source, or how facts are checked
(those are code, not prompt), and it never lets the writer add a fact the
source does not support. The triage step, the fact check, the rule check, the
topic filer and the summaries never receive it.
