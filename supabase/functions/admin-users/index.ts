// POST application/json, administrators only.
//   {action:"create", full_name, email?, phone?, password, studio_ids?: uuid[], permissions?: string[]}  -> {user_id}
//   {action:"update", user_id, full_name?, email?, phone?}                                              -> {ok:true}
// Creating or editing a login needs the Auth admin API (service role), so it lives here and never in the app.
// Role and access changes still go through the audited admin_* RPCs, called AS the administrator.
import { adminClient, cors, fail, json, mapDbError, rateLimited, userClient } from "../_shared/http.ts";

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const EMAIL = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const PHONE = /^(?:\+?88)?(01[3-9]\d{8})$/;
const PERMS = new Set(["manage_spaces", "create_spaces", "manage_pricing", "confirm_bookings", "cancel_bookings", "view_payments",
  "view_customers", "handle_refunds", "handle_support", "view_reports"]);

function normPhone(v: unknown): string | null {
  if (v == null || String(v).trim() === "") return null;
  const m = PHONE.exec(String(v).replace(/[\s-]/g, ""));
  return m ? `+88${m[1]}` : "invalid";
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return fail(405, "method_not_allowed", "Use POST");
  const user = userClient(req);
  const { data: auth } = await user.auth.getUser();
  if (!auth.user) return fail(401, "session_expired", "Sign in required");
  if (rateLimited(`admin-users:${auth.user.id}`, 30, 60_000)) return fail(429, "rate_limited", "Too many requests");
  const { data: isAdmin } = await user.rpc("is_admin");
  if (isAdmin !== true) return fail(403, "forbidden", "Administrators only");

  const body = await req.json().catch(() => null);
  if (!body || typeof body !== "object") return fail(422, "validation", "Invalid request");
  const admin = adminClient();

  if (body.action === "create") {
    const name = String(body.full_name ?? "").trim();
    const email = body.email ? String(body.email).trim().toLowerCase() : null;
    const phone = normPhone(body.phone);
    const password = String(body.password ?? "");
    if (!name) return fail(422, "validation", "Name is required", "full_name");
    if (!email && !phone) return fail(422, "validation", "Add an email or a phone number");
    if (email && !EMAIL.test(email)) return fail(422, "validation", "Enter a valid email", "email");
    if (phone === "invalid") return fail(422, "validation", "Enter a valid Bangladesh mobile number", "phone");
    if (password.length < 8) return fail(422, "validation", "Password must be at least 8 characters", "password");
    const studios: string[] = Array.isArray(body.studio_ids) ? body.studio_ids.map(String) : [];
    const perms: string[] = Array.isArray(body.permissions) ? body.permissions.map(String) : [];
    if (!studios.every((s) => UUID.test(s))) return fail(422, "validation", "Invalid studio");
    if (!perms.every((p) => PERMS.has(p))) return fail(422, "validation", "Invalid permission");

    const { data: created, error } = await admin.auth.admin.createUser({
      email: email ?? undefined, phone: phone ?? undefined, password,
      email_confirm: !!email, phone_confirm: !!phone, user_metadata: { full_name: name },
    });
    if (error || !created.user) {
      const dup = /already|registered|exists/i.test(error?.message ?? "");
      return fail(dup ? 409 : 422, dup ? "conflict" : "validation", dup ? "That email or phone is already in use" : "Could not create the account");
    }
    const id = created.user.id;
    await admin.from("audit_logs").insert({ actor_id: auth.user.id, actor_role: "admin", action: "user_create", target: id, detail: "manager", sensitive: true });
    const r1 = await user.rpc("admin_set_role", { p_user: id, p_role: "manager" });
    if (r1.error) { await admin.auth.admin.deleteUser(id); return mapDbError(r1.error); }
    const r2 = await user.rpc("admin_set_manager_access", { p_user: id, p_studios: studios, p_permissions: perms });
    if (r2.error) { await admin.auth.admin.deleteUser(id); return mapDbError(r2.error); }
    return json(200, { user_id: id });
  }

  if (body.action === "update") {
    const id = String(body.user_id ?? "");
    if (!UUID.test(id)) return fail(422, "validation", "Invalid user");
    const patch: Record<string, unknown> = {};
    const meta: Record<string, unknown> = {};
    const prof: Record<string, unknown> = {};
    if (body.full_name != null) {
      const n = String(body.full_name).trim();
      if (!n) return fail(422, "validation", "Name is required", "full_name");
      meta.full_name = n; prof.full_name = n;
    }
    if (body.email != null && String(body.email).trim() !== "") {
      const e = String(body.email).trim().toLowerCase();
      if (!EMAIL.test(e)) return fail(422, "validation", "Enter a valid email", "email");
      patch.email = e; patch.email_confirm = true; prof.email = e;
    }
    if (body.phone != null && String(body.phone).trim() !== "") {
      const p = normPhone(body.phone);
      if (p === "invalid") return fail(422, "validation", "Enter a valid Bangladesh mobile number", "phone");
      patch.phone = p; patch.phone_confirm = true; prof.phone = p;
    }
    if (Object.keys(meta).length) patch.user_metadata = meta;
    if (Object.keys(patch).length) {
      const { error } = await admin.auth.admin.updateUserById(id, patch);
      if (error) return fail(409, "conflict", "That email or phone is already in use");
    }
    if (Object.keys(prof).length) {
      const { error } = await admin.from("profiles").update(prof).eq("id", id);
      if (error) return fail(409, "conflict", "That email or phone is already in use");
    }
    await admin.from("audit_logs").insert({ actor_id: auth.user.id, actor_role: "admin", action: "user_update", target: id,
      detail: Object.keys(prof).join(","), sensitive: true });
    return json(200, { ok: true });
  }
  return fail(422, "validation", "Unknown action");
});
