import Fastify from "fastify";
import type { Pool } from "pg";
import { describe, expect, it } from "vitest";
import { PAGE_HEADERS, decisionPage, signInPage } from "../src/accounts/page.js";
import { registerDeviceRoutes } from "../src/accounts/routes.js";
import type { Config } from "../src/config.js";

const PUBLIC_URL = "https://approve.example";

async function makeTestApp() {
  const app = Fastify();
  // Minimal pool stub: ensureOwnerAccount runs once at route registration;
  // unauthenticated GET /approve renders the sign-in page and POST
  // /approve/decision refuses invalid Origins before querying grants.
  const pool = {
    query: async (sql: string) => {
      if (sql.includes("accounts")) return { rows: [{ id: "owner-1" }] };
      if (sql.includes("sessions")) return { rows: [] };
      return { rows: [] };
    },
  } as unknown as Pool;
  const config = {
    publicUrl: PUBLIC_URL,
    ownerSecret: "test-owner-secret",
  } as unknown as Config;
  await registerDeviceRoutes(app, { pool, config });
  return app;
}

describe("approval page headers and Origin check", () => {
  it("sets referrer-policy to same-origin on PAGE_HEADERS, sign-in page, and approval page responses", async () => {
    expect(PAGE_HEADERS["referrer-policy"]).toBe("same-origin");
    expect(signInPage("ABCD-1234", false)).toContain('action="/approve/signin"');
    expect(decisionPage({
      userCode: "ABCD-1234",
      clientId: "agmsg",
      machineName: "test-box",
      teamId: "team-1",
      teams: [],
    })).toContain('action="/approve/decision"');

    const app = await makeTestApp();
    try {
      const codeEntry = await app.inject({ method: "GET", url: "/approve" });
      expect(codeEntry.statusCode).toBe(200);
      expect(codeEntry.headers["referrer-policy"]).toBe("same-origin");

      const signIn = await app.inject({ method: "GET", url: "/approve?user_code=ABCD-1234" });
      expect(signIn.statusCode).toBe(200);
      expect(signIn.headers["referrer-policy"]).toBe("same-origin");
    } finally {
      await app.close();
    }
  });

  it("refuses POST /approve/decision when Origin is null, cross-origin, or absent", async () => {
    const app = await makeTestApp();
    try {
      const form = { "content-type": "application/x-www-form-urlencoded" };
      const payload = "user_code=ABCD-1234&decision=approve&team_id=018f3f7e-3333-7000-8000-000000000002";

      const nullOrigin = await app.inject({
        method: "POST",
        url: "/approve/decision",
        headers: { ...form, origin: "null" },
        payload,
      });
      expect(nullOrigin.statusCode).toBe(403);

      const crossOrigin = await app.inject({
        method: "POST",
        url: "/approve/decision",
        headers: { ...form, origin: "https://evil.example" },
        payload,
      });
      expect(crossOrigin.statusCode).toBe(403);

      const missingOrigin = await app.inject({
        method: "POST",
        url: "/approve/decision",
        headers: form,
        payload,
      });
      expect(missingOrigin.statusCode).toBe(403);
    } finally {
      await app.close();
    }
  });
});
