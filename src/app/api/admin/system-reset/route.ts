import { NextResponse } from "next/server";
import { z } from "zod";
import { getResetAuthStatus, getSignedInUser } from "@/lib/auth";
import {
  analyzeSystemReset,
  exportSystemResetCsv,
  type ResetExportKind,
  executeSystemReset,
  getLatestResetRun,
  getResetControlStatus,
  getResetRuntimeStatus,
  RESET_CONFIRMATION_PHRASE,
  validateSystemResetStart,
  validateSystemResetResume,
} from "@/lib/admin/system-reset";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const executeSchema = z.object({
  action: z.enum(["execute", "resume"]),
  fingerprint: z.string().regex(/^[a-f0-9]{64}$/).optional(),
  analysisToken: z.string().min(20).max(2048),
  runId: z.string().uuid().optional(),
  password: z.string().min(1).max(256),
  confirmationPhrase: z.string().max(100),
  finalConfirmation: z.literal(true),
}).superRefine((value, context) => {
  if (value.action === "execute" && (!value.fingerprint || value.runId)) {
    context.addIssue({ code: "custom", message: "Analyse préalable requise." });
  }
  if (value.action === "resume" && (!value.runId || !value.fingerprint)) {
    context.addIssue({ code: "custom", message: "Analyse fraîche et identifiant de reprise requis." });
  }
});

const preflightSchema = z.object({
  action: z.literal("preflight"),
  fingerprint: z.string().regex(/^[a-f0-9]{64}$/),
  analysisToken: z.string().min(20).max(2048),
  runId: z.string().uuid().optional(),
  password: z.string().min(1).max(256),
  confirmationPhrase: z.literal(RESET_CONFIRMATION_PHRASE),
  finalConfirmation: z.literal(true),
});

function json(data: unknown, status = 200) {
  return NextResponse.json(data, { status, headers: { "Cache-Control": "no-store, max-age=0" } });
}

async function signedInSuperAdmin() {
  const { supabase, user, roles } = await getSignedInUser();
  if (!supabase || !user) return { response: json({ error: "Connexion requise." }, 401) };
  if (!roles.includes("super_admin")) return { response: json({ error: "Accès réservé au Super Admin." }, 403) };
  return { supabase, user };
}

async function authorizedSuperAdmin() {
  const identity = await signedInSuperAdmin();
  if ("response" in identity) return identity;
  const security = await getResetAuthStatus(identity.supabase, identity.user.id);
  if (!security.mfaVerified) return { response: json({ error: "La vérification MFA est requise.", code: "RESET_MFA_REQUIRED" }, 403) };
  if (!security.reauthenticationRecent) return { response: json({ error: "Réauthentification requise : la dernière connexion est trop ancienne.", code: "RESET_REAUTHENTICATION_REQUIRED" }, 403) };
  return identity;
}

export async function GET(request: Request) {
  const exportKind = new URL(request.url).searchParams.get("export");
  if (exportKind) {
    const auth = await authorizedSuperAdmin();
    if ("response" in auth) return auth.response;
    if (!["operations", "contributions", "members", "reports"].includes(exportKind)) return json({ error: "Type d’export inconnu." }, 400);
    try {
      const csv = await exportSystemResetCsv(exportKind as ResetExportKind, auth.user.id);
      const date = new Date().toISOString().slice(0, 10);
      return new NextResponse(`\uFEFF${csv}`, { headers: {
        "Content-Type": "text/csv; charset=utf-8",
        "Content-Disposition": `attachment; filename="adeio-${exportKind}-${date}.csv"`,
        "Cache-Control": "no-store, max-age=0",
      } });
    } catch (error) {
      const detail = error instanceof Error ? error.message : "RESET_EXPORT_FAILED";
      return json({ error: "L’export CSV n’a pas pu être préparé.", detail }, 503);
    }
  }
  const auth = await signedInSuperAdmin();
  if ("response" in auth) return auth.response;
  const runtimeStatus = getResetRuntimeStatus();
  try {
    const [control, security] = await Promise.all([
      getResetControlStatus(),
      getResetAuthStatus(auth.supabase, auth.user.id),
    ]);
    if (!security.mfaVerified || !security.reauthenticationRecent || !runtimeStatus.enabled) {
      return json({ runtime: runtimeStatus, control, security: { ...security, superAdminIdentified: true }, run: null });
    }
    const result = await getLatestResetRun(auth.user.id);
    return json({ ...result, control, security: { ...security, superAdminIdentified: true } });
  } catch {
    return json({ error: "L’état du réglage ou du suivi de réinitialisation est indisponible.", runtime: runtimeStatus, control: null, security: null }, 503);
  }
}

