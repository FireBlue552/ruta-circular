// Ruta Circular · Aviso por correo cuando un reciclador acepta un pedido
// Lo llama recolector.html justo después de aceptar (con el JWT del reciclador).
// Envía: (1) al usuario, quién aceptó; (2) al reciclador, la confirmación con los detalles.
// Secretos: RESEND_API_KEY (obligatorio); SITE_URL, FROM_EMAIL (opcionales)
import { createClient } from "npm:@supabase/supabase-js@2";

const SITE_URL = (Deno.env.get("SITE_URL") ?? "https://fireblue552.github.io/ruta-circular").replace(/\/$/, "");
const FROM = Deno.env.get("FROM_EMAIL") ?? "Ruta Circular <onboarding@resend.dev>";
const ALLOWED_ORIGIN = Deno.env.get("ALLOWED_ORIGIN") ?? new URL(SITE_URL).origin;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function cors(req: Request) {
  const o = req.headers.get("origin") ?? "";
  return {
    "Access-Control-Allow-Origin": o === ALLOWED_ORIGIN ? o : ALLOWED_ORIGIN,
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
  };
}
const esc = (s: unknown) =>
  String(s ?? "").replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
const row = (k: string, v: string) => `<tr><td style="padding:3px 8px 3px 0">${k}</td><td><b>${v}</b></td></tr>`;
const wrap = (title: string, body: string, link: string, label: string) =>
  `<div style="font-family:Arial,sans-serif;max-width:480px;margin:auto;color:#1a2e22"><h2 style="color:#1F6B3A">${title}</h2>${body}
  <p style="margin-top:18px"><a href="${link}" style="display:inline-block;padding:12px 22px;border-radius:99px;background:#1F6B3A;color:#fff;text-decoration:none;font-weight:700">${label}</a></p></div>`;

Deno.serve(async (req) => {
  const h = { ...cors(req), "Content-Type": "application/json" };
  if (req.method === "OPTIONS") return new Response(null, { headers: h });
  if (req.method !== "POST") return new Response(JSON.stringify({ error: "method" }), { status: 405, headers: h });

  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer /i, "");
  const { data: u } = await admin.auth.getUser(jwt);
  if (!u?.user) return new Response(JSON.stringify({ error: "auth" }), { status: 401, headers: h });

  let pid = "";
  try { pid = String((await req.json()).pickup_id ?? ""); } catch (_) { /* vacío */ }
  if (!UUID.test(pid)) return new Response(JSON.stringify({ error: "pickup_id" }), { status: 400, headers: h });

  const key = Deno.env.get("RESEND_API_KEY");
  if (!key) return new Response(JSON.stringify({ sent: 0, reason: "email_not_configured" }), { headers: h });

  // Solo el reciclador que aceptó el pedido, y una sola vez
  const { data: rows, error } = await admin.rpc("prepare_accept_notification", { p_pickup: pid, p_collector: u.user.id });
  if (error || !rows?.length) return new Response(JSON.stringify({ sent: 0, reason: "nothing_to_notify" }), { headers: h });
  const p = rows[0];
  const when = `${esc(p.fecha)} · ${esc(p.hora)}`;

  const toUser = {
    to: p.requester_email,
    subject: `✅ ${p.collector_name} aceptó tu pedido ${p.code}`,
    html: wrap("✅ ¡Tu pedido fue aceptado!",
      `<p>Hola ${esc(p.requester_name)}, <b>${esc(p.collector_name)}</b> pasará por tus reciclables.</p><table style="font-size:14px">` +
      row("Pedido", esc(p.code)) + row("Reciclador", esc(p.collector_name)) + row("Vehículo", esc(p.vehicle)) +
      row("Celular", esc(p.phone)) + row("Cuándo", when) + row("Materiales", `${esc((p.materials ?? []).join(", "))} · ${esc(p.kg)} kg`) + `</table>`,
      SITE_URL + "/", "Ver mi pedido"),
  };
  const toCollector = {
    to: p.collector_email,
    subject: `✅ Aceptaste el pedido ${p.code} de ${p.requester_name || "un usuario"}`,
    html: wrap("✅ Pedido aceptado",
      `<p>Hola ${esc(p.collector_name)}, este pedido ya es tuyo.</p><table style="font-size:14px">` +
      row("Pedido", esc(p.code)) + row("Solicitante", esc(p.requester_name || "—")) + row("Dirección", esc(p.direccion)) +
      row("Cuándo", when) + row("Materiales", `${esc((p.materials ?? []).join(", "))} · ${esc(p.kg)} kg`) + `</table>`,
      SITE_URL + "/recolector.html", "Abrir mis recorridos"),
  };
  const results = await Promise.allSettled([toUser, toCollector].map(async (m) => {
    const r = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: { Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
      body: JSON.stringify({ from: FROM, to: [m.to], subject: m.subject, html: m.html }),
    });
    if (!r.ok) throw new Error(`resend ${r.status}`);
  }));
  const sent = results.filter((r) => r.status === "fulfilled").length;
  return new Response(JSON.stringify({ sent, failed: results.length - sent }), { headers: h });
});
