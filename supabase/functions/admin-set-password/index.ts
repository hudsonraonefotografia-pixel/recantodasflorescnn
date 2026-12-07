// Admin define uma nova senha para outro usuário.
// Só funciona para quem tem o papel "admin" em user_roles.
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.97.0";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: corsHeaders });
  if (req.method !== "POST") return json({ error: "Método não permitido" }, 405);

  try {
    const supabaseAdmin = createClient(
      Deno.env.get("SUPABASE_URL")!,
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!,
    );

    const token = (req.headers.get("Authorization") || "").replace("Bearer ", "");
    if (!token) return json({ error: "Não autorizado" }, 401);
    const { data: { user: caller } } = await supabaseAdmin.auth.getUser(token);
    if (!caller) return json({ error: "Não autorizado" }, 401);

    const { data: roleData } = await supabaseAdmin
      .from("user_roles")
      .select("role")
      .eq("user_id", caller.id)
      .eq("role", "admin");
    if (!roleData || roleData.length === 0) return json({ error: "Acesso negado" }, 403);

    const { user_id, password } = await req.json();
    if (!user_id || typeof user_id !== "string") return json({ error: "user_id obrigatório" }, 400);
    if (typeof password !== "string" || password.length < 6) {
      return json({ error: "A senha precisa ter pelo menos 6 caracteres" }, 400);
    }

    const { data, error } = await supabaseAdmin.auth.admin.updateUserById(user_id, { password });
    if (error || !data?.user) return json({ error: error?.message || "Usuário não encontrado" }, 400);

    return json({ ok: true, email: data.user.email });
  } catch (err: any) {
    return json({ error: err?.message || "Erro inesperado" }, 400);
  }
});
