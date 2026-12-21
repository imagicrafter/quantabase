# Roles

Who can do what on an Engine, how a person gets a role, and how topics and
grants decide what each person sees.

Two separate checks apply to every person:

1. **Sign-in.** Cloudflare Access decides whether the person may reach the
   Engine at all. See [security.md](security.md).
2. **Role and grants.** The Engine's database holds one record per person
   (table `principals`) with a role, and a list of topic grants (table
   `access_grants`). This page is about that second check.

A person Cloudflare lets through who has no record in the database is refused.
A person with a record and no grants gets empty results.

## The roles

The database accepts three roles: `reader` (shown as **Member**), `viewer` and `administrator`.
(`reviewer` is retired: an old reviewer is a reader. The value is still accepted in an
old row so a restore never breaks, but nothing offers it.)
The owner and the account holder are positions, described below. They are not
separate values of the role column.

| Role | What it is |
|---|---|
| **Member** (role `reader`) | Uses the connector tools, writes pages and adds sources. Sees documents in the topics granted to them. |
| **Viewer** (role `viewer`) | A person who signs in with their email and can only read what their topics allow, through Claude or the app. They change nothing: the database refuses every write, they can never own a page, a source or an account, and they are never an administrator. The app shows them Home, the Reading room and the Guide. They keep `report_issue`, which stores only the report. An administrator changes a person between Member and Viewer (with a preview that counts their pages and sources; nothing is deleted, and their pages stay shared as before). |
| **Administrator** | Everything a reader can do. Manages people and grants, and can see and stop every share. Reads a topic only when it is shared with them, like anyone else. May open the status page. |
| **Owner** | The administrator named in `engine.owner.email` in the config. The only person who holds the `unclassified` topic. |
| **Account holder** | Whoever holds the accounts the Engine runs on: the database project, the hosting app, the Cloudflare account, the knowledge repo and the local env file. Often the same person as the owner. |

Known limits of the Viewer kind (accepted): an administrator's rebuild of a viewer's item
(re-curate, refetch a meeting) shows a plain error, because a viewer owns nothing new; and a
viewer's waiting items show in the pipeline numbers until they are a Member again.

### What each can do

| What a person can do | Engine owner | Administrator | Member | Viewer | Agent |
|---|---|---|---|---|---|
| Search and read pages and documents in the topics shared with them | yes | yes | yes | yes | yes |
| Report an issue | yes | yes | yes | yes | no |
| Write pages and add sources (`save_page`, `update_page`, `record_source_item`; Sources and every write screen) | yes | yes | yes | no | no |
| Make topics of their own and share them | yes | yes | yes | no | no |
| Put their own pages in their own topic (Find pages, **Put this page in a topic**), and take them out | yes | yes | yes | no | no |
| Leave a topic someone shared with them | yes | yes | yes | yes | no |
| Read a member's own topic or its pages | only if shared with them | only if shared with them | only if shared with them | only if shared with them | only if shared with them |
| Read a team topic | when shared with them (the Engine owner also holds the topics the curator made and `unclassified`) | when shared with them | when shared with them | when shared with them | when shared with them |
| Add or switch off people, change a person's kind | yes | yes | no | no | no |
| Share a team topic with someone, or stop a share (**Who sees what**) | yes | yes | no | no | no |
| Take a page out of a team topic (the Topics screen) | yes | no | no | no | no |
| Read the share log | yes | yes | no | no | no |
| Add, switch off or give topics to an agent (**Agents**) | yes | yes | no | no | no |
| Open Settings | yes | yes | no | no | no |
| Open `/status` | yes | see note | no | no | no |

Nobody reads a topic by default, an administrator included. A page of yours is read by another
person only after you said yes to that page in a topic you shared with them.

Note on `/status`: the database admits any active administrator. The
Cloudflare rule in front of `/status` and `/setup` lists the owner's email
only, so another administrator needs that rule changed first.

### The owner

- The first time a config is applied, the Engine creates the owner as an
  administrator (or promotes an existing person with that email). This happens
  only while the Engine has no active administrator.
- After that, a config that names an owner who is not already an active
  administrator is refused. A config file cannot hand the Engine to someone
  else.
- The owner is granted `unclassified` each time the config is applied.
- `qbe people` acts as the owner unless `--as EMAIL` names another
  administrator.

### The account holder

The account holder is not a row in the database. Anyone who holds the
database credentials in the local env file can read every table directly, run
migrations, run the review loop and reopen setup. Topic grants do not limit
them. Treat those credentials as full access to all knowledge in the Engine.

## How a person gets a role

Commands run from the repo root with `PYTHONPATH=scripts:.`.

