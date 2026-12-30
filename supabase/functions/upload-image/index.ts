// POST multipart/form-data: file, entity_type (avatar|studio|space|banner|support), entity_id (uuid, optional for avatar)
// Flow: validate caller + permission + file -> upload to Cloudinary -> record URL/public_id in Supabase.
// If the DB write fails the new Cloudinary asset is deleted, so existing records are never corrupted.
import { adminClient, cors, env, fail, json, mapDbError, rateLimited, userClient } from "../_shared/http.ts";
import { destroyImage, uploadImage } from "../_shared/cloudinary.ts";

const MAX_BYTES = 5 * 1024 * 1024;
const ALLOWED = new Set(["image/jpeg", "image/png", "image/webp"]);
const MAGIC: Array<[string, number[]]> = [["image/jpeg", [0xff, 0xd8, 0xff]], ["image/png", [0x89, 0x50, 0x4e, 0x47]], ["image/webp", [0x52, 0x49, 0x46, 0x46]]];

function sniff(bytes: Uint8Array): string | null {
  for (const [mime, sig] of MAGIC) if (sig.every((b, i) => bytes[i] === b)) return mime;
  return null;
}
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return fail(405, "method_not_allowed", "Use POST");

  const user = userClient(req);
  const { data: auth } = await user.auth.getUser();
  if (!auth.user) return fail(401, "session_expired", "Sign in required");
  const uid = auth.user.id;
  if (rateLimited(`upload:${uid}`, 20, 60_000)) return fail(429, "rate_limited", "Too many uploads. Try again in a minute.");

  const { data: me } = await user.from("profiles").select("role,status").eq("id", uid).single();
  if (!me || me.status !== "active") return fail(403, "forbidden", "This account cannot upload images");

  let form: FormData;
  try { form = await req.formData(); } catch { return fail(422, "validation", "Expected multipart form data"); }
  const file = form.get("file");
  const type = String(form.get("entity_type") ?? "");
  let entityId = String(form.get("entity_id") ?? "");
  if (!(file instanceof File)) return fail(422, "validation", "Choose an image to upload", "file");
  if (!["avatar", "studio", "space", "banner", "support"].includes(type)) return fail(422, "validation", "Unknown upload type", "entity_type");
  if (file.size === 0 || file.size > MAX_BYTES) return fail(422, "validation", "Images must be under 5 MB", "file");
  if (!ALLOWED.has(file.type)) return fail(422, "validation", "Only JPEG, PNG or WebP images are allowed", "file");
  const head = new Uint8Array(await file.slice(0, 12).arrayBuffer());
  const real = sniff(head);
  if (!real || real !== file.type) return fail(422, "validation", "That file is not a valid image", "file");

  // ---- authorisation (server side; the UI check is only a convenience)
  const admin = adminClient();
  if (type === "avatar") {
    if (me.role !== "customer" && me.role !== "admin" && me.role !== "manager") return fail(403, "forbidden", "Not allowed");
    entityId = uid;                                   // you can only change your own avatar
  } else if (type === "support") {
    if (entityId && !UUID.test(entityId)) return fail(422, "validation", "Invalid ticket", "entity_id");
    if (entityId) {
      const { data } = await user.from("support_tickets").select("id").eq("id", entityId).maybeSingle();  // RLS decides visibility
      if (!data) return fail(403, "forbidden", "You cannot attach files to that ticket");
    }
  } else {
    if (!UUID.test(entityId)) return fail(422, "validation", "Missing target id", "entity_id");
    if (type === "studio" || type === "banner") {
      if (me.role !== "admin") return fail(403, "forbidden", "Administrators only");
    } else if (type === "space") {
      const { data: sp } = await admin.from("spaces").select("studio_id").eq("id", entityId).maybeSingle();
      if (!sp) return fail(404, "not_found", "Space not found");
      const { data: ok } = await user.rpc("staff_can", { s: sp.studio_id, p: "manage_spaces" });
      if (!ok) return fail(403, "forbidden", "You cannot edit this space");
    }
  }

  // ---- upload, then record. Roll back the Cloudinary asset if the DB write fails.
  let asset;
  try {
    asset = await uploadImage(file, `lavenga/${type}`);
  } catch (e) {
    console.error("upload failed", (e as Error).message);
    return fail(502, "upload_failed", "We could not upload that image. Please try again.");
  }
  const { data, error } = await admin.rpc("attach_media", {
    p_owner: uid, p_type: type, p_entity: entityId || null, p_public_id: asset.public_id, p_url: asset.secure_url,
    p_bytes: asset.bytes, p_format: asset.format, p_w: asset.width, p_h: asset.height, p_replace: true,
  });
  if (error) {
    await destroyImage(asset.public_id).catch(() => {});
    console.error("attach_media failed", error.message);
    return mapDbError(error);
  }
  // Replaced assets are marked orphaned in the DB; delete them from Cloudinary now (purge-orphans retries failures).
  for (const pid of (data?.replaced_public_ids ?? []) as string[]) {
    if (await destroyImage(pid).catch(() => false)) await admin.from("media_assets").delete().eq("public_id", pid);
  }
  return json(200, { url: asset.secure_url, public_id: asset.public_id, width: asset.width, height: asset.height });
});
