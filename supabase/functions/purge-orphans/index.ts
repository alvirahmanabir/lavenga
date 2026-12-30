// Scheduled (daily) or admin-invoked: deletes Cloudinary assets that are orphaned in media_assets.
import { adminClient, cors, fail, json, userClient } from "../_shared/http.ts";
import { destroyImage } from "../_shared/cloudinary.ts";

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  const cron = req.headers.get("x-cron-secret");
  if (!(cron && cron === Deno.env.get("CRON_SECRET"))) {
    const { data } = await userClient(req).auth.getUser();
    if (!data.user) return fail(401, "session_expired", "Sign in required");
    const { data: ok } = await userClient(req).rpc("is_admin");
    if (!ok) return fail(403, "forbidden", "Administrators only");
  }
  const admin = adminClient();
  const { data: rows } = await admin.from("media_assets").select("id,public_id")
    .not("orphaned_at", "is", null).lt("orphaned_at", new Date(Date.now() - 60 * 60 * 1000).toISOString()).limit(200);
  let removed = 0;
  for (const r of rows ?? []) {
    if (await destroyImage(r.public_id).catch(() => false)) { await admin.from("media_assets").delete().eq("id", r.id); removed++; }
  }
  return json(200, { removed });
});
