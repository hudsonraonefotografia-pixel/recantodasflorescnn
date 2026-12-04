// Vercel Cron: faz uma consulta leve no Supabase todos os dias para que o
// projeto do plano gratuito nao seja pausado por inatividade (7 dias).
export default async function handler(req, res) {
  const cronSecret = process.env.CRON_SECRET;
  if (cronSecret && req.headers.authorization !== `Bearer ${cronSecret}`) {
    return res.status(401).json({ ok: false, error: "unauthorized" });
  }

  const url = process.env.SUPABASE_URL || process.env.VITE_SUPABASE_URL;
  const key =
    process.env.SUPABASE_ANON_KEY ||
    process.env.VITE_SUPABASE_PUBLISHABLE_KEY ||
    process.env.VITE_SUPABASE_ANON_KEY;

  if (!url || !key) {
    return res.status(500).json({ ok: false, error: "Supabase env vars missing" });
  }

  try {
    const response = await fetch(`${url}/rest/v1/produtos?select=id&limit=1`, {
      headers: { apikey: key, Authorization: `Bearer ${key}` },
    });
    return res
      .status(response.ok ? 200 : 502)
      .json({ ok: response.ok, status: response.status, at: new Date().toISOString() });
  } catch (err) {
    return res.status(502).json({ ok: false, error: String(err) });
  }
}
