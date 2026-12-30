// SSLCommerz callbacks. Public endpoint (verify_jwt = false), signature-less by design: we trust ONLY the
// result of the gateway's Order Validation API, never the posted fields or the browser redirect.
import { adminClient, env, json } from "../_shared/http.ts";

const BASE = Deno.env.get("SSLCOMMERZ_LIVE") === "true" ? "https://securepay.sslcommerz.com" : "https://sandbox.sslcommerz.com";

async function validate(valId: string) {
  const q = new URLSearchParams({ val_id: valId, store_id: env("SSLCOMMERZ_STORE_ID"), store_passwd: env("SSLCOMMERZ_STORE_PASSWORD"), format: "json" });
  const res = await fetch(`${BASE}/validator/api/validationserverAPI.php?${q}`);
  return res.ok ? await res.json() : null;
}

Deno.serve(async (req) => {
  const url = new URL(req.url);
  // Browser return: never changes state, only deep-links back into the app.
  if (url.pathname.endsWith("/return")) {
    const app = Deno.env.get("APP_DEEP_LINK") ?? "lavenga://pay";
    const b = url.searchParams.get("b") ?? "", p = url.searchParams.get("p") ?? "";
    return Response.redirect(`${app}/${encodeURIComponent(b)}/processing?p=${encodeURIComponent(p)}`, 302);
  }
  if (req.method !== "POST") return json(405, { error: "method_not_allowed" });
  const form = await req.formData().catch(() => null);
  const tranId = String(form?.get("tran_id") ?? ""), valId = String(form?.get("val_id") ?? "");
  if (!tranId) return json(200, { ok: true });          // ignore junk, never leak details
  const admin = adminClient();
  let result = valId ? await validate(valId) : null;
  const valid = !!result && ["VALID", "VALIDATED"].includes(result.status) && result.tran_id === tranId;
  const amountPaisa = result ? Math.round(parseFloat(result.currency_amount ?? result.amount ?? "0") * 100) : 0;
  const { error } = await admin.rpc("record_gateway_result", {
    p_tran_id: tranId, p_val_id: valId || null, p_amount: amountPaisa, p_currency: result?.currency_type ?? "BDT",
    p_valid: valid, p_payload: result ?? { unvalidated: true },
  });
  if (error) console.error("record_gateway_result", error.code);
  return json(200, { ok: true });
});
