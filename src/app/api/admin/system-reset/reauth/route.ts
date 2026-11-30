import { createServerClient, type CookieOptions } from "@supabase/ssr";
import { createClient } from "@supabase/supabase-js";
import { NextResponse, type NextRequest } from "next/server";
import { getResetAuthStatus } from "@/lib/auth";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

type CookieToSet = { name: string; value: string; options: CookieOptions };

function json(body: unknown, status = 200, cookies: CookieToSet[] = []) {
  const response = NextResponse.json(body, {
    status,
    headers: { "Cache-Control": "no-store, max-age=0" },
  });
  for (const cookie of cookies) response.cookies.set(cookie.name, cookie.value, cookie.options);
  return response;
}

export async function POST(request: NextRequest) {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key = process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY;
  if (!url || !key) return json({ error: "La connexion sécurisée est indisponible." }, 503);

  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return json({ error: "La session renouvelée est invalide." }, 400);
  }
  if (typeof body !== "object" || body === null || !("accessToken" in body) || !("refreshToken" in body)
    || typeof body.accessToken !== "string" || body.accessToken.length < 20 || body.accessToken.length > 8192
    || typeof body.refreshToken !== "string" || body.refreshToken.length < 20 || body.refreshToken.length > 2048) {
    return json({ error: "La session renouvelée est incomplète." }, 400);
  }

  const verifier = createClient(url, key, {
    auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false },
    global: { headers: { Authorization: `Bearer ${body.accessToken}` } },
  });
  const { data: userData, error: userError } = await verifier.auth.getUser(body.accessToken);
  if (userError || !userData.user) return json({ error: "La session réauthentifiée n’a pas pu être vérifiée." }, 401);

  const { data: roleRows, error: roleError } = await verifier
    .from("user_roles")
    .select("role")
    .eq("user_id", userData.user.id);
  if (roleError) return json({ error: "Le rôle du compte réauthentifié n’a pas pu être vérifié." }, 503);
  if (!roleRows?.some((row) => row.role === "super_admin")) {
    return json({ error: "La session réauthentifiée n’appartient pas au Super Admin." }, 403);
  }

  const cookiesToSet: CookieToSet[] = [];
  const supabase = createServerClient(url, key, {
    cookies: {
      getAll: () => request.cookies.getAll(),
      setAll: (cookies: CookieToSet[]) => cookiesToSet.push(...cookies),
    },
  });
  const { error: sessionError } = await supabase.auth.setSession({
    access_token: body.accessToken,
    refresh_token: body.refreshToken,
  });
  if (sessionError) return json({ error: "La session réauthentifiée n’a pas pu être synchronisée avec le serveur." }, 401, cookiesToSet);

  const { data: verifiedUser, error: verifiedUserError } = await supabase.auth.getUser();
  if (verifiedUserError || verifiedUser.user?.id !== userData.user.id) {
    return json({ error: "L’identité Super Admin de la session ne correspond pas." }, 401, cookiesToSet);
  }

  const security = await getResetAuthStatus(supabase, verifiedUser.user.id);
  const passed = security.mfaVerified && security.reauthenticationRecent;
  return json({
    security,
    error: passed ? null : !security.mfaVerified
      ? "La vérification MFA n’est pas terminée."
      : "Le jeton reçu ne contient pas une authentification récente vérifiable.",
  }, passed ? 200 : 403, cookiesToSet);
}
