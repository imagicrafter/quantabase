import { createServer } from "node:http";
import { envGaps, makeAlmostThereHandler } from "./boot/env-gaps.js";

/**
 * The container's entrypoint (Dockerfile CMD). With the three Supabase values
 * in place it loads the Engine (index.ts) exactly as before. Without them it
 * serves the "Almost there" page and a passing /health instead of crashing
 * (boot/env-gaps.ts), so a fresh Deploy-button app never restart-loops.
 */
const gaps = envGaps(process.env);

if (gaps.length === 0) {
  await import("./index.js");
} else {
  const handle = makeAlmostThereHandler(gaps);
  const port = Number(process.env["PORT"]) || 8080;
  const server = createServer((req, res) => {
    const path = (req.url ?? "/").split("?")[0] ?? "/";
    const reply = handle(req.method ?? "GET", path);
    res.writeHead(reply.status, { "Content-Type": reply.type, "Cache-Control": "no-store" });
    res.end(reply.body);
  });
  server.listen(port, () => {
    const keys = gaps.map((g) => g.key).join(", ");
    const msg = `kb-engine waiting for settings: add ${keys} in DigitalOcean (Settings -> Environment Variables), then redeploy`;
    process.stdout.write(`${JSON.stringify({ level: "warn", time: new Date().toISOString(), msg, port })}\n`);
  });
  process.on("SIGTERM", () => server.close(() => process.exit(0)));
}