1. **An administrator adds the person.** A new person starts with no topics.

   ```
   python -m qbe people add reader@example.com --name "Pat Reader" --role reader
   ```

   `--role` is `reader` (a Member, the default), `viewer` or `administrator`. Adding
   an administrator also needs `--admin-ack`.

2. **Cloudflare must let them sign in.** The Engine holds no Cloudflare
   credential and cannot change the sign-in rule. With access level `people`,
   add their email to the rule in Cloudflare. With level `domain`, an email at
   an allowed domain already gets through. The preview shown in step 1 says
   this too.

3. **An administrator grants topics.**

   ```
   python -m qbe people grant reader@example.com consulting
   ```

4. **The person signs in.** On the first sign-in the Engine matches the
   verified email to the person's record and stores the sign-in identity on
   it. From then on the person is recognised by that identity.

`python -m qbe people list` shows everyone, their roles and their grants.

The same actions exist as connector tools for administrators:
`admin_list_people`, `admin_add_person`, `admin_grant_topic`,
`admin_revoke_topic`, `admin_deactivate_person` and
`admin_reactivate_person`. They are listed only for administrators, and the
database checks the caller again on every call.

### Removing access

```
python -m qbe people revoke reader@example.com consulting
python -m qbe people deactivate reader@example.com
```

- `revoke` removes one topic. It works the same for an administrator: they
  stop reading it.
- `deactivate` removes all access at once. The grants are kept and have no
  effect. You cannot deactivate yourself or the last active administrator.
- Deactivating a person does not remove them from the Cloudflare rule. Remove
  them there as well.
- A deactivated person can be given their access back with
  `python -m qbe people reactivate <email>` or the connector tool
  `admin_reactivate_person`. They return with the role and the topics they
  had; the preview lists both. Only an active administrator can do it, and a
  deactivated person cannot bring themselves back.
- A token the person held before they were deactivated does not come back.
  Reactivating clears it, so a lost or leaked token never starts working
  again. Mint a new one (`python -m qbe tokens mint`) if they need one.
- Changing a person's kind (Member, Viewer, Administrator) is on **People** and in `admin_role_change`, with the same two steps. Nothing is deleted when someone becomes a Viewer.

### Every change has two steps

Add, grant, revoke, deactivate and reactivate all work the same way, on the connector and
in `qbe people`:

1. **Preview.** The database checks the request and returns a description of
   exactly what will change, with a one-time confirmation code. Nothing has
   changed.
2. **Confirm.** The same arguments are sent again with the code. The change is
   made and recorded in the event log.

A code works once, for 10 minutes, for the administrator it was issued to and
the exact arguments it was issued for. `qbe people` shows the preview, asks
for a yes, and sends the code itself. `--dry-run` stops after the preview.

## The support login

One more kind of login is not a person and not an agent: the **support login**
(`kb_support`). It reads health, tickets, version and cost as numbers and codes
and never any content. How to switch it on and off, and what it can see:
[support-access.md](support-access.md).

## Agent logins

A software agent (a support bot, a build agent) can use the Engine through
Claude's tools without a person's sign-in. It reaches `/mcp` with a
**Cloudflare Access service token** and is always a reader:

- it searches and reads only the topics you grant it, starting with none;
- it gets the read tools only (search, documents, pages); never
  `save_page`, `update_page`, `record_source_item` or any admin tool;
- the database refuses any page or source item it would own, whatever
  calls it;
- it can never be made a viewer or an administrator (it is always a reader).

Every agent has its own identity, a named person answers for it, and it can
be stopped at once. The **Agents** screen (**Settings > Agents**,
administrators only) is where you see and do that:

- one row per agent: its name and handle, the topics it can read (or "nothing
  yet"), when it last called, who added it ("answers for it"), whether it is
  on, and the last 6 characters of its token's client id (never more, and the
  Engine holds no secret);
- **Switch off** stops an agent at once: its very next call is refused and
  returns nothing. **Switch on** brings it back with exactly the topics it
  had. One click each; both are logged. An agent is never deleted, so its
  history stays readable;
- an agent not used for 90 days shows a quiet "not used for 90 days";
- **Add an agent** is on the same screen (a preview first, then a yes), with
  the steps below. Topics are given on **Who sees what**.

To add one:

1. In Cloudflare Zero Trust, **Access > Service credentials > Service
   Tokens**, create a token. Keep the client secret for the agent only.
2. On **Settings > Agents**, add it: a name, a handle and the token's client
   id (ends in `.access`). Never the secret. (Claude can do the same:
   `admin_add_agent`, two steps.)
3. Give it topics on **Who sees what**, using `craft@agent.invalid` for an
   agent whose handle is `craft` (or `admin_grant_topic`).
4. The agent calls `https://<your host>/mcp` with the headers
   `CF-Access-Client-Id` and `CF-Access-Client-Secret`.

