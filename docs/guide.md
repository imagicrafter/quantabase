# Using your Quantabase

This guide is for you if nobody has shown you Quantabase yet. It takes about
ten minutes. You do not need to know how it works inside. If you do want that,
the owner's reference is [manual.md](manual.md).

## What it is

Quantabase keeps your knowledge as pages. Each page is about one thing: a
person, a company, a project, a meeting, a decision.

The pages are written for you. A part of Quantabase called the writer reads
your mail, your meetings and your notes, and writes the pages from them.

Pages are kept on shelves. People, Projects and Meetings are shelves.

Your Claude reads these pages too. It can look things up for you.

You do not have to fill anything in. You open it to find things, to check
them, and to see what needs you.

## Look for a page

Use the search box. It is at the top of Home and at the top of the **Reading
room**. It says **Search all your pages**.

It looks in four places: the title, other names the page goes by, the short
description, and the text. Type a few words and press Enter. If nothing
matches, try fewer words.

Or you can browse. Open the **Reading room** in the menu. You see your
shelves, each with a number of pages. Click a shelf to see its pages.

A shelf has tabs along the top. The first tab is **All pages**. The other
tabs are lists that the shelf keeps for you, such as the people you meant to
follow up with. Click a tab to switch lists. Each shelf also has its own
search box that looks only on that shelf.

## Read a page

Open a page and read from the top.

- A short line under the title tells you what the page is.
- A strip of facts comes next, such as the stage of a deal or a date to
  follow up on. A fact shows only when there is something to show.
- Then comes a line that says whether the page was checked. More on that
  below.
- Then the text of the page.
- Links to related pages are on the page. Click one to go there.
- Near the bottom is **Details**. Click it to open the plain facts: other
  names, tags, who owns the page, when it was made and last changed.

The buttons at the top of the page are **Edit**, **Pin** and **Mark as
checked**. Under **More** you find **History**.

## Trust a page

The writer can make a mistake. So each page tells you if a person has looked
at it.

Under the facts, one line says one of three things:

- "Not checked yet." Nobody has marked this page as right.
- "Checked 3 Dec 2026." A person looked at it on that day.
- "Checked 3 Dec 2026, changed since." It was checked, and then it changed.
  Look at it again.

To say a page is right, open it and press **Mark as checked**. The button goes
away once the page is checked. If the page changes later, it comes back.

Only a person can check a page. The writer never does it for you.

To see what still needs a look, open a shelf and press the **Not checked yet**
button above the list. It shows only the pages nobody has checked.

## Change a page

Open the page and press **Edit**. You can change the title, the description,
other names, tags, the facts and the text.

Press **Save** when you are done. Saving makes a new version of the page. The
old version is kept. Quantabase also writes a new short summary of the page.

If someone else changed the page while you were editing, the save is refused
and nothing is lost. Open the page again and redo your change.

To go back, open the page, press **More**, then **History**. You see each
version with its date and who saved it. Open one to see what changed. If you
want the old version back, press **Restore this version**. That saves it as
the newest version, so nothing is lost.

## What needs me

**Home** shows a card called **Needs you**. It lists what is waiting for you,
with a number next to each. If nothing is waiting, it says so.

Under it, **Follow up this week** lists pages with a follow-up date in the
next seven days, or already past.

**To do** has everything waiting for you in one list. Open it from the menu.
The top line says how many things need you. Then the cards come in this order:

1. **Follow up**: pages with a follow-up date due.
2. **Changes to approve**: changes the writer will not make without your yes.
   Open one to see exactly what would change. Press yes or no.
3. **Held mail**: mail that looked like it was giving orders. Nothing in it was
   acted on. Open the card to see what was held.
4. **Tickets**: problems that need a person. Only the people who run the
   Engine see this card.
5. **Look-alike pages**: pairs of pages that may be about the same thing.
   Open a pair to merge the two pages or keep them apart.

The look-alike line counts pairs, not pages. If three pages are all copies of
one thing, that is three pairs: the first and second, the first and third, the
second and third. Merge two, and the pairs shrink.

## Files

A file from Drive can show up on a page. It appears as a link in a section
called **Files**. The line has the file's name, its folder, and the day it was
last changed. Click it to open the file in Drive.

Quantabase does not copy the text of the file. It keeps only the link.

Sometimes a file you expect is not linked. The usual reason: the page is
shared with more people than the file is. Linking would show the file to
people who cannot open it. So Quantabase leaves it off. Share the file with the
same people, or leave it unlinked.

## For the owner

The rest of this guide is for the person who runs the Engine. Each part is
short and ends with where to read more.

### Costs

The writer uses AI models, and they cost money. Open **Costs** in the menu to
see what this month has cost, where it is heading, and your budget.

You set a monthly budget and a point to act at, such as 80 percent of it. Then
you choose what happens at that point. There are three choices:

- **Warn me**. Nothing changes. You see a warning on the page.
- **Switch the Author to Budget**. The Author is the model that writes your
  pages. Spending slows down for the rest of the month. Pages read plainer.
  You can switch back later.
- **Pause the curator**. Nothing new is read or written until next month, or
  until you raise the budget. Mail and meetings that arrive wait. Nothing is
  lost. On other screens this is called pausing the writer.

More: [manual.md](manual.md) and [operations.md](operations.md).

### The backup light

Every night, Quantabase saves a copy of every page to your own private
repository on GitHub. Home tells you, in the **Needs you** card, only when
something is wrong with it. You find the full picture under **Settings >
Backups**, where you can also press **Back up now**.

A restore brings your pages back. It does not bring back page history (each
restored page starts with one version), the Checked dates (restored pages show
as not checked yet), the time of day of each change, or anything that is not a
page: your people, their topics, and the review decisions. Those live in the
database. Keep a database backup too.

More: [operations.md](operations.md).

### Layouts

Open **Settings > Layouts** to shape your own shelves. You can:

- **Add a shelf** for a kind of page the shipped shelves do not cover.
- **Add a field** to a shelf, such as a renewal date.
- **Hide from new writing**: stop the writer filling in a field or section.
  Pages that already have it keep it.
- Write a **House style** note: a few plain words about tone, such as "Short
  sentences. Plain words." It changes how pages are worded. It can never change
  who sees what.

Every change shows a preview first, and nothing happens until you confirm it.
Every version of the layout is kept under **History**. Open an old one to look
at it, and restore it if you want it back. **Start again** goes back to the
layout that came with this release. Your pages stay.

More: [templates.md](templates.md).

### Agents

An agent is a piece of software, not a person, that reads your library through
Claude's tools with its own login. It can only read. It cannot write, change
or delete a page.

Open **Settings > Agents** to see each one: what it can read, when it last
called, and the person who answers for it. To stop one at once, press **Switch
off** next to it. Its next call is refused. **Switch on** gives back the same
topics it had. To let a new one in, use **Add an agent**.

More: [roles.md](roles.md).

### The support login

If someone helps you run your Engine, you can give them a login that shows
whether the Engine is healthy and what it costs. It cannot open a page, a
mail or a file. The error messages it can see have addresses removed. You turn it on and off yourself, and you give it only
to people you trust to run the Engine.

More: [support-access.md](support-access.md).

## Where to go next

- How it all works inside, and what it promises: [manual.md](manual.md).
- Keeping it running: [operations.md](operations.md).
- Who sees what: [roles.md](roles.md).