export async function POST(request: Request) {
  const auth = await authorizedSuperAdmin();
  if ("response" in auth) return auth.response;
  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return json({ error: "La demande est invalide." }, 400);
  }

  if (typeof body === "object" && body !== null && "action" in body && body.action === "lock-permanently") {
    const { error } = await auth.supabase.rpc("lock_adeio_system_reset_permanently");
    if (error) {
      const code = error.message.includes("RESET_OPERATION_ACTIVE") ? "RESET_OPERATION_ACTIVE" : "RESET_LOCK_PERMANENT_FAILED";
      const message = code === "RESET_OPERATION_ACTIVE"
        ? "Terminez ou reprenez d’abord l’opération active avant de verrouiller définitivement la réinitialisation."
        : "Le verrou définitif n’a pas pu être posé.";
      return json({ error: message, code }, 409);
    }
    try {
      return json({ control: await getResetControlStatus(), message: "La réinitialisation est verrouillée définitivement depuis l’interface." });
    } catch {
      return json({ error: "Le verrou a été demandé, mais son état ne peut pas être relu." }, 503);
    }
  }

  const runtimeStatus = getResetRuntimeStatus();
  if (!runtimeStatus.enabled) return json({ error: runtimeStatus.message, code: "RESET_ENVIRONMENT_BLOCKED" }, 409);

  if (typeof body === "object" && body !== null && "action" in body && body.action === "analyze") {
    try {
      const result = await analyzeSystemReset(auth.user.id);
      return json({ runtime: runtimeStatus, ...result });
    } catch (error) {
      const code = error instanceof Error ? error.message : "RESET_ANALYSIS_FAILED";
      const status = code === "RESET_SOLE_SUPER_ADMIN_CHECK_FAILED" ? 409 : 503;
      return json({ error: analysisErrorMessage(code), code, technicalDetail: code }, status);
    }
  }

  if (typeof body === "object" && body !== null && "action" in body && body.action === "preflight") {
    const parsed = preflightSchema.safeParse(body);
    if (!parsed.success) return json({ error: "Saisissez la phrase exacte, le mot de passe et cochez la confirmation finale." }, 400);
    try {
      const result = parsed.data.runId
        ? await validateSystemResetResume({
            actorId: auth.user.id,
            password: parsed.data.password,
            fingerprint: parsed.data.fingerprint,
            analysisToken: parsed.data.analysisToken,
            runId: parsed.data.runId,
          })
        : await validateSystemResetStart({
            actorId: auth.user.id,
            password: parsed.data.password,
            fingerprint: parsed.data.fingerprint,
            analysisToken: parsed.data.analysisToken,
          });
      return json({ preflight: { ...result, reauthenticationVerified: true, mfaVerified: true } });
    } catch (error) {
      const code = error instanceof Error ? error.message : "RESET_PREFLIGHT_FAILED";
      return json({ error: executionErrorMessage(code), code }, executionErrorStatus(code));
    }
  }

  const parsed = executeSchema.safeParse(body);
  if (!parsed.success) return json({ error: "Une analyse signée de moins de trois minutes, le mot de passe, la phrase exacte et la confirmation finale sont requis. Pour une reprise, l’identifiant de l’opération est également requis." }, 400);
  if (parsed.data.confirmationPhrase !== RESET_CONFIRMATION_PHRASE) {
    return json({ error: `Saisissez exactement « ${RESET_CONFIRMATION_PHRASE} » pour confirmer.` }, 400);
  }

  try {
    const { action, fingerprint, runId, password, confirmationPhrase, finalConfirmation } = parsed.data;
    const result = await executeSystemReset({
      actorId: auth.user.id,
      password,
      confirmationPhrase,
      finalConfirmation,
      analysisToken: parsed.data.analysisToken,
      ...(action === "execute" && fingerprint ? { fingerprint } : {}),
      ...(action === "resume" && runId && fingerprint ? { runId, fingerprint } : {}),
    });
    return json({ runtime: runtimeStatus, ...result });
  } catch (error) {
    const code = error instanceof Error ? error.message : "RESET_OPERATION_FAILED";
    return json({ error: executionErrorMessage(code), code }, executionErrorStatus(code));
  }
}

