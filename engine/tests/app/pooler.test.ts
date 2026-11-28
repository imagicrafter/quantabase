import { describe, it, expect } from "vitest";
import { hostFromInput, isPoolerHost, poolerStep, sessionPoolerUri } from "../../src/app/pooler.js";
import { createMgmt } from "../../src/app/mgmt.js";
import { createFakeSupabase, MGMT_TOKEN, REF } from "./fake-supabase.js";

describe("the session pooler", () => {
  it("builds the URI with the role.ref user and the password percent-encoded", () => {
    expect(sessionPoolerUri("abcdefghij0123456789", "aws-0-us-east-1.pooler.supabase.com", "p@ss/w:rd")).toBe(
      "postgresql://postgres.abcdefghij0123456789:p%40ss%2Fw%3Ard@aws-0-us-east-1.pooler.supabase.com:5432/postgres",
    );
  });

  it.each([
    ["aws-0-us-east-1.pooler.supabase.com", "aws-0-us-east-1.pooler.supabase.com"],
    [" AWS-1-eu-west-2.pooler.supabase.com ", "aws-1-eu-west-2.pooler.supabase.com"],
    ["postgresql://postgres.x:[YOUR-PASSWORD]@aws-0-us-east-1.pooler.supabase.com:5432/postgres", "aws-0-us-east-1.pooler.supabase.com"],
    ["evil.example.com", null],
    ["pooler.supabase.com.evil.example", null],
  ])("reads %j as %j", (raw, host) => {
    expect(hostFromInput(raw)).toBe(host);
  });

  it("only Supabase pooler hosts", () => {
    expect(isPoolerHost("db.abcdefghij0123456789.supabase.co")).toBe(false);
  });

  it("the Database screens' step stores the primary pooler host, as a bound parameter", async () => {
    const fake = createFakeSupabase();
    const out = await poolerStep({ mgmt: createMgmt(MGMT_TOKEN, REF, fake.fetch) });
    expect(out.status).toBe("done");
    expect(fake.state.poolerHost).toBe("aws-0-us-east-1.pooler.supabase.com");
  });

  it("is a warning, never a stop, when Supabase gives no usable host", async () => {
    for (const pooler of [null, [{ database_type: "PRIMARY", db_host: "evil.example.com" }]]) {
      const fake = createFakeSupabase({ pooler });
      const out = await poolerStep({ mgmt: createMgmt(MGMT_TOKEN, REF, fake.fetch) });
      expect(out.status).toBe("warning");
      expect(fake.state.poolerHost).toBeNull();
    }
  });
});
