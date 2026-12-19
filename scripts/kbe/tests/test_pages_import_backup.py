"""`qbe pages import --from-backup`: the nightly backup read back, page for page.

The Python half of the round trip. fixtures/backup_roundtrip/pages.json holds
the pages; vault/ is what the backup renderer writes for them (kept exact by
engine/tests/backup/roundtrip-fixture.test.ts). A restore of that vault must
give each owner's pages back: keys, identities, sources, fields, status,
related keys and bodies.
"""

from __future__ import annotations

import json
import shutil
from pathlib import Path

import pytest

from kbe import cli, pages
from kbe.errors import KbeError
from kbe.pages_import import plan
from kbe.pages_import_backup import plan_backup
from kbe.tests.helpers import make_context

FIXTURE = Path(__file__).parent / "fixtures" / "backup_roundtrip"
VAULT = FIXTURE / "vault"
OWNER = "owner@example.com"
READER = "reader@example.com"


def source_pages(owner: str) -> dict[str, dict]:
    data = json.loads((FIXTURE / "pages.json").read_text(encoding="utf-8"))
    return {p["key"]: p for p in data["pages"] if p["owner"] == owner}


def restored(owner: str, **kw) -> dict[str, dict]:
    return {p.page["key"]: p.page for p in plan_backup(VAULT, owner=owner, keep_topics=True, **kw).pages}


@pytest.mark.parametrize("owner", [OWNER, READER])
def test_every_page_of_the_owner_comes_back_with_its_own_key(owner):
    assert set(restored(owner)) == set(source_pages(owner))


@pytest.mark.parametrize("owner", [OWNER, READER])
def test_page_content_round_trips(owner):
    back = restored(owner)
    for key, src in source_pages(owner).items():
        got = back[key]
        assert got["drawer"] == src["drawer"], key
        assert got["title"] == src["title"], key
        assert got["aliases"] == src["aliases"], key
        assert got["description"] == src["description"], key
        assert got["status"] == src["status"], key
        assert got["tags"] == src["tags"], key
        assert got["topics"] == src["topics"], key
        assert got["fields"] == src["fields"], key
        assert got["sources"] == src["sources"], key
        assert got["verified"] == src["verified"], key
        assert got.get("template") == src["template"], key
        assert got["body"] == src["body"], key
        assert sorted(got["related"]) == sorted(src["related"]), key
        assert got["created"][:10] == src["created_at"][:10], key
        assert got["updated"][:10] == src["updated_at"][:10], key
        if src["generated"]:
            assert got["generated"] == src["generated"], key


def test_identities_and_meeting_ids_survive():
    back = restored(OWNER)
    assert back["alex@example.com"]["fields"]["emails"] == ["alex@widgets.example"]
    assert back["widgets.example"]["fields"]["domains"] == ["widgets.co.example"]
    assert {"source": "fireflies", "source_id": "FF-ABC123"} in back["meeting:ff-abc123"]["sources"]
    assert "email" not in back["alex@example.com"]["fields"]
    assert "fireflies_id" not in back["meeting:ff-abc123"]["fields"]


def test_page_status_never_leaks_into_a_status_field():
    back = restored(OWNER)
    assert back["project:widget-rollout"]["status"] == "draft"
    assert back["project:widget-rollout"]["fields"]["status"] == "active"
    assert "status" not in back["alex@example.com"]["fields"]


def test_another_owners_pages_are_left_out_and_never_replace_the_owners():
    result = plan_backup(VAULT, owner=OWNER, keep_topics=True)
    skipped = dict(result.skipped)
    assert skipped["concepts/Idempotent Import (reader).md"] == f"another person's page ({READER})"
    assert skipped["people/Alex Tester (reader).md"] == f"another person's page ({READER})"
    mine = {p.page["key"]: p.page for p in result.pages}
    assert mine["concept:idempotent-import"]["body"].startswith("A second run changes nothing.")
    assert all(p.page.get("restore") is True for p in result.pages)


def test_topics_come_back_only_when_asked():
    plain = {p.page["key"]: p.page for p in plan_backup(VAULT, owner=OWNER).pages}
    assert all(p["topics"] == [] for p in plain.values())
    result = plan_backup(VAULT, owner=OWNER)
    assert result.dropped_keys["topics"] == 6  # 4 pages, plus the two 0093 hand-topic pages
    assert result.dropped_keys["reviewed"] == 1
    chosen = {p.page["key"]: p.page for p in plan_backup(VAULT, owner=OWNER, topics=["Other"]).pages}
    assert all(p["topics"] == ["other"] for p in chosen.values())


