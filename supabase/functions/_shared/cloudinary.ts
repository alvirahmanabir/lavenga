import { env } from "./http.ts";

async function sha1Hex(input: string): Promise<string> {
  const buf = await crypto.subtle.digest("SHA-1", new TextEncoder().encode(input));
  return [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/** Cloudinary signature: sha1 of sorted "k=v&k=v" + api_secret (api_key, file, resource_type excluded). */
export async function sign(params: Record<string, string | number>): Promise<string> {
  const toSign = Object.keys(params).sort().map((k) => `${k}=${params[k]}`).join("&");
  return sha1Hex(toSign + env("CLOUDINARY_API_SECRET"));
}

export interface CloudinaryAsset {
  public_id: string; secure_url: string; bytes: number; format: string; width: number; height: number;
}

export async function uploadImage(file: Blob, folder: string): Promise<CloudinaryAsset> {
  const timestamp = Math.floor(Date.now() / 1000);
  const params = { folder, timestamp, overwrite: "false" };
  const signature = await sign(params);
  const form = new FormData();
  form.append("file", file);
  form.append("api_key", env("CLOUDINARY_API_KEY"));
  form.append("timestamp", String(timestamp));
  form.append("folder", folder);
  form.append("overwrite", "false");
  form.append("signature", signature);
  const res = await fetch(`https://api.cloudinary.com/v1_1/${env("CLOUDINARY_CLOUD_NAME")}/image/upload`, { method: "POST", body: form });
  const body = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(`cloudinary_upload_failed: ${body?.error?.message ?? res.status}`);
  return body as CloudinaryAsset;
}

export async function destroyImage(publicId: string): Promise<boolean> {
  const timestamp = Math.floor(Date.now() / 1000);
  const params = { public_id: publicId, timestamp, invalidate: "true" };
  const signature = await sign(params);
  const form = new FormData();
  form.append("public_id", publicId);
  form.append("api_key", env("CLOUDINARY_API_KEY"));
  form.append("timestamp", String(timestamp));
  form.append("invalidate", "true");
  form.append("signature", signature);
  const res = await fetch(`https://api.cloudinary.com/v1_1/${env("CLOUDINARY_CLOUD_NAME")}/image/destroy`, { method: "POST", body: form });
  const body = await res.json().catch(() => ({}));
  return res.ok && (body.result === "ok" || body.result === "not found");
}
