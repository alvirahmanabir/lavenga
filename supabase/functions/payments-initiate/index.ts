// POST {booking_id, kind: advance|full|balance, method?}  -> {gateway_url, payment_id}
// The amount is computed inside the init_payment RPC. Nothing the client sends can change it.
import { adminClient, cors, env, fail, json, mapDbError, rateLimited, userClient } from "../_shared/http.ts";

const BASE = Deno.env.get("SSLCOMMERZ_LIVE") === "true" ? "https://securepay.sslcommerz.com" : "https://sandbox.sslcommerz.com";

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return fail(405, "method_not_allowed", "Use POST");
  const user = userClient(req);
  const { data: auth } = await user.auth.getUser();
  if (!auth.user) return fail(401, "session_expired", "Sign in required");
  if (rateLimited(`pay:${auth.user.id}`, 10, 60_000)) return fail(429, "rate_limited", "Too many attempts");

  const body = await req.json().catch(() => ({}));
  if (!["advance", "full", "balance"].includes(body.kind)) return fail(422, "validation", "Invalid payment type", "kind");
  const { data: init, error } = await user.rpc("init_payment", { p_booking: body.booking_id, p_kind: body.kind, p_method: body.method ?? null });
  if (error) return mapDbError(error);

  const fnBase = `${env("SUPABASE_URL")}/functions/v1`;
  const { data: prof } = await adminClient().from("profiles").select("full_name,email,phone").eq("id", auth.user.id).single();
  const form = new URLSearchParams({
    store_id: env("SSLCOMMERZ_STORE_ID"), store_passwd: env("SSLCOMMERZ_STORE_PASSWORD"),
    total_amount: (Number(init.amount) / 100).toFixed(2), currency: "BDT", tran_id: init.tran_id,
    success_url: `${fnBase}/payments-ipn/return?r=success&p=${init.payment_id}&b=${body.booking_id}`,
    fail_url: `${fnBase}/payments-ipn/return?r=fail&p=${init.payment_id}&b=${body.booking_id}`,
    cancel_url: `${fnBase}/payments-ipn/return?r=cancel&p=${init.payment_id}&b=${body.booking_id}`,
    ipn_url: `${fnBase}/payments-ipn`,
    cus_name: prof?.full_name ?? "Customer", cus_email: prof?.email ?? "customer@lavenga.app", cus_phone: prof?.phone ?? "01700000000",
    cus_add1: "Dhaka", cus_city: "Dhaka", cus_country: "Bangladesh", shipping_method: "NO",
    product_name: "Studio booking", product_category: "Service", product_profile: "non-physical-goods",
  });
  const res = await fetch(`${BASE}/gwprocess/v4/api.php`, { method: "POST", body: form });
  const gw = await res.json().catch(() => ({}));
  if (!res.ok || gw.status !== "SUCCESS" || !gw.GatewayPageURL) {
    console.error("sslcommerz init failed", gw.failedreason);
    await adminClient().rpc("record_gateway_result", { p_tran_id: init.tran_id, p_val_id: null, p_amount: 0, p_currency: "BDT", p_valid: false, p_payload: { init_failed: true } });
    return fail(502, "gateway_unavailable", "The payment gateway is unavailable. Please try again.");
  }
  return json(200, { gateway_url: gw.GatewayPageURL, payment_id: init.payment_id });
});
