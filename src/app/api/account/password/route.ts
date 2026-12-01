import { NextResponse, type NextRequest } from "next/server";
import { cookies } from "next/headers";
import { z } from "zod";
import { randomUUID } from "node:crypto";
import { createSupabaseServerClient } from "@/lib/supabase/server";
import { createSupabaseServiceClient } from "@/lib/supabase/service";
import { safeRedirectPath } from "@/lib/redirect";
import { evaluatePasswordUpdate } from "@/lib/account-password-policy";

const passwordSchema = z.object({
  password: z.string().min(6, "Le mot de passe doit contenir au moins 6 caractères.").max(128),
  confirmation: z.string().min(6, "Le mot de passe doit contenir au moins 6 caractères.").max(128),
  next: z.string().max(2048).optional(),
}).refine((value) => value.password === value.confirmation, {
  path: ["confirmation"],
  message: "Les deux mots de passe ne correspondent pas.",
});
const RECOVERY_COOKIE = "adeio-password-recovery";
const PASSWORD_FLOW_COOKIE = "adeio-password-flow";
const PASSWORD_API_PATH = "/api/account/password";

function errorResponse(error: string, status: number, allowRecoveryResend = false) {
  return NextResponse.json({ error, allowRecoveryResend }, { status, headers: { "Cache-Control": "no-store" } });
}

function verificationFailure(stage: string, error: unknown, message: string) {
  const reference = randomUUID();
  const details = error && typeof error === "object" ? error as Record<string, unknown> : {};
  console.error("[account-password] verification_failed", {
    reference,
    stage,
    code: typeof details.code === "string" ? details.code : null,
    message: typeof details.message === "string" ? details.message : "Erreur inconnue",
    details: typeof details.details === "string" ? details.details : null,
    hint: typeof details.hint === "string" ? details.hint : null,
  });
  return errorResponse(`${message} (référence : ${reference})`, 503);
}

