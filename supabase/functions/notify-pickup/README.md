# notify-pickup (Edge Function)

Envía un correo (Resend) a los recicladores aprobados que están a ≤ 8 km de una
solicitud nueva. Lo llama `index.html` justo después de crear la solicitud.

Secretos (Supabase → Edge Functions → Secrets):
- `RESEND_API_KEY` (obligatorio; se pega solo en el panel de Supabase)
- `SITE_URL` (opcional, por defecto https://fireblue552.github.io/ruta-circular)
- `FROM_EMAIL` (opcional, por defecto `Ruta Circular <onboarding@resend.dev>`)

El código desplegado está en Supabase; este archivo documenta cómo funciona.
Protecciones: exige sesión (JWT), solo avisa una vez por solicitud y solo si es del
usuario que llama, no incluye la dirección exacta y limita a 10 correos por solicitud.
