# The support login: it can see how the Engine is doing, never what is in it

A person who helps you run your Engine (a consultant, an operator's own tools)
can connect with one database login that shows whether the Engine is healthy
and what it costs. It cannot read a page, a mail, a file, a name or a note.
This page is the runbook for you, the owner.

The rule behind it: the support login sees **ids, codes, counts, times and
money**. Anything a person or a model wrote (a title, a subject, a file name,
a name, an address, a key, a topic, an error message) is not in what it can
reach at all. It is left out, not hidden.

## What it can and cannot see

| Support can see | Support cannot see |
|---|---|
| Each pipeline ticket: its number (`QB-0007`), step, kind, status, times, how many notes | A ticket's title, text, link or any note |
| Each part of the Engine (a source, the curator, the backup, the config): up or down, a short code, how many things are wrong, when last seen | An error message, a job message, a source's account |
| The latest database update (a number such as `0108`) and how many have run; the commit the Engine last reported; whether the last page backup worked, and when; whether the budget pause is on | The backup's repository name, branch or last commit |
| Cost by day and by model, the budget and its rule | A prompt, an item, a run id |
| The issue inbox (a category, a source name, an error class and a short message with addresses and link queries removed) | Who reported an issue, a page, a person, a topic, a grant, a setting |

It can also **add a note to a ticket** (`support_ticket_note`) and mark an
issue's card and status (`issue_set_card`, `issue_set_status`). A note it adds
shows as written by `support`. It can write a note but **cannot read any note
back**, because a note may quote content.

## Turn it on

1. Update the database so it knows the views: **Settings > Database** in the
   app, or `python -m qbe db migrate`.
2. Run `python -m qbe support enable --clipboard`. The connection string goes
   to your clipboard and is shown **once**. Save it in your password manager
   under a name such as `Acme Engine support login`. (`--out FILE` writes a new
   file only you can read; `--show` prints it in your terminal.)
3. Send it to the helper through the password manager's share feature, not by
   mail or chat.

**The helper gets ONLY this login. Never give a helper the service-role key,
the database owner password or the hosting token.** With those they could read
everything, whatever this login allows.

## Turn it off

`python -m qbe support disable` removes the login at once. Turning it on again
makes a new password; the old one never works again. Do this when the work is
done, and whenever you are not sure who still holds the string.

## Check it

- `python -m qbe support status` says whether a login exists.
- **When was it last used?** The database does **not** record logins, so this
  Engine cannot tell you. Your hosting provider's database log shows each
  connection by user name (the login is named `kb_support_login` unless you
  chose another with `--login`); look there. Settings > Status shows "Care
  Plan" as on while a login exists.
- The tests that prove the table above run with every change:
  `supabase/tests/access_support_test.sql` seeds loud made-up content (a page
  titled "Acme merger", a person, a topic, a file card, a note, a layout
  history note) and fails if anything the role can read contains it. It finds
  what the role can read by asking the database, not from a list, so a new
  grant is checked without anyone remembering to add it.

## Limits to know

- This covers the Engine's own schema. If the same database holds another
  application, check what that application leaves open to every role.
  [care-plan.md](care-plan.md) and `supabase/migrations/0036_support_role.sql`
  say what that means.
- The issue inbox shows the short message a source wrote when it failed, with
  addresses and link queries removed. A source that quotes a page title in its
  error would show it. Tell your helper not to rely on the inbox for anything
  confidential, and report such a message so the source can be fixed.
- The database knows which updates have run, not which a release ships, so it
  cannot say how many are waiting. Compare the latest number with the release
  notes, or run `python -m qbe db migrate --dry-run`.