export async function POST(request: NextRequest) {
  const origin = request.headers.get("origin");
  if (origin && new URL(origin).host !== request.nextUrl.host) {
    return errorResponse("Origine de requête invalide.", 403);
  }
  if (!request.headers.get("content-type")?.toLowerCase().includes("application/json")) {
    return errorResponse("Format de requête invalide.", 415);
  }
  const payload = await request.json().catch(() => null);
  const parsed = passwordSchema.safeParse(payload);
  if (!parsed.success) return errorResponse(parsed.error.issues[0]?.message ?? "Mot de passe invalide.", 400);

  const supabase = await createSupabaseServerClient();
  if (!supabase) return errorResponse("Service non configuré.", 503);
  const { data: { user }, error: userError } = await supabase.auth.getUser();
  if (userError) return errorResponse("La session n’a pas pu être vérifiée. Réessayez ou demandez un nouveau lien de récupération.", 503);
  if (!user) return errorResponse("La session de vérification est absente ou expirée. Ouvrez un nouveau lien de récupération.", 401, true);

  const cookieStore = await cookies();
  const isRecoverySession = cookieStore.get(RECOVERY_COOKIE)?.value === "1";
  const passwordFlow = cookieStore.get(PASSWORD_FLOW_COOKIE)?.value;
  const [roleResult, profileResult] = await Promise.all([
    supabase.from("user_roles").select("role").eq("user_id", user.id),
    supabase.from("profiles").select("must_change_password").eq("user_id", user.id).maybeSingle(),
  ]);
  if (roleResult.error) return verificationFailure("user_roles", roleResult.error, "La vérification des autorisations a échoué. Contactez l’administration.");
  if (!roleResult.data?.length) return errorResponse("Aucun rôle ADEIO valide n’est associé à ce compte. Contactez l’administration.", 403);
  if (profileResult.error) return verificationFailure("profiles", profileResult.error, "La vérification du profil a échoué. Contactez l’administration.");
  if (!profileResult.data) return errorResponse("Aucun profil ADEIO valide n’est associé à ce compte. Contactez l’administration.", 409);
  const roles = roleResult.data.map((row) => row.role);
  const serviceClient = createSupabaseServiceClient();
  if (!serviceClient) return errorResponse("La finalisation sécurisée du compte est momentanément indisponible.", 503);

  let onboardingKind: string | null = null;
  let onboardingStatus: string | null = null;
  let memberStatus: string | null = null;
  let memberProfileCompletedAt: string | null = null;
  if (roles.includes("member")) {
    // Read the member's own row through the authenticated client. RLS explicitly
    // permits owner reads; the service role has no broad business-table grant.
    const { data: member, error: memberError } = await supabase
      .from("members")
      .select("status,profile_completed_at")
      .eq("user_id", user.id)
      .maybeSingle();
    if (memberError) return verificationFailure("members", memberError, "La vérification de la fiche membre a échoué. Contactez l’administration.");
    if (!member) return errorResponse("Aucune fiche membre valide n’est associée à ce compte. Contactez l’administration.", 409);
    memberStatus = member.status;
    memberProfileCompletedAt = member.profile_completed_at;
  }

  const needsOnboardingState = roles.includes("member")
    && profileResult.data.must_change_password
    && !isRecoverySession
    && (passwordFlow === "invitation" || passwordFlow === "signup" || passwordFlow === "reactivation");
  if (needsOnboardingState) {
    // The authenticated owner policy on member_onboarding is the intended read
    // path here; querying it with service_role can fail on missing table grants.
    const { data: onboarding, error: onboardingError } = await supabase
      .from("member_onboarding")
      .select("kind,status")
      .eq("user_id", user.id)
      .maybeSingle();
    if (onboardingError) return verificationFailure("member_onboarding", onboardingError, "La vérification technique du dossier d’adhésion a échoué. Contactez l’administration.");
    onboardingKind = onboarding?.kind ?? null;
    onboardingStatus = onboarding?.status ?? null;
  }

  const decision = evaluatePasswordUpdate({
    roles,
    mustChangePassword: profileResult.data.must_change_password,
    recoverySession: isRecoverySession,
    passwordFlow,
    onboarding: onboardingKind && onboardingStatus ? { kind: onboardingKind, status: onboardingStatus } : null,
    memberStatus,
    memberProfileCompletedAt,
  });
  if (!decision.allowed) {
    if (passwordFlow === "invitation" || passwordFlow === "signup") {
      return errorResponse("L’invitation n’est pas associée à un dossier de nouveau membre en attente. Contactez l’administration.", 403);
    }
    if (passwordFlow === "reactivation") {
      return errorResponse("Aucune procédure de réactivation valide n’est en attente pour ce compte. Contactez l’administration.", 403);
    }
    return errorResponse("Cette session ne provient pas d’une récupération de mot de passe. Connectez-vous et demandez un nouveau lien si nécessaire.", 403);
  }

  const isAdmin = roles.includes("admin") || roles.includes("super_admin");
  const fallback = isAdmin ? "/admin" : "/espace-membre";
  let postActivationFallback = fallback;
  if (decision.requiresMemberProfileCompletion && roles.includes("member")) {
    if (onboardingKind === "new_member" && onboardingStatus === "pending") {
      postActivationFallback = "/espace-membre/profil";
    } else if (memberProfileCompletedAt === null || memberStatus !== "active") {
      postActivationFallback = "/espace-membre/profil";
    }
  }
  const successfulFallback = decision.requiresMemberProfileCompletion ? postActivationFallback : fallback;
  let redirectTo = safeRedirectPath(parsed.data.next ?? null, request.url, successfulFallback);
  if (decision.requiresMemberProfileCompletion) {
    redirectTo = postActivationFallback;
  }
  const destinationPath = new URL(redirectTo, request.url).pathname;
  if (destinationPath === "/connexion" || destinationPath === "/mot-de-passe" || destinationPath.startsWith("/auth/") || (!isAdmin && destinationPath.startsWith("/admin"))) {
    redirectTo = successfulFallback;
  }

  const { error: passwordError } = await supabase.auth.updateUser({ password: parsed.data.password });
  if (passwordError) {
    const errorCode = "code" in passwordError ? passwordError.code : "";
    const message = errorCode === "same_password"
      ? "Choisissez un mot de passe différent de celui que vous utilisez actuellement."
      : errorCode === "weak_password"
        ? "Le mot de passe ne respecte pas les exigences de Supabase Auth. Il doit contenir au moins 6 caractères."
        : "Le mot de passe n’a pas pu être modifié. Réessayez ou demandez un nouveau lien si votre session a expiré.";
    return errorResponse(message, 400);
  }

  const { error: profileError } = await serviceClient.from("profiles").update({ must_change_password: false }).eq("user_id", user.id);
  if (profileError) return verificationFailure("profile_password_flag", profileError, "Le mot de passe a été mis à jour, mais la finalisation du compte a échoué. Contactez l’administration.");

  cookieStore.set(RECOVERY_COOKIE, "", {
    httpOnly: true,
    secure: process.env.NODE_ENV === "production",
    sameSite: "lax",
    path: PASSWORD_API_PATH,
    maxAge: 0,
  });
  cookieStore.set(PASSWORD_FLOW_COOKIE, "", {
    httpOnly: true,
    secure: process.env.NODE_ENV === "production",
    sameSite: "lax",
    path: PASSWORD_API_PATH,
    maxAge: 0,
  });
  return NextResponse.json({ ok: true, redirectTo }, { headers: { "Cache-Control": "no-store" } });
}
