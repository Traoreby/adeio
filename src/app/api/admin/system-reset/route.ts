import { NextResponse } from "next/server";
import { z } from "zod";
import { getSignedInUser, hasRequiredMfa } from "@/lib/auth";
import {
  analyzeSystemReset,
  executeSystemReset,
  getLatestResetRun,
  getResetRuntimeStatus,
  RESET_CONFIRMATION_PHRASE,
} from "@/lib/admin/system-reset";

export const runtime = "nodejs";
export const dynamic = "force-dynamic";

const executeSchema = z.object({
  action: z.enum(["execute", "resume"]),
  fingerprint: z.string().regex(/^[a-f0-9]{64}$/).optional(),
  runId: z.string().uuid().optional(),
  password: z.string().min(1).max(256),
  confirmationPhrase: z.string().max(100),
  finalConfirmation: z.literal(true),
}).superRefine((value, context) => {
  if (value.action === "execute" && (!value.fingerprint || value.runId)) {
    context.addIssue({ code: "custom", message: "Analyse préalable requise." });
  }
  if (value.action === "resume" && (!value.runId || value.fingerprint)) {
    context.addIssue({ code: "custom", message: "Identifiant de reprise requis." });
  }
});

function json(data: unknown, status = 200) {
  return NextResponse.json(data, { status, headers: { "Cache-Control": "no-store, max-age=0" } });
}

async function authorizedSuperAdmin() {
  const { supabase, user, roles } = await getSignedInUser();
  if (!supabase || !user) return { response: json({ error: "Connexion requise." }, 401) };
  if (!roles.includes("super_admin")) return { response: json({ error: "Accès réservé au Super Admin." }, 403) };
  if (!(await hasRequiredMfa(supabase, user.id))) return { response: json({ error: "La vérification MFA est requise." }, 403) };
  return { supabase, user };
}

export async function GET() {
  const auth = await authorizedSuperAdmin();
  if ("response" in auth) return auth.response;
  const runtimeStatus = getResetRuntimeStatus();
  if (!runtimeStatus.enabled) return json({ runtime: runtimeStatus, run: null });
  try {
    const result = await getLatestResetRun(auth.user.id);
    return json(result);
  } catch {
    return json({ error: "L’état du suivi de réinitialisation est indisponible.", runtime: runtimeStatus }, 503);
  }
}

export async function POST(request: Request) {
  const auth = await authorizedSuperAdmin();
  if ("response" in auth) return auth.response;
  const runtimeStatus = getResetRuntimeStatus();
  if (!runtimeStatus.enabled) return json({ error: runtimeStatus.message, code: "RESET_ENVIRONMENT_BLOCKED" }, 409);

  let body: unknown;
  try {
    body = await request.json();
  } catch {
    return json({ error: "La demande est invalide." }, 400);
  }

  if (typeof body === "object" && body !== null && "action" in body && body.action === "analyze") {
    try {
      const result = await analyzeSystemReset(auth.user.id);
      return json({ runtime: runtimeStatus, ...result });
    } catch (error) {
      const code = error instanceof Error ? error.message : "RESET_ANALYSIS_FAILED";
      const status = code === "RESET_SOLE_SUPER_ADMIN_CHECK_FAILED" ? 409 : 503;
      return json({ error: analysisErrorMessage(code), code }, status);
    }
  }

  const parsed = executeSchema.safeParse(body);
  if (!parsed.success) return json({ error: "Confirmez l’analyse et tous les contrôles obligatoires." }, 400);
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
      ...(action === "execute" && fingerprint ? { fingerprint } : {}),
      ...(action === "resume" && runId ? { runId } : {}),
    });
    return json({ runtime: runtimeStatus, ...result });
  } catch (error) {
    const code = error instanceof Error ? error.message : "RESET_OPERATION_FAILED";
    return json({ error: executionErrorMessage(code), code }, executionErrorStatus(code));
  }
}

function analysisErrorMessage(code: string) {
  if (code === "RESET_SOLE_SUPER_ADMIN_CHECK_FAILED") return "Le compte connecté n’est pas l’unique Super Admin identifié. L’analyse a été bloquée.";
  if (code === "RESET_UNCLASSIFIED_STORAGE_BUCKET") return "Un bucket Storage inattendu existe. Il faut le classer avant de poursuivre.";
  if (code === "RESET_STORAGE_INVENTORY_UNAVAILABLE" || code === "RESET_BUCKET_INVENTORY_UNAVAILABLE") return "L’inventaire Storage n’a pas pu être terminé.";
  if (code === "RESET_AUTH_INVENTORY_UNAVAILABLE") return "L’inventaire Auth n’a pas pu être terminé.";
  if (code === "RESET_UNCLASSIFIED_DATA_TABLES") return "Des tables contenant des données ne sont pas classées pour cette opération. Rien n’a été supprimé ; faites vérifier le schéma avant de continuer.";
  if (code === "RESET_TABLE_INVENTORY_UNAVAILABLE") return "L’inventaire des tables n’a pas pu être vérifié. Aucune suppression ne peut commencer.";
  return "L’analyse n’a pas pu être terminée. Aucune donnée n’a été modifiée.";
}

function executionErrorStatus(code: string) {
  if (code === "RESET_ENVIRONMENT_BLOCKED") return 409;
  if (code === "RESET_REAUTHENTICATION_FAILED") return 403;
  if (code === "RESET_CONFIRMATION_REQUIRED" || code === "RESET_ANALYSIS_REQUIRED" || code === "RESET_ANALYSIS_STALE") return 400;
  if (code === "RESET_ALREADY_RUNNING") return 409;
  if (code === "RESET_RUN_CREATE_FAILED" || code === "RESET_PROGRESS_WRITE_FAILED") return 503;
  return 500;
}

function executionErrorMessage(code: string) {
  if (code === "RESET_ENVIRONMENT_BLOCKED") return "Cette cible n’est pas autorisée pour la réinitialisation.";
  if (code === "RESET_REAUTHENTICATION_FAILED") return "Le mot de passe n’a pas pu être vérifié. Aucune suppression n’a commencé.";
  if (code === "RESET_CONFIRMATION_REQUIRED") return "La phrase, le mot de passe et la confirmation finale sont tous requis.";
  if (code === "RESET_ANALYSIS_REQUIRED") return "L’analyse doit être lancée avant la réinitialisation.";
  if (code === "RESET_ANALYSIS_STALE") return "Les données ont changé depuis l’analyse. Relancez l’analyse avant de confirmer.";
  if (code === "RESET_ALREADY_RUNNING") return "Une réinitialisation est déjà en cours. Attendez ou reprenez l’opération existante.";
  if (code === "RESET_RUN_CREATE_FAILED") return "Le suivi durable n’a pas pu être démarré. Aucune suppression n’a commencé.";
  if (code === "RESET_RUN_RESUME_FAILED") return "L’opération interrompue ne peut pas être reprise pour le moment.";
  return "La réinitialisation n’est pas terminée. Le suivi conserve l’état partiel et permet une reprise après correction.";
}