def test_a_page_without_key_type_or_owner_is_skipped(tmp_path):
    vault = tmp_path / "v"
    shutil.copytree(VAULT, vault)
    (vault / "concepts" / "Loose.md").write_text("---\ntitle: Loose\ntype: concepts\n---\nx\n", encoding="utf-8")
    (vault / "concepts" / "Odd.md").write_text(
        f"---\ntitle: Odd\ntype: recipes\nkey: recipe:odd\nowner: {OWNER}\n---\nx\n", encoding="utf-8")
    skipped = dict(plan_backup(vault, owner=OWNER).skipped)
    assert skipped["concepts/Loose.md"] == "not a backup page: no key or owner"
    assert skipped["concepts/Odd.md"] == 'no drawer "recipes"'


def test_a_missing_folder_is_refused(tmp_path):
    with pytest.raises(KbeError, match="not a folder"):
        plan_backup(tmp_path / "nope", owner=OWNER)


def test_owner_match_ignores_case():
    assert restored("Owner@Example.COM") == restored(OWNER)


def test_a_plain_import_of_a_backup_folder_is_refused():
    with pytest.raises(KbeError, match="--from-backup"):
        plan(VAULT)


def test_cli_dry_run_and_flags(tmp_path):
    ctx, seen = make_context(tmp_path)
    assert cli.main(["pages", "import", str(VAULT), "--owner", OWNER, "--from-backup", "--keep-topics"], ctx) == 0
    text = "\n".join(seen)
    assert f"Would file 8 pages for {OWNER}; skip 2 files." in text
    assert "Topics: each page's own, from the backup" in text
    assert ctx.runner.calls == []
    ctx, _ = make_context(tmp_path)
    assert cli.main(["pages", "import", str(VAULT), "--owner", OWNER, "--keep-topics"], ctx) == 2
    ctx, _ = make_context(tmp_path)
    assert cli.main(["pages", "import", str(VAULT), "--owner", OWNER, "--from-backup",
                     "--map", str(tmp_path / "m.yaml")], ctx) == 2


class Store:
    def __init__(self, restore_flag=True):
        self.calls, self.restore_flag = [], restore_flag

    def call(self, function, args=None):
        self.calls.append((function, args))
        answer = {"status": "created", "key": args["p_page"]["key"]}
        return {**answer, "restore": True} if self.restore_flag else answer


def test_apply_sends_restore_pages_people_first(tmp_path):
    ctx, _ = make_context(tmp_path)
    store = Store()
    counts = pages.apply(store, plan_backup(VAULT, owner=OWNER), OWNER, ctx, restore=True)
    assert counts["created"] == 8
    sent = [args["p_page"] for _, args in store.calls]
    assert sent[0]["drawer"] == "people" and sent[1]["drawer"] == "organisations"
    assert all(p["restore"] is True for p in sent)


def test_apply_stops_when_the_database_is_too_old_to_restore(tmp_path):
    ctx, _ = make_context(tmp_path)
    store = Store(restore_flag=False)
    with pytest.raises(KbeError, match="0078"):
        pages.apply(store, plan_backup(VAULT, owner=OWNER), OWNER, ctx, restore=True)
    assert len(store.calls) == 1


def test_hand_topics_round_trip_and_absent_means_none():
    """0093: a page with no sources shares only the topics its owner set by
    hand. The backup writes them; a restore sends them back, and a page the
    curator filed (no hand_topics in the backup) comes back with none."""
    back = restored(OWNER)
    assert back["concept:hand-shared"]["hand_topics"] == ["consulting"]
    assert back["concept:hand-shared"]["topics"] == ["consulting"]
    assert "hand_topics" not in back["concept:filed-only"]
    assert back["concept:filed-only"]["topics"] == ["consulting"]
    assert "hand_topics" not in back["concept:hand-shared"]["fields"]


def test_a_private_page_stays_private_after_a_restore(tmp_path):
    vault = tmp_path / "v"
    shutil.copytree(VAULT, vault)
    (vault / "concepts" / "Hidden.md").write_text(
        f"---\ntitle: Hidden\ntype: concepts\nkey: concept:hidden\nowner: {OWNER}\nprivate: true\n---\nx\n", encoding="utf-8")
    got = {p.page["key"]: p.page for p in plan_backup(vault, owner=OWNER).pages}
    assert got["concept:hidden"]["private"] is True
    assert "private" not in got["concept:hidden"]["fields"]
    assert all("private" not in p for k, p in got.items() if k != "concept:hidden")