function analysisErrorMessage(code: string) {
  if (code === "RESET_PERMANENTLY_LOCKED") return "La réinitialisation est verrouillée définitivement; seule une modification directe en base peut la réactiver.";
  if (code === "RESET_SERVICE_UNAVAILABLE") return "Le client Supabase serveur n’est pas configuré dans cet environnement.";
  if (code === "RESET_ENVIRONMENT_BLOCKED") return "La cible Supabase n’est pas autorisée pour cette fonctionnalité.";
  if (code === "RESET_AUTH_INVENTORY_TOO_LARGE") return "L’inventaire Auth dépasse la limite de pagination prévue ; aucune donnée n’a été modifiée.";
  if (code === "RESET_STORAGE_PATH_INVALID") return "Un chemin Storage non valide a été rencontré. Aucune donnée n’a été modifiée.";
  if (code.startsWith("RESET_COUNT_UNAVAILABLE:")) {
    return `Impossible de compter la table concernée (${code.slice("RESET_COUNT_UNAVAILABLE:".length)}). Aucune donnée n’a été modifiée.`;
  }
  if (code.startsWith("RESET_AUTH_INVENTORY_UNAVAILABLE:")) return "La liste des comptes Auth est inaccessible. Vérifiez la clé serveur Supabase et les droits Admin Auth.";
  if (code.startsWith("RESET_TABLE_INVENTORY_UNAVAILABLE:")) return `L’inventaire SQL est incomplet : ${code.slice("RESET_TABLE_INVENTORY_UNAVAILABLE:".length)}. Aucune donnée n’a été modifiée.`;
  if (code.startsWith("RESET_BUCKET_INVENTORY_UNAVAILABLE:") || code.startsWith("RESET_STORAGE_INVENTORY_UNAVAILABLE:")) return "L’inventaire Storage a échoué. Vérifiez la clé serveur et l’accès aux buckets.";
  if (code === "RESET_SOLE_SUPER_ADMIN_CHECK_FAILED") return "Le compte connecté n’est pas l’unique Super Admin identifié. L’analyse a été bloquée.";
  if (code === "RESET_UNCLASSIFIED_STORAGE_BUCKET") return "Un bucket Storage inattendu existe. Il faut le classer avant de poursuivre.";
  if (code === "RESET_STORAGE_INVENTORY_UNAVAILABLE" || code === "RESET_BUCKET_INVENTORY_UNAVAILABLE") return "L’inventaire Storage n’a pas pu être terminé.";
  if (code === "RESET_AUTH_INVENTORY_UNAVAILABLE") return "L’inventaire Auth n’a pas pu être terminé.";
  if (code === "RESET_UNCLASSIFIED_DATA_TABLES") return "Des tables contenant des données ne sont pas classées pour cette opération. Rien n’a été supprimé ; faites vérifier le schéma avant de continuer.";
  if (code === "RESET_TABLE_INVENTORY_UNAVAILABLE") return "L’inventaire des tables n’a pas pu être vérifié. Aucune suppression ne peut commencer.";
  return "L’analyse n’a pas pu être terminée. Aucune donnée n’a été modifiée.";
}

function executionErrorStatus(code: string) {
  if (code.startsWith("RESET_DATABASE_PHASE_FAILED:")) return 503;
  if (code === "RESET_ENVIRONMENT_BLOCKED") return 409;
  if (code === "RESET_REAUTHENTICATION_FAILED") return 403;
  if (code === "RESET_CONFIRMATION_REQUIRED" || code === "RESET_ANALYSIS_REQUIRED" || code === "RESET_ANALYSIS_STALE") return 400;
  if (code === "RESET_RUN_RESUME_FAILED") return 409;
  if (code === "RESET_ALREADY_RUNNING") return 409;
  if (code === "RESET_RESUME_REQUIRED") return 409;
  if (code === "RESET_RUN_CREATE_FAILED" || code === "RESET_PROGRESS_WRITE_FAILED") return 503;
  if (code === "RESET_PREFLIGHT_STATE_UNAVAILABLE") return 503;
  if (code === "RESET_PERMANENTLY_LOCKED") return 409;
  if (code === "RESET_OPERATION_ACTIVE") return 409;
  return 500;
}

function executionErrorMessage(code: string) {
  if (code === "RESET_ENVIRONMENT_BLOCKED") return "Cette cible n’est pas autorisée pour la réinitialisation.";
  if (code === "RESET_REAUTHENTICATION_FAILED") return "Le mot de passe n’a pas pu être vérifié. Aucune suppression n’a commencé.";
  if (code === "RESET_CONFIRMATION_REQUIRED") return "La phrase, le mot de passe et la confirmation finale sont tous requis.";
  if (code === "RESET_PREFLIGHT_STATE_UNAVAILABLE") return "L’état du verrou et des opérations ne peut pas être vérifié. La réinitialisation reste bloquée.";
  if (code === "RESET_ANALYSIS_REQUIRED") return "L’analyse doit être lancée avant la réinitialisation.";
  if (code === "RESET_ANALYSIS_STALE") return "Les données ont changé depuis l’analyse. Relancez l’analyse avant de confirmer.";
  if (code === "RESET_ALREADY_RUNNING") return "Une réinitialisation est déjà en cours. Attendez ou reprenez l’opération existante.";
  if (code === "RESET_RESUME_REQUIRED") return "Une opération interrompue existe déjà. Reprenez l’opération affichée au lieu d’en créer une nouvelle.";
  if (code === "RESET_RUN_CREATE_FAILED") return "Le suivi durable n’a pas pu être démarré. Aucune suppression n’a commencé.";
  if (code === "RESET_RUN_RESUME_FAILED") return "L’opération interrompue ne peut pas être reprise pour le moment.";
  if (code === "RESET_LOCK_LOST") return "Le verrou de sécurité a expiré ou a été perdu. Aucun autre lot ne sera lancé ; reprenez après vérification de l’état enregistré.";
  if (code === "RESET_PROTECTED_BUCKET_TARGET_REJECTED") return "Un fichier officiel a été rejeté des cibles de suppression. L’opération est arrêtée.";
  if (code === "RESET_PERMANENTLY_LOCKED") return "La réinitialisation est verrouillée définitivement. Seule une modification directe en base peut la réactiver.";
  if (code === "RESET_OPERATION_ACTIVE") return "Terminez ou reprenez d’abord l’opération active avant de verrouiller définitivement la réinitialisation.";
  return "La réinitialisation n’est pas terminée. Le suivi conserve l’état partiel et permet une reprise après correction.";
}