Setup's Cloudflare step attaches an "agents" rule to the Engine's
application that lets any service token of your account past Cloudflare; the
Engine then refuses every token that is not an active agent login here. An
Engine set up before this rule existed gets it by running the Cloudflare step
again (**Settings > Sign-in**). To stop an agent, switch it off on the
Agents screen; to end it for good, also delete its token in Cloudflare. (The
older way, deactivating `<handle>@agent.invalid`, still works.) Before the
database update that brings the Agents screen (migration 0109) the screen says
an update is needed and agents work as before.

## Topic owners and the share log

A topic can have an owner: a person whose topic it is (never an agent, never a
Viewer). A topic with no owner is a team topic, managed by the administrators.
The topics the curator made and the Personal topics belong to the Engine owner.
If an owner is switched off or becomes a Viewer, the topic keeps its owner; nothing
changes hands by itself. This changes nothing about who can read what.

Every time a person is given a topic or one is taken away, and every time Share via
tag puts a page into a shared topic or a page leaves one (a yes to a page in a topic of your own, or taking it out), a row is added to the share
log: when, who did it (empty when the Engine did it or a database change did), the
topic, the person or page. Rows are never changed or deleted. The log does not record
single pages put into a topic by a source rule or by hand (too many rows; those are
read live from the data). Only an administrator can read it, through the Sharing
screens. Rows made before the log existed are marked "before the log began".

## Shared with me (in the app)

A person's own pages are in the Reading room. The pages other people shared
with them appear under **Shared with me** (`/app/shared`): one line per
person on the Reading room front page, a list with a person and topic filter
and a search box, and each page to read. They show exactly what the read
tools (`search`, `find_entity`, `get_document`) already return to that same
person, by the same rule, and nothing more: the page, its facts, the owner's
name, the topics that make it readable to you, and the checked date. They
never show sources, history, the share list, the private flag, or a topic
you do not hold. A page you may not read looks the same as one that does not
exist. A link on a shared page goes to the page only when you may read it; it
is plain text otherwise. A Viewer sees the same screens. An old database
(before migration 0111) simply has no Shared with me part.

## Your own topics (the Sharing screen)

Your pages are yours. You share a topic with people. Until you do, only you
see it.

A Member or an Administrator can make topics of their own on **Sharing** in
the app. A topic has a name (1 to 60 characters) and an optional line about
what it is for. Behind the name is a random id, so a name never tells anyone
anything. Up to 50 topics each.

- **Put pages in it:** pick it in a source rule (Sources), or file a page under
  it, or say yes to a page with **Put this page in a topic**. A page is shared only after your yes for that page. A topic of your
  own holds only your pages. People you share it with read them; they cannot
  add to it (they are not offered it in a source rule, and filing a page under
  it is refused as for any topic they do not hold).
- **Share it:** pick a person. You first see how many of your pages they would
  read, the full list, the pages they would not read and why, and you can
  search as they would. Nothing is shared until you confirm; if the count
  changed meanwhile you see the list again. Stop sharing with one person at any
  time. A person can **Leave** a topic someone shared with them (a Viewer can
  too: it only narrows what they read).
- **A page is shared only after your yes.** A topic of your own never shares a page by
  itself. A page reaches the people of the topic when you say yes to that page, one
  page at a time or many at once on **Find pages for this topic** (the Engine's cheap
  model suggests pages; you tick, review and confirm). When a new source with the topic
  lands on a page that was never in the topic, or a page was shared and a source that is
  not in the topic is added, the page shows as **waiting for your yes** and nobody reads
  it until you answer. A page you filed under a Personal topic, and a private page, are
  never shared, whatever else is true; they are shared again only when they are no longer
  Personal or private. **Take this page out of** a topic removes your yes and keeps the
  topic on the page's sources, so a page whose sources still carry the topic comes back as
  waiting. A topic that a team shares works as before: a Member who shared a page into a
  team topic undoes it with **Remove source** (there is no take-out button for a Member).
- **Private mail and meetings stay private:** a page from a source that is not
  filed under the topic is listed as "not shared", with the reason.
- **Remove it:** you see what changes first. Sharing stops, pages keep their
  text, source rules naming it show as needing a fix.
- **Who can see it exists:** nobody reads the name or the pages of your topic
  but you and the people you shared it with. An Administrator sees only that it exists, and whose it is, on the
  Who sees what screen (as "a topic of Ona Owner"). The
  Engine owner's topic tools do not list it, and the grant tool refuses it as
  "unknown topic". An Administrator can still stop any share, but cannot
  remove your own access to your topic.
- The log of who shared and stopped is kept as for other topics (see Topic
  owners and the share log).