class RememberingStore:
    """What page_import does on a restore (0078): a key the person already holds is
    answered "exists" and never overwritten; a new key is "created"."""

    def __init__(self):
        self.held: dict[str, dict] = {}

    def call(self, function, args=None):
        page = args["p_page"]
        if page["key"] in self.held:
            return {"status": "exists", "key": page["key"], "restore": True}
        self.held[page["key"]] = page
        return {"status": "created", "key": page["key"], "restore": True}


def test_the_restore_drill_one_person_back_a_second_run_adds_nothing(tmp_path):
    """The drill the docs describe ("Leaving, or moving to a new Engine"): restore the
    owner from the backup checkout into an empty Engine, then run it again."""
    ctx, _ = make_context(tmp_path)
    store = RememberingStore()
    result = plan_backup(VAULT, owner=OWNER)

    first = pages.apply(store, result, OWNER, ctx, restore=True)
    assert first["created"] == 8 and first["exists"] == 0
    # The owner's pages are back with title, shelf, key, fields and text ...
    want = source_pages(OWNER)
    assert set(store.held) == set(want)
    for key, src in want.items():
        got = store.held[key]
        assert (got["title"], got["drawer"], got["fields"], got["body"]) == (src["title"], src["drawer"], src["fields"], src["body"]), key
    # ... the other person's files were skipped, and are listed by name ...
    skipped = dict(result.skipped)
    assert skipped["people/Alex Tester (reader).md"] == f"another person's page ({READER})"
    assert all(READER not in str(p.get("owner", "")) for p in store.held.values())

    # ... and a second run changes nothing.
    again = pages.apply(store, plan_backup(VAULT, owner=OWNER), OWNER, ctx, restore=True)
    assert again["created"] == 0 and again["exists"] == 8
    assert set(store.held) == set(want)


# ── a shelf the owner made (migration 0106, brief 13b) ──────────────────────

OWN_SHELF_VAULT = Path(__file__).parent / "fixtures" / "backup_own_shelf"


def test_a_page_on_an_owner_made_shelf_comes_back_with_its_key_and_fields():
    got = plan_backup(OWN_SHELF_VAULT, owner="ann@example.com", keep_topics=True)
    assert got.skipped == []
    [only] = got.pages
    assert only.page["drawer"] == "risks"
    assert only.page["key"] == "risks:vendor-delay"
    assert only.page["fields"] == {"impact": "high"}
    assert only.page["title"] == "Vendor delay"


def test_without_the_layout_file_the_shelf_is_unknown_and_the_page_is_listed_not_lost(tmp_path):
    folder = tmp_path / "vault"
    shutil.copytree(OWN_SHELF_VAULT, folder)
    (folder / "engine-layout.json").unlink()
    got = plan_backup(folder, owner="ann@example.com", keep_topics=True)
    assert got.pages == []
    assert [reason for _, reason in got.skipped] == ['no drawer "risks"']


def test_a_layout_file_that_cannot_be_read_is_listed_and_ignored(tmp_path):
    folder = tmp_path / "vault"
    shutil.copytree(OWN_SHELF_VAULT, folder)
    (folder / "engine-layout.json").write_text("{not json", encoding="utf-8")
    got = plan_backup(folder, owner="ann@example.com", keep_topics=True)
    assert any(rel == "engine-layout.json" for rel, _ in got.skipped)
    assert got.pages == []


def test_the_file_names_the_shelves_the_pages_use_and_no_others(tmp_path):
    folder = tmp_path / "vault"
    shutil.copytree(OWN_SHELF_VAULT, folder)
    doc = json.loads((folder / "engine-layout.json").read_text(encoding="utf-8"))
    doc["layout"]["shelves"][0]["id"] = "people"
    (folder / "engine-layout.json").write_text(json.dumps(doc), encoding="utf-8")
    got = plan_backup(folder, owner="ann@example.com", keep_topics=True)
    assert got.pages == []  # the page is on "risks"; the file now names only "people", a shipped shelf


def test_a_shelf_id_with_a_digit_or_a_path_is_never_taken(tmp_path):
    folder = tmp_path / "vault"
    shutil.copytree(OWN_SHELF_VAULT, folder)
    doc = json.loads((folder / "engine-layout.json").read_text(encoding="utf-8"))
    doc["layout"]["shelves"][0]["id"] = "risks2"
    (folder / "engine-layout.json").write_text(json.dumps(doc), encoding="utf-8")
    assert plan_backup(folder, owner="ann@example.com", keep_topics=True).pages == []
