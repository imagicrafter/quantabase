import { stringify } from "yaml";

/**
 * Automatic database updates, the setup side: adding the `migrate-db`
 * PRE_DEPLOY job (.do/migrate-job.yaml, migrate-job.ts) to this app's
 * DigitalOcean App Spec.
 *
 * addMigrateJob() takes the live spec exactly as GET /v2/apps/{id} answered
 * it and returns a new spec with only two changes: the job (built from the
 * running web service's own source) and the app-level DB_AUTO_UPDATE=on.
 * Everything else, encrypted EV[...] values included, is passed back
 * untouched, so DigitalOcean keeps every stored secret.
 *
 * The connection string goes in as type SECRET; DigitalOcean encrypts it
 * when the spec is submitted.
 */

export const JOB_NAME = "migrate-db";

/** The job and app variables of .do/migrate-job.yaml, its repository aside (a test keeps them equal). */
export const MIGRATE_JOB_TEMPLATE = {
  appEnvs: [{ key: "DB_AUTO_UPDATE", scope: "RUN_TIME", value: "on" }],
  job: {
    name: JOB_NAME,
    kind: "PRE_DEPLOY",
    dockerfile_path: "Dockerfile",
    source_dir: "/",
    run_command: "node engine/dist/app/migrate-job.js",
    instance_size_slug: "apps-s-1vcpu-0.5gb",
    instance_count: 1,
    envs: [{ key: "SUPABASE_DB_URL", scope: "RUN_TIME", type: "SECRET", value: "PASTE_YOUR_SESSION_POOLER_URI_HERE" }],
  },
} as const;

type Obj = Record<string, unknown>;
const isObj = (v: unknown): v is Obj => v !== null && typeof v === "object" && !Array.isArray(v);
const clone = <T>(v: T): T => JSON.parse(JSON.stringify(v)) as T;

/** Where a component's code comes from: the keys DigitalOcean allows for a source. */
const SOURCE_KEYS = ["git", "github", "gitlab", "bitbucket", "image"] as const;

export type Source = Partial<Record<(typeof SOURCE_KEYS)[number], unknown>>;

function sourceOf(component: Obj): Source | null {
  const found = SOURCE_KEYS.filter((k) => isObj(component[k]));
  return found.length === 1 ? { [found[0] as string]: clone(component[found[0] as string]) } : null;
}

/** The job for a component's source, with the given connection string. */
export function migrateJobFor(source: Source, dbUrl: string): Obj {
  const t = MIGRATE_JOB_TEMPLATE.job;
  return {
    name: t.name,
    kind: t.kind,
    ...clone(source),
    dockerfile_path: t.dockerfile_path,
    source_dir: t.source_dir,
    run_command: t.run_command,
    instance_size_slug: t.instance_size_slug,
    instance_count: t.instance_count,
    envs: [{ ...t.envs[0], value: dbUrl }],
  };
}

/** The same job, compared without its secret value. */
const shape = (job: Obj): string =>
  JSON.stringify({ ...job, envs: Array.isArray(job["envs"]) ? job["envs"].map((e) => (isObj(e) ? { ...e, value: null } : e)) : null });

export type AddResult =
  | { readonly ok: true; readonly spec: Obj; readonly replaced: boolean }
  | { readonly ok: false; readonly reason: "unreadable" | "conflict" };

/** The web service: the first service with a source (the Engine's spec has one). */
function webService(spec: Obj): Obj | null {
  const services = Array.isArray(spec["services"]) ? spec["services"] : [];
  return (services.find((s) => isObj(s) && sourceOf(s) !== null) as Obj | undefined) ?? null;
}

export function addMigrateJob(spec: unknown, dbUrl: string, opts: { readonly replace?: boolean } = {}): AddResult {
  if (!isObj(spec)) return { ok: false, reason: "unreadable" };
  const web = webService(spec);
  const source = web ? sourceOf(web) : null;
  if (!source) return { ok: false, reason: "unreadable" };
  const job = migrateJobFor(source, dbUrl);
  const jobs = Array.isArray(spec["jobs"]) ? (clone(spec["jobs"]) as unknown[]) : [];
  const at = jobs.findIndex((j) => isObj(j) && j["name"] === JOB_NAME);
  const ours = at >= 0 && shape(jobs[at] as Obj) === shape(job);
  if (at >= 0 && !ours && !opts.replace) return { ok: false, reason: "conflict" };
  const nextJobs = at >= 0 ? jobs.map((j, i) => (i === at ? job : j)) : [...jobs, job];
  const envs = Array.isArray(spec["envs"]) ? (clone(spec["envs"]) as unknown[]) : [];
  const flag = MIGRATE_JOB_TEMPLATE.appEnvs[0];
  const has = envs.findIndex((e) => isObj(e) && e["key"] === flag.key);
  const nextEnvs = has >= 0 ? envs.map((e, i) => (i === has ? { ...flag } : e)) : [...envs, { ...flag }];
  return { ok: true, spec: { ...clone(spec), envs: nextEnvs, jobs: nextJobs }, replaced: at >= 0 };
}

/** The web service's source in a live spec, for the hand-paste block. */
export function serviceSource(spec: unknown): Source | null {
  if (!isObj(spec)) return null;
  const web = webService(spec);
  return web ? sourceOf(web) : null;
}

/** The block a person pastes at the end of the App Spec, for this app's source. */
export function manualBlock(source: Source, dbUrl: string): string {
  return stringify({ envs: clone(MIGRATE_JOB_TEMPLATE.appEnvs), jobs: [migrateJobFor(source, dbUrl)] }, { lineWidth: 0 });
}
