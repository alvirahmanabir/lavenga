// Shared helpers for Edge Functions (Deno). Secrets come only from Deno.env.
import { createClient, SupabaseClient } from "https://esm.sh/@supabase/supabase-js@2.45.4";

export const cors = {
  "Access-Control-Allow-Origin": Deno.env.get("ALLOWED_ORIGIN") ?? "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, idempotency-key",
};

export function json(status: number, body: unknown): Response {
  return new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });
}

// Error envelope from Backend SRS 8.2.
export function fail(status: number, code: string, message: string, field: string | null = null): Response {
  return json(status, { error: { code, message, field, details: {} } });
}

export function env(name: string): string {
  const v = Deno.env.get(name);
  if (!v) throw new Error(`Missing required secret: ${name}`);
  return v;
}

/** Client that acts AS the caller (RLS and RPC permission checks apply). */
export function userClient(req: Request): SupabaseClient {
  return createClient(env("SUPABASE_URL"), env("SUPABASE_ANON_KEY"), {
    global: { headers: { Authorization: req.headers.get("Authorization") ?? "" } },
    auth: { persistSession: false },
  });
}

/** Service-role client. Server only; never returned to or derived from client input. */
export function adminClient(): SupabaseClient {
  return createClient(env("SUPABASE_URL"), env("SUPABASE_SERVICE_ROLE_KEY"), { auth: { persistSession: false } });
}

/** Map a Postgres error from our RPCs (custom SQLSTATE LVxxx) to the HTTP envelope. */
export function mapDbError(e: { code?: string; message?: string; hint?: string }): Response {
  switch (e.code) {
    case "LV401": return fail(401, "session_expired", e.message ?? "Sign in required");
    case "LV403": return fail(403, "forbidden", e.message ?? "Forbidden");
    case "LV404": return fail(404, "not_found", e.message ?? "Not found");
    case "LV409": return fail(409, e.hint ?? "conflict", e.message ?? "Conflict");
    case "LV422": return fail(422, "validation", e.message ?? "Invalid request");
    default: return fail(500, "internal", "Something went wrong. Please try again.");
  }
}

/** Naive per-instance rate limiter (use a shared store such as Upstash for multi-instance production). */
const hits = new Map<string, number[]>();
export function rateLimited(key: string, limit: number, windowMs: number): boolean {
  const now = Date.now();
  const arr = (hits.get(key) ?? []).filter((t) => now - t < windowMs);
  arr.push(now);
  hits.set(key, arr);
  return arr.length > limit;
}
