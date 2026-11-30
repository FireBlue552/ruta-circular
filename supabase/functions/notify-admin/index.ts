// Ruta Circular · Aviso al administrador cuando alguien se postula como reciclador
// Lo llama recolector.html justo después de enviar el formulario (con el JWT del usuario).
// Secretos: RESEND_API_KEY (obligatorio); SITE_URL, FROM_EMAIL (opcionales)
import { createClient } from "npm:@supabase/supabase-js@2";

const SITE_URL = (Deno.env.get("SITE_URL") ?? "https://fireblue552.github.io/ruta-circular").replace(/\/$/, "");
const FROM = Deno.env.get("FROM_EMAIL") ?? "Ruta Circular <onboarding@resend.dev>";
const ALLOWED_ORIGIN = Deno.env.get("ALLOWED_ORIGIN") ?? new URL(SITE_URL).origin;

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

function html(p: any) {
  const base = `${SITE_URL}/admin.html?user=${p.uid}`;
  const btn = (label: string, url: string, bg: string, fg: string, border = "transparent") =>
    `<a href="${url}" style="display:inline-block;padding:12px 22px;border-radius:99px;background:${bg};color:${fg};border:1.5px solid ${border};text-decoration:none;font-weight:700;margin:4px">${label}</a>`;
  return `<div style="font-family:Arial,sans-serif;max-width:480px;margin:auto;color:#1a2e22">
  <h2 style="color:#1F6B3A">🚚 Nueva solicitud de reciclador</h2>
  <table style="width:100%;border-collapse:collapse;font-size:14px">
    <tr><td>Nombre</td><td><b>${esc(p.full_name)}</b></td></tr>
    <tr><td>Celular</td><td><b>${esc(p.phone)}</b></td></tr>
    <tr><td>Vehículo</td><td><b>${esc(p.vehicle)}</b></td></tr>
    <tr><td>Localidad</td><td><b>${esc(p.zone)}</b></td></tr>
    <tr><td>Materiales</td><td><b>${esc((p.materials ?? []).join(", "))}</b></td></tr>
    <tr><td>Experiencia</td><td>${esc(p.experience || "—")}</td></tr>
  </table>
  <p style="margin-top:18px">${btn("✓ Aprobar", base + "&accion=aprobar", "#1F6B3A", "#fff")}${btn("Rechazar", base + "&accion=rechazar", "#fff", "#c0392b", "#f5c6cb")}</p>
  <p style="font-size:12px;color:#6b7c72">Los botones abren el panel de administrador. Debes iniciar sesión con tu cuenta de administrador y confirmar.</p>
</div>`;
}

Deno.serve(async (req) => {
  const h = { ...cors(req), "Content-Type": "application/json" };
  if (req.method === "OPTIONS") return new Response(null, { headers: h });
  if (req.method !== "POST") return new Response(JSON.stringify({ error: "method" }), { status: 405, headers: h });

  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer /i, "");
  const { data: u } = await admin.auth.getUser(jwt);
  if (!u?.user) return new Response(JSON.stringify({ error: "auth" }), { status: 401, headers: h });

  const key = Deno.env.get("RESEND_API_KEY");
  if (!key) return new Response(JSON.stringify({ sent: 0, reason: "email_not_configured" }), { headers: h });

  // Avisa una sola vez por solicitud y solo sobre la solicitud de quien llama
  const { data: rows, error: e1 } = await admin.rpc("prepare_admin_notification", { p_user: u.user.id });
  if (e1 || !rows?.length) return new Response(JSON.stringify({ sent: 0, reason: "nothing_to_notify" }), { headers: h });
  const { data: admins } = await admin.rpc("admin_emails");
  if (!admins?.length) return new Response(JSON.stringify({ sent: 0, reason: "no_admins" }), { headers: h });

  const p = rows[0];
  const results = await Promise.allSettled(admins.map(async (a: any) => {
    const r = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: { Authorization: `Bearer ${key}`, "Content-Type": "application/json" },
      body: JSON.stringify({ from: FROM, to: [a.email], subject: `🚚 Nueva solicitud de reciclador: ${p.full_name}`, html: html(p) }),
    });
    if (!r.ok) throw new Error(`resend ${r.status}`);
  }));
  const sent = results.filter((r) => r.status === "fulfilled").length;
  return new Response(JSON.stringify({ sent, failed: results.length - sent }), { headers: h });
});