An older database that has not applied migration 0113 has no Sharing item and
shows topic ids as before.

## Administrators read by grant (migration 0115)

An administrator manages people and topics and can see and stop every share.
They read a topic only when it is shared with them.

- **On update nothing changes.** In the same migration every administrator
  (switched off ones too) gets an explicit grant for each topic they read before.
  The moment after, every person reads exactly what they read the moment before.
  Those grants are ordinary: they show on **Who sees what** as a share, and
  **Stop** works on them. The log says "kept when administrators began to read by grant".
- **A new administrator reads nothing.** Making a Member an administrator adds
  no topic. Making an administrator a Member or Viewer takes none away.
- **A topic an administrator makes** is held by its maker only. A topic from the
  config is held by the Engine owner (when the owner would not already hold it);
  a topic the curator makes is read by the Engine owner through the owner's own
  clause. So no plain topic is born that nobody can read.
- **The Engine owner's own clauses are not touched:** `unclassified` and the
  curator-made and Personal topics.
- An administrator can give a topic to themselves on **Who sees what**, through
  the same two steps; the log names them as the actor.

## Who sees what (Settings, administrators)

**Settings > Who sees what** answers "who can read which topic" in one place,
and is where an administrator stops or gives a topic. It shows what administrators
could already find on People and Topics; it opens nothing new to read.

- **Team topics:** for a team of up to 12 people, a table (topics down, people
  across). A cell says **reads**, or **reads (administrator)** or **reads (Engine
  owner)** when no grant gives it (today's rule, shown honestly). **Stop** takes a
  grant away and **Share** gives the topic, each with the same preview and
  confirmation as before. For a bigger team each topic is one line ("Clients: Bea,
  Dan, Eve +3 more"); open it to see everyone, with Stop on each and a Share by email.
- **Topics that belong to a person:** one line each: whose it is, who holds it,
  since when, and Stop per person. An administrator never sees its name, a page
  title or a page count. The owner's own line has no Stop.
- **By person:** open a person to see everything they read and how, with Stop on
  each grant. **See as this person** searches as them but lists only pages the
  administrator can open too: a page you cannot read is never shown or counted.
- **Recent changes:** the last 50 shares and stops in plain sentences. A member's
  topic shows as "a topic of Ona Owner", never its name.

**Settings > People** now lists only people: kind, whether they are switched off,
whether they have **connected Claude** (their first Claude sign-in; opening the web
app does not count), how many topics they read, and their source rules. For a
person who has not connected Claude yet it adds one line: at the "people"
sign-in level, add them to the Cloudflare rule; at the "domain" level, they can
sign in now. No "last signed in" date is kept. Agents stay on **Agents**.

## Topics and grants

A **topic** is an access label. The config and the database call it a
`domain`.

- Topics are declared under `domains:` in `.kb-engine/engine.yaml`. Each has
  an `id` (lowercase letters, digits and dashes, starting with a letter), a
  `label`, and an optional `sensitive: true`. See
  [configuration.md](configuration.md).
- Every document carries one or more topics. They come only from tags at the
  source. See [tagging.md](tagging.md).
- A **grant** gives one person one topic. A person sees a document when at
  least one of the document's topics is in their set. A document with two
  topics is visible to holders of either.
- The filter runs inside the database on every search and every fetch. The
  caller never supplies a list of topics.
- A topic cannot be removed from the config while any document carries it or
  any person is granted it. Retag the documents and revoke the grants first.

## Sensitive topics

A topic with `sensitive: true` is shown as **Restricted: needs a second yes to
share**. Sharing it takes an extra acknowledgement. Nobody reads any topic by
default any more (an administrator reads a topic only when it is shared with
them), so "restricted" no longer means "administrators skip it".

- Nobody reads it unless it is shared with them.
- Granting it needs an explicit acknowledgement on both steps:
  `--sensitive-ack` in `qbe people grant`, `sensitive_ack` on the connector
  tool.
- A config can mark an existing topic sensitive. A config cannot remove the
  mark: the database refuses it, so a topic cannot be made easier to share by
  accident.
- The connector's text for Claude names the non-sensitive topics and only
  counts the sensitive ones.
- `qbe tags suggest` never proposes a sensitive topic.

## `unclassified`

`unclassified` is the topic of every item that has no valid tag.

- It always exists and is always sensitive. It may not be declared in the
  config.
- Only the owner holds it. Each time a config is applied, the database removes
  any other grant on it.
- The admin tools refuse to grant it or revoke it.
- Items in it are indexed and searchable by the owner. Nobody else can find or
  open them.
- To show an unclassified item to other people, tag it at the source with a
  declared topic. The change takes effect the next time that source is pulled.
  `python -m qbe tags audit` lists the untagged items.
