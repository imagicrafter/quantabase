import { describe, it, expect, vi } from "vitest";
import { agentContext } from "../../src/auth/agent-login.js";

const CLIENT_ID = "0123456789abcdef0123456789abcdef.access";

describe("agentContext: a service token's client id to an agent login", () => {
  it("returns the agent's context, marked as an agent", async () => {
    const lookup = vi.fn().mockResolvedValue({ sub: `cfst:${CLIENT_ID}`, email: "craft@agent.invalid" });
    expect(await agentContext(CLIENT_ID, lookup)).toEqual({
      sub: `cfst:${CLIENT_ID}`,
      email: "craft@agent.invalid",
      agent: true,
    });
    expect(lookup).toHaveBeenCalledWith(CLIENT_ID);
  });

  it("returns null for an unknown or revoked client id", async () => {
    expect(await agentContext(CLIENT_ID, vi.fn().mockResolvedValue(null))).toBeNull();
  });
});
