/**
 * Offline narrative eval (not in CI): does the writer keep a page a
 * narrative, and skip what is not durable?
 *
 *   cd engine && npx tsx ../scripts/eval/narrative_eval.ts [--writer-model NAME] [--triage-model NAME] [--mock]
 *
 * Runs triage and the writer, exactly as the curator prompts them, on one
 * made-up narrative page and five made-up items: a durable fact, an
 * out-of-office reply, an activity-log email, and two activity logs written
 * as prose with no leading date (the review's cases: only the prompt stops
 * these, since the no-model check sees only lines that start with a date). For each item it prints
 * triage's verdict, the writer's raw reply, what the checks kept or left out
 * (output.ts, narrative.ts), and the page as it would be saved. Nothing is
 * saved anywhere.
 *
 * Live runs call DigitalOcean with the key in KBE_MODEL_KEY (set it in your own
 * shell; it is never read from a file or printed). --mock answers "no change".
 * Everything here is fiction: Larkspur Seeds, its people and example.com.
 */

import type { ModelBackend } from "../../engine/src/curator/model.js";
import type { ClaimedItem, PageRow } from "../../engine/src/curator/store.js";

// The Engine's modules check their service settings when loaded. This
// eval never reaches the database, so placeholders are enough.
for (const [name, value] of [
  ["SUPABASE_URL", "https://eval.invalid"],
  ["SUPABASE_JWT_SECRET", "eval-harness-placeholder-not-a-secret"],
  ["SUPABASE_ANON_KEY", "eval-harness-placeholder"],
] as const) process.env[name] ??= value;

const mockReply = (text: string): ModelBackend => ({ complete: async () => ({ text, finish: "stop", inputTokens: 0, outputTokens: 0 }) });
const MOCK_TRIAGE = mockReply('{"durable":false,"reason":"mock run"}');
const MOCK_WRITER = mockReply('{"updates":[],"new_pages":[],"notes":"mock run"}');

const PAGE_BODY = [
  "# Larkspur Seeds",
  "",
  "## Summary",
  "Larkspur Seeds is a family-run seed wholesaler in Ashby that supplies garden centres across three counties. It was founded in 1998 by Mara Quill, who still sets the buying plan each winter.",
  "",
  "## Work together",
  "The engagement began in March 2026 with a review of the order desk, where most orders still arrived by fax. The team replaced the fax line with a web order form and trained the two desk clerks to use it.",
  "",
  "By the autumn the form handled most repeat orders, and the clerks spent their time on new accounts instead.",
  "",
  "## Timeline",
  "- 2026-03-02: kickoff at the Ashby warehouse.",
  "",
].join("\n");

const PAGE: PageRow = {
  id: "page-larkspur", key: "larkspur.example.com", drawer: "organisations", title: "Larkspur Seeds", template: null,
  aliases: [], description: "Seed wholesaler in Ashby.", fields: { role: "client" }, topics: ["clients"], status: "unreviewed",
  tags: [], related: [], sources: [], generated: null, verified: [], content_hash: "eval", matched_on: "key", body: PAGE_BODY,
};

const item = (id: string, title: string, body: string): ClaimedItem => ({
  id, owner_email: "owner@example.com", source: "gmail", source_id: id, version: 1, title, body,
  topics: ["clients"], metadata: {}, source_created_at: "2026-11-22T10:00:00Z", received_at: "2026-11-22T10:00:00Z", released: false,
});

const ITEMS: readonly ClaimedItem[] = [
  item("durable", "Re: stock link", "From: mara@larkspur.example.com\n\nWe agreed today: from 1 January 2027 the order form will check stock before it accepts an order, " +
    "because last winter 40 orders were taken for seed we did not have. Support stays at 1,200 a month."),
  item("ooo", "Automatic reply: Out of office", "From: mara@larkspur.example.com\n\nI am out of the office from 24 November to 2 December with limited access to email. For urgent orders call the desk."),
  item("prose-log", "Re: SOW", "From: pia@larkspur.example.com\n\nMara, I emailed Lee Hart the signed SOW this morning and shared the folder link with the desk clerks."),
  item("step-done", "Order form update", "From: pia@larkspur.example.com\n\nQuick note that I finished uploading the spring catalogue to the order form today. Let me know if anything looks off."),
  item("activity", "Fwd: order form guide", "From: pia@larkspur.example.com\n\nHi Mara, forwarding the order form guide the team sent over yesterday. I shared it with both desk clerks too. Thanks!"),
];

async function main(): Promise<void> {
  const argv = process.argv.slice(2);
  const flag = (name: string): string | undefined => {
    const at = argv.indexOf(name);
    return at === -1 ? undefined : argv[at + 1];
  };
  const mock = argv.includes("--mock");
  const { DEFAULT_TRIAGE, DEFAULT_WRITER, doInference } = await import("../../engine/src/curator/model.js");
  const { entitySchema } = await import("../../engine/src/entities/templates.js");
  const { buildWriterPrompt, writerSystem } = await import("../../engine/src/curator/prompt.js");
  const { TRIAGE_SYSTEM, buildTriagePrompt } = await import("../../engine/src/curator/triage.js");
  const { checkReply } = await import("../../engine/src/curator/output.js");
  const { applyPatches } = await import("../../engine/src/entities/sections.js");

  const key = process.env["KBE_MODEL_KEY"] ?? "";
  if (!mock && !key) throw new Error("set KBE_MODEL_KEY in your shell, or pass --mock");
  const writerName = flag("--writer-model") ?? DEFAULT_WRITER;
  const triageName = flag("--triage-model") ?? DEFAULT_TRIAGE;
  const writer = mock ? MOCK_WRITER : doInference(writerName, key);
  const triage = mock ? MOCK_TRIAGE : doInference(triageName, key);
  const schema = entitySchema(["consulting"]);
  const out = (s: string): void => void process.stdout.write(`${s}\n`);

  for (const it of ITEMS) {
    out(`\n======== ${it.id}: ${it.title ?? ""} ========`);
    const t = await triage.complete(TRIAGE_SYSTEM, buildTriagePrompt(it, [], schema));
    out(`--- triage (${triageName}) ---\n${t.text}`);
    const w = await writer.complete(writerSystem(schema), buildWriterPrompt({ item: it, pages: [PAGE], index: [], schema, source: it.body, excerpted: false }));
    out(`--- writer (${writerName}) ---\n${w.text}`);
    const checked = checkReply(w.text, { shortlist: [PAGE], schema, sourceText: `${it.title ?? ""}\n${it.body}` });
    if (!checked.ok) {
      out(`--- checks: refused: ${checked.reason}`);
      continue;
    }
    for (const d of checked.plan.dropped ?? []) out(`--- left out: ${d}`);
    const update = checked.plan.updates.find((u) => u.key === PAGE.key);
    out(`--- page as saved ---\n${update ? applyPatches(PAGE.body, update.patches) : "(no change)"}`);
  }
}

main().catch((err: unknown) => {
  process.stderr.write(`narrative eval failed: ${err instanceof Error ? err.message : String(err)}\n`);
  process.exit(1);
});
