import { describe, it, expect } from "vitest";
import { meetingItems, participantEmails } from "../../src/fireflies/body.js";
import { createFirefliesClient } from "../../src/fireflies/client.js";
import { API_KEY, transcript } from "./fakes.js";

/** Synthetic values only: invented people, example domains. */

describe("a meeting keeps every attendee's address (contact tracking, 0086)", () => {
  it("reads participants, calendar attendees, Fireflies users and the organizer", () => {
    const t = transcript("M7", {
      organizer_email: "Lee@Client.example",
      participants: ["ann@meet.example"],
      meeting_attendees: [{ displayName: "Pat", email: "pat@acme.example" }, { displayName: "Kai", email: null }],
      fireflies_users: ["ann@meet.example", "sam@partner.example"],
      workspace_users: ["ann@meet.example"],
    });
    expect(participantEmails(t)).toEqual(["ann@meet.example", "pat@acme.example", "sam@partner.example", "lee@client.example"]);
    expect(meetingItems(t)[0]?.provider.participants).toEqual(["ann@meet.example", "pat@acme.example", "sam@partner.example", "lee@client.example"]);
    expect(meetingItems(t)[0]?.body).toMatch(/^Participants: ann@meet\.example, pat@acme\.example, sam@partner\.example, lee@client\.example, Kai/);
  });

  it("asks Fireflies for its user lists, and again without them only if the API refuses those fields", async () => {
    const sent: string[] = [];
    const fetcher = async (_url: string, init: RequestInit) => {
      const query = (JSON.parse(String(init.body)) as { query: string }).query;
      sent.push(query);
      const json = query.includes("fireflies_users")
        ? { errors: [{ message: 'Cannot query field "fireflies_users" on type "Transcript".' }] }
        : { data: { transcript: transcript("M1") } };
      return new Response(JSON.stringify(json), { status: 200, headers: { "content-type": "application/json" } });
    };
    const c = createFirefliesClient(fetcher);
    await c.meeting(API_KEY, "M1");
    await c.meeting(API_KEY, "M2");
    expect(sent[0]).toMatch(/fireflies_users\s+workspace_users/);
    expect(sent).toHaveLength(3); // the refusal is remembered
    expect(sent[2]).not.toMatch(/fireflies_users/);
    expect(sent[2]).toMatch(/channels \{ id title \}/);
  });
});
