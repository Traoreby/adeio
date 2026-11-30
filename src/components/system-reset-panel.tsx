"use client";

import { useCallback, useEffect, useState } from "react";
import { useRouter } from "next/navigation";
import { AlertTriangle, CheckCircle2, Clipboard, Download, KeyRound, LoaderCircle, RefreshCw, ScanSearch, ShieldAlert, X } from "lucide-react";
import { createSupabaseBrowserClient } from "@/lib/supabase/browser";

type RuntimeStatus = { enabled: boolean; mode: "local" | "production" | "disabled"; message: string };
type ResetControl = { resetAuthorized: boolean; permanentlyLocked: boolean; lockedAt: string | null; lockedBy: string | null };
type ResetSecurity = {
  mfaRequired: boolean;
  mfaVerified: boolean;
  reauthenticationRecent: boolean;
  profileKnown: boolean;
  superAdminIdentified: boolean;
  lastAuthenticationAt: string | null;
  authenticationAgeSeconds: number | null;
  authenticationLimitSeconds: number;
  authenticationSource: "amr" | "auth_time" | "unavailable";
  serverTime: string;
  freshnessError: string | null;
};
type TotpFactor = { id: string; friendly_name?: string | null; status: string };
type Inventory = {
  generatedAt: string;
  authAccountsTotal: number;
  accountsToRemove: number;
  membersToRemove: number;
  financialRowsToRemove: number;
  storageFilesToRemove: number;
  tableCounts: Record<string, number>;
  storageCounts: Record<string, number>;
  preservedCounts: Record<string, number>;
  systemResetCounts?: Record<string, number>;
  preservedItems: string[];
  warning: string;
};
type Analysis = { inventory: Inventory; fingerprint: string; analysisToken: string; targetAuthAccounts: { id: string; email: string | null }[] };
type StartPreflight = {
  fingerprint: string;
  runId?: string;
  reauthenticationVerified: boolean;
  mfaVerified: boolean;
  lockAvailable: boolean;
  noOperationInProgress: boolean;
};
type ResetOperation = {
  runId: string;
  status: "running" | "failed" | "completed";
  phase: string;
  databaseStep?: string;
  pendingTargets?: number;
  deletionCounts?: Record<string, number>;
  errorCode?: string | null;
  errorDetail?: string | null;
  inventory?: Inventory;
};
type ResetOperationPayload = Omit<ResetOperation, "runId"> & { runId?: string; id?: string; error_code?: string | null; error_detail?: string | null; deletion_counts?: Record<string, number>; pending_targets?: number; database_step?: string };

function normalizeResetOperation(payload: ResetOperationPayload | null | undefined): ResetOperation | null {
  if (!payload) return null;
  const runId = payload.runId ?? payload.id;
  if (!runId) return null;
  return { ...payload, runId, errorCode: payload.errorCode ?? payload.error_code, errorDetail: payload.errorDetail ?? payload.error_detail, deletionCounts: payload.deletionCounts ?? payload.deletion_counts, pendingTargets: payload.pendingTargets ?? payload.pending_targets, databaseStep: payload.databaseStep ?? payload.database_step };
}

function resetErrorLabel(code?: string | null) {
  if (code?.startsWith("RESET_DATABASE_PHASE_FAILED:55000")) return "La protection d’immuabilité SQL bloque la suppression d’une opération publiée.";
  if (code?.startsWith("RESET_DATABASE_PHASE_FAILED:")) return "Une protection ou contrainte SQL a refusé l’étape de nettoyage en base.";
  if (code?.startsWith("RESET_STORAGE_PHASE_FAILED")) return "La suppression d’un fichier Storage a échoué.";
  if (code?.startsWith("RESET_AUTH_PHASE_FAILED")) return "La suppression d’un compte Auth a échoué.";
  return "L’étape a échoué. Le détail technique est conservé dans le suivi.";
}

const tableLabels: Record<string, string> = {
  contribution_allocations: "Affectations de paiement",
  contribution_payments: "Paiements de cotisation",
  contribution_dues: "Échéances",
  contribution_plan_tariff_changes: "Demandes de changement de tarif",
  contribution_plan_tariffs: "Tarifs historiques",
  contribution_plans: "Plans de cotisation",
  financial_attachments: "Justificatifs financiers",
  financial_reports: "Rapports financiers",
  financial_transactions: "Opérations financières",
  executive_members: "Affectations du Bureau exécutif",
  executive_terms: "Mandats du Bureau exécutif",
  member_card_issuances: "Cartes délivrées",
  member_card_reviews: "Validations de cartes",
  member_qr_tokens: "Jetons QR",
  membership_periods: "Périodes d’adhésion",
  member_education_periods: "Historiques de formation",
  member_lifecycle_events: "Événements du cycle de vie",
  member_onboarding: "Dossiers d’onboarding",
  member_private_details: "Informations privées des membres",
  members: "Fiches membres",
  announcements: "Annonces",
  profiles: "Profils hors Super Admin",
  user_roles: "Rôles hors Super Admin",
  audit_log: "Entrées du journal d’audit",
  settings: "Paramètres système",
  study_programs: "Filières de référence",
  member_institutions: "Établissements de référence",
  executive_positions: "Postes du Bureau exécutif (référence)",
  transaction_categories: "Catégories d’opération (référence)",
  financial_years: "Années financières (référence)",
  member_card_official_assets: "Versions officielles de carte conservées",
  documents: "Documents de l’association conservés",
  system_reset_runs: "Suivi des réinitialisations conservé",
  system_reset_targets: "Cibles de réinitialisation conservées",
  system_reset_locks: "Verrous de réinitialisation conservés",
  profiles_for_super_admin: "Profil du Super Admin conservé",
  user_roles_for_super_admin: "Rôles du Super Admin conservés",
  auth_accounts: "Comptes Auth supprimés",
  storage_objects: "Fichiers Storage supprimés",
};

const phaseLabels: Record<string, string> = {
  database_pending: "Nettoyage des données en base",
  storage_pending: "Suppression des fichiers Storage",
  auth_pending: "Suppression des comptes Auth de test",
  verifying: "Vérification finale",
  completed: "Terminé",
};

const databaseStepLabels: Record<string, string> = {
  payments_allocations: "Paiements et allocations",
  dues_plans: "Échéances et plans de cotisation",
  operations: "Opérations et justificatifs financiers",
  reports: "Bilans financiers",
  executive_cards: "Mandats et cartes",
  member_records: "Historiques et fiches membres",
  access_records: "Profils et rôles non conservés",
  audit_log: "Journal d’audit opérationnel",
  done: "Étape base de données terminée",
};

export function SystemResetPanel({ runtime, superAdmin }: { runtime: RuntimeStatus; superAdmin: { id: string; email: string | null } }) {
  const router = useRouter();
  const [analysis, setAnalysis] = useState<Analysis | null>(null);
  const [operation, setOperation] = useState<ResetOperation | null>(null);
  const [operationStatusLoaded, setOperationStatusLoaded] = useState(false);
  const [operationLoadError, setOperationLoadError] = useState("");
  const [control, setControl] = useState<ResetControl | null>(null);
  const [security, setSecurity] = useState<ResetSecurity | null>(null);
  const [startPreflight, setStartPreflight] = useState<StartPreflight | null>(null);
  const [confirmationPhrase, setConfirmationPhrase] = useState("");
  const [password, setPassword] = useState("");
  const [finalConfirmation, setFinalConfirmation] = useState(false);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState("");
  const [messageIsError, setMessageIsError] = useState(false);
  const [analysisExpired, setAnalysisExpired] = useState(false);
  const [copiedError, setCopiedError] = useState(false);
  const [analysisErrorDetail, setAnalysisErrorDetail] = useState("");
  const [analysisErrorCopied, setAnalysisErrorCopied] = useState(false);
  const [reauthOpen, setReauthOpen] = useState(false);
  const [reauthPassword, setReauthPassword] = useState("");
  const [reauthCode, setReauthCode] = useState("");
  const [reauthFactors, setReauthFactors] = useState<TotpFactor[]>([]);
  const [reauthFactorId, setReauthFactorId] = useState("");
  const [reauthNeedsMfa, setReauthNeedsMfa] = useState(false);
  const [reauthError, setReauthError] = useState("");
  const [reauthTechnicalDetail, setReauthTechnicalDetail] = useState("");
  const [reauthDetailCopied, setReauthDetailCopied] = useState(false);
  const [reauthBusy, setReauthBusy] = useState(false);
  const [clockNow, setClockNow] = useState(0);

  const loadStatus = useCallback(async () => {
    try {
      const response = await fetch("/api/admin/system-reset", { cache: "no-store" });
      const body = await response.json();
      setOperationStatusLoaded(true);
      if (!response.ok) {
        setOperationLoadError(body.error ?? "L’état de sécurité n’a pas pu être chargé.");
        return;
      }
      setControl(body.control ?? null);
      setSecurity(body.security ?? null);
      const run = normalizeResetOperation(body.run as ResetOperationPayload | null);
      if (body.run && !run) {
        setOperationLoadError("Le suivi de l’opération est incomplet : son identifiant est absent.");
        return;
      }
      setOperationLoadError("");
      setOperation(run);
    } catch {
      setOperationStatusLoaded(true);
      setOperationLoadError("L’état du réglage et de la sécurité n’a pas pu être chargé. Réessayez.");
    }
  }, []);

  useEffect(() => {
    const initialLoad = window.setTimeout(() => {
      setClockNow(Date.now());
      void loadStatus();
    }, 0);
    const timer = window.setInterval(() => void loadStatus(), 60_000);
    const clock = window.setInterval(() => setClockNow(Date.now()), 1_000);
    return () => {
      window.clearTimeout(initialLoad);
      window.clearInterval(timer);
      window.clearInterval(clock);
    };
  }, [loadStatus]);

  useEffect(() => {
    if (!analysis) return;
    const remainingMs = Math.max(0, 3 * 60 * 1000 - (Date.now() - Date.parse(analysis.inventory.generatedAt)));
    const timer = window.setTimeout(() => setAnalysisExpired(true), remainingMs);
    return () => window.clearTimeout(timer);
  }, [analysis]);

  const counts = analysis?.inventory ?? operation?.inventory ?? null;
  const resetAuthorized = Boolean(control?.resetAuthorized && !control.permanentlyLocked);
  const mfaValidated = Boolean(security?.mfaVerified);
  const authenticationAge = clockNow > 0 && security?.authenticationAgeSeconds !== null && security?.authenticationAgeSeconds !== undefined
    ? Math.max(0, security.authenticationAgeSeconds + (security.serverTime ? Math.floor((clockNow - Date.parse(security.serverTime)) / 1000) : 0))
    : null;
  const authenticationRemaining = security && authenticationAge !== null
    ? Math.max(0, security.authenticationLimitSeconds - authenticationAge)
    : null;
  const recentReauthentication = Boolean(security?.reauthenticationRecent && authenticationRemaining !== null && authenticationRemaining > 0);
  const superAdminIdentified = Boolean(security?.superAdminIdentified);
  const canAnalyze = Boolean(
    operationStatusLoaded && !operationLoadError && control && resetAuthorized
    && mfaValidated && recentReauthentication && superAdminIdentified
    && runtime.enabled && !busy,
  );
  const analyzeBlocker = !operationStatusLoaded
    ? "Lecture de l’état de sécurité en cours."
    : operationLoadError
      ? operationLoadError
      : !control
        ? "L’état du réglage en base est indisponible."
        : control.permanentlyLocked
          ? "Verrou définitif posé."
          : !control.resetAuthorized
            ? "La réinitialisation n’est pas autorisée dans la base."
            : !superAdminIdentified
              ? "Le compte Super Admin n’a pas pu être identifié."
              : !mfaValidated
                ? "MFA requise."
                : !recentReauthentication
                  ? "Réauthentification requise (dernière connexion trop ancienne)."
                  : !runtime.enabled
                    ? runtime.message
                    : busy
                      ? "Une vérification est déjà en cours."
                      : "";

  async function analyze() {
    setBusy(true);
    setAnalysis(null);
    setAnalysisExpired(false);
    setStartPreflight(null);
    setConfirmationPhrase("");
    setPassword("");
    setFinalConfirmation(false);
    setMessage("");
    setMessageIsError(false);
    setAnalysisErrorDetail("");
    try {
      const response = await fetch("/api/admin/system-reset", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "analyze" }),
        cache: "no-store",
      });
      const body = await response.json();
      if (!response.ok) {
        setAnalysisErrorDetail([body.code, body.technicalDetail].filter(Boolean).join("\n") || body.error || "Erreur inconnue lors de l’analyse.");
        setMessage(body.error ?? "L’analyse n’a pas pu être terminée.");
        setMessageIsError(true);
        return;
      }
      setAnalysis({ inventory: body.inventory, fingerprint: body.fingerprint, analysisToken: body.analysisToken, targetAuthAccounts: body.targetAuthAccounts ?? [] });
      setMessage("Analyse terminée en lecture seule. Aucune donnée n’a été modifiée.");
      setMessageIsError(false);
    } catch (error) {
      const detail = error instanceof Error ? error.message : "Unknown analysis request failure";
      setAnalysisErrorDetail(`Erreur technique : ${detail}`);
      setMessage("La demande d’analyse n’a pas pu aboutir. Vérifiez la connexion au serveur, puis réessayez.");
      setMessageIsError(true);
    } finally {
      setBusy(false);
    }
  }

  function openReauthentication() {
    setReauthPassword("");
    setReauthCode("");
    setReauthFactors([]);
    setReauthFactorId("");
    setReauthNeedsMfa(false);
    setReauthError("");
    setReauthTechnicalDetail("");
    setReauthOpen(true);
  }

  async function copyReauthenticationDetail(detail = reauthTechnicalDetail) {
    if (!detail) return;
    await navigator.clipboard.writeText(detail);
    setReauthDetailCopied(true);
    window.setTimeout(() => setReauthDetailCopied(false), 1800);
  }

  async function completeReauthentication() {
    const supabase = createSupabaseBrowserClient();
    const { data: { session }, error: sessionError } = await supabase?.auth.getSession() ?? { data: { session: null }, error: new Error("Client Supabase indisponible") };
    if (sessionError || !session || session.user.id !== superAdmin.id) {
      setReauthBusy(false);
      setReauthError("La nouvelle session du Super Admin n’a pas pu être confirmée.");
      setReauthTechnicalDetail(JSON.stringify({ error: sessionError?.message ?? "session_missing_or_wrong_user", userId: session?.user.id ?? null, expectedUserId: superAdmin.id }, null, 2));
      return;
    }
    let syncResponse: Response;
    try {
      syncResponse = await fetch("/api/admin/system-reset/reauth", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ accessToken: session.access_token, refreshToken: session.refresh_token }),
        cache: "no-store",
      });
    } catch (error) {
      setReauthBusy(false);
      setReauthError("Le serveur n’a pas pu synchroniser la session. Vérifiez la connexion et réessayez.");
      setReauthTechnicalDetail(error instanceof Error ? error.message : "RESET_REAUTH_SESSION_SYNC_NETWORK_ERROR");
      return;
    }
    const syncBody = await syncResponse.json().catch(() => ({}));
    if (syncBody.security) setSecurity(syncBody.security as ResetSecurity);
    if (!syncResponse.ok || !syncBody.security?.reauthenticationRecent || !syncBody.security?.mfaVerified) {
      setReauthBusy(false);
      setReauthError(syncBody.error ?? "Le serveur n’a pas validé la nouvelle authentification.");
      setReauthTechnicalDetail(JSON.stringify({
        httpStatus: syncResponse.status,
        security: syncBody.security ?? null,
        detail: syncBody.detail ?? null,
      }, null, 2));
      return;
    }
    setReauthBusy(false);
    setReauthOpen(false);
    setReauthPassword("");
    setReauthCode("");
    setReauthError("");
    setReauthTechnicalDetail("");
    router.refresh();
    await loadStatus();
    setMessage("Réauthentification vérifiée côté serveur. Le bouton Analyser est disponible pendant 10 minutes.");
    setMessageIsError(false);
  }

  async function submitReauthentication(event: React.FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setReauthError("");
    setReauthTechnicalDetail("");
    const supabase = createSupabaseBrowserClient();
    if (!supabase || !superAdmin.email) {
      setReauthError("La connexion sécurisée ou l’adresse e-mail du Super Admin est indisponible.");
      return;
    }
    setReauthBusy(true);
    const { data, error } = await supabase.auth.signInWithPassword({ email: superAdmin.email, password: reauthPassword });
    if (error || !data.user) {
      setReauthBusy(false);
      setReauthError("Mot de passe incorrect ou réauthentification impossible. Réessayez.");
      return;
    }
    if (data.user.id !== superAdmin.id) {
      await supabase.auth.signOut();
      setReauthBusy(false);
      setReauthError("Le compte authentifié ne correspond pas au Super Admin affiché. La session a été fermée.");
      return;
    }

    setReauthPassword("");
    const { data: assurance, error: assuranceError } = await supabase.auth.mfa.getAuthenticatorAssuranceLevel();
    if (assuranceError) {
      setReauthBusy(false);
      setReauthError("Le niveau de sécurité MFA n’a pas pu être vérifié. Réessayez.");
      return;
    }
    if (security?.mfaRequired || assurance?.nextLevel === "aal2" && assurance.currentLevel !== "aal2") {
      const { data: factorData, error: factorsError } = await supabase.auth.mfa.listFactors();
      const verifiedFactors = (factorData?.totp ?? []).filter((factor) => factor.status === "verified");
      if (factorsError || verifiedFactors.length === 0) {
        setReauthBusy(false);
        setReauthError("Aucun facteur MFA vérifié n’est disponible pour ce compte Super Admin.");
        return;
      }
      setReauthFactors(verifiedFactors);
      setReauthFactorId(verifiedFactors[0].id);
      setReauthNeedsMfa(true);
      setReauthBusy(false);
      return;
    }
    await completeReauthentication();
  }

  async function submitReauthenticationMfa(event: React.FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const supabase = createSupabaseBrowserClient();
    if (!supabase || !reauthFactorId || reauthCode.trim().length !== 6) {
      setReauthError("Saisissez le code MFA à six chiffres.");
      return;
    }
    setReauthBusy(true);
    setReauthError("");
    setReauthTechnicalDetail("");
    const { error } = await supabase.auth.mfa.challengeAndVerify({ factorId: reauthFactorId, code: reauthCode.trim() });
    if (error) {
      setReauthBusy(false);
      setReauthError("Code MFA incorrect ou expiré. Vérifiez l’heure de votre appareil et réessayez.");
      return;
    }
    await completeReauthentication();
  }

  async function copyAnalysisError() {
    if (!analysisErrorDetail) return;
    await navigator.clipboard.writeText(analysisErrorDetail);
    setAnalysisErrorCopied(true);
    window.setTimeout(() => setAnalysisErrorCopied(false), 1800);
  }

  async function lockResetPermanently() {
    if (!window.confirm("Verrouiller définitivement la réinitialisation ADEIO ? La réactivation nécessitera une modification directe en base de données.")) return;
    setBusy(true);
    setMessage("");
    setMessageIsError(false);
    try {
      const response = await fetch("/api/admin/system-reset", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ action: "lock-permanently" }),
        cache: "no-store",
      });
      const body = await response.json();
      if (!response.ok) throw new Error(body.error ?? "Le verrou définitif n’a pas pu être posé.");
      setControl(body.control as ResetControl);
      setAnalysis(null);
      setStartPreflight(null);
      setMessage(body.message ?? "Réinitialisation verrouillée définitivement.");
    } catch (error) {
      setMessage(error instanceof Error ? error.message : "Le verrou définitif n’a pas pu être posé.");
      setMessageIsError(true);
    } finally {
      setBusy(false);
    }
  }

  async function validateStart() {
    if (!analysis) return;
    setBusy(true);
    setStartPreflight(null);
    setMessage("");
    setMessageIsError(false);
    try {
      const response = await fetch("/api/admin/system-reset", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          action: "preflight",
          fingerprint: analysis.fingerprint,
          analysisToken: analysis.analysisToken,
          ...(operation ? { runId: operation.runId } : {}),
          password,
          confirmationPhrase,
          finalConfirmation,
        }),
        cache: "no-store",
      });
      const body = await response.json();
      if (!response.ok && body.code === "RESET_RESUME_REQUIRED") {
        const stateResponse = await fetch("/api/admin/system-reset", { cache: "no-store" });
        const stateBody = await stateResponse.json();
        if (!stateResponse.ok || !stateBody.run) {
          throw new Error("Le serveur a détecté une opération interrompue, mais son suivi n’a pas pu être chargé. Rechargez la page et réessayez.");
        }
        const run = normalizeResetOperation(stateBody.run as ResetOperationPayload | null);
        if (!run) {
          throw new Error("Le suivi de l’opération interrompue ne contient pas d’identifiant valide. Rechargez la page et réessayez.");
        }
        setOperation(run);
        setOperationStatusLoaded(true);
        setOperationLoadError("");
        setStartPreflight(null);
        setMessage("L’opération interrompue a été retrouvée. Son suivi est affiché; utilisez le parcours « Reprendre ».");
        setMessageIsError(false);
        return;
      }
      if (!response.ok) throw new Error(body.error ?? "Les contrôles préalables ont échoué.");
      setStartPreflight(body.preflight as StartPreflight);
      setMessage("Réauthentification, MFA, inventaire et verrou vérifiés. Aucune suppression n’a été lancée.");
    } catch (error) {
      setMessage(error instanceof Error ? error.message : "Les contrôles préalables ont échoué.");
      setMessageIsError(true);
    } finally {
      setBusy(false);
    }
  }

  async function submitReset(resume = false) {
    if (!analysis || !analysisFresh || (resume && (!operation || !preflightMatchesAnalysis))) return;
    setBusy(true);
    setMessage("");
    setMessageIsError(false);
    try {
      const response = await fetch("/api/admin/system-reset", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          action: resume ? "resume" : "execute",
          fingerprint: analysis.fingerprint,
          analysisToken: analysis.analysisToken,
          ...(resume ? { runId: operation?.runId } : {}),
          password,
          confirmationPhrase,
          finalConfirmation,
        }),
        cache: "no-store",
      });
      const body = await response.json();
      if (!response.ok) throw new Error(body.error ?? "La réinitialisation n’a pas pu être poursuivie.");
      setOperation({
        runId: body.runId,
        status: body.status,
        phase: body.phase,
        databaseStep: body.databaseStep,
        pendingTargets: body.pendingTargets,
        deletionCounts: body.deletionCounts,
        errorCode: body.errorCode,
        inventory: body.inventory,
      });
      setAnalysis(null);
      setStartPreflight(null);
      setPassword("");
      setConfirmationPhrase("");
      setFinalConfirmation(false);
      setMessage(body.status === "completed"
        ? "Réinitialisation terminée et contrôles finaux réussis."
        : body.status === "failed"
          ? "L’opération est incomplète. Son état est conservé ; corrigez le problème puis reprenez-la."
          : "Étape effectuée. La réinitialisation reste en cours ; poursuivez pour traiter le lot suivant.");
      setMessageIsError(body.status === "failed");
    } catch (error) {
      setMessage(error instanceof Error ? error.message : "La réinitialisation n’a pas pu être poursuivie.");
      setMessageIsError(true);
    } finally {
      setBusy(false);
    }
  }

  const analysisFresh = Boolean(analysis && !analysisExpired);
  const preflightMatchesAnalysis = Boolean(
    analysis
    && analysisFresh
    && startPreflight?.fingerprint === analysis.fingerprint
    && (startPreflight.runId ?? null) === (operation?.runId ?? null),
  );
  const startConditions = [
    { label: "Analyse fraîche (moins de 3 minutes) et toujours valide", ready: Boolean(analysisFresh && preflightMatchesAnalysis) },
    { label: "Compte Super Admin identifié", ready: superAdminIdentified },
    { label: "MFA validée", ready: mfaValidated },
    { label: "Réauthentification récente", ready: recentReauthentication },
    { label: "Phrase exacte REINITIALISER ADEIO", ready: confirmationPhrase === "REINITIALISER ADEIO" },
    { label: "Mot de passe renseigné", ready: password.length > 0 },
    { label: "Mot de passe du Super Admin vérifié", ready: Boolean(preflightMatchesAnalysis && startPreflight?.reauthenticationVerified) },
    { label: "Contrôle MFA validé côté serveur", ready: Boolean(preflightMatchesAnalysis && startPreflight?.mfaVerified) },
    { label: "Confirmation définitive cochée", ready: finalConfirmation },
    { label: "Verrou disponible", ready: Boolean(preflightMatchesAnalysis && startPreflight?.lockAvailable) },
    { label: "Aucune autre opération en cours", ready: Boolean(preflightMatchesAnalysis && startPreflight?.noOperationInProgress) },
    { label: "Réinitialisation autorisée en base", ready: runtime.enabled && resetAuthorized },
  ];
  const securityChecklist = [
    { label: "Réglage autorisé dans system_reset_control", ready: Boolean(control?.resetAuthorized && !control.permanentlyLocked) },
    { label: "MFA validée côté serveur", ready: mfaValidated },
    { label: "Réauthentification récente", ready: recentReauthentication },
    { label: "Compte Super Admin identifié", ready: superAdminIdentified },
  ];
  const controlAppearance = !control ? "is-unavailable" : control.permanentlyLocked ? "is-locked" : control.resetAuthorized ? "is-authorized" : "is-disabled";
  const canValidateStart = Boolean(operationStatusLoaded && !operationLoadError && analysisFresh && operation?.status !== "completed" && runtime.enabled && resetAuthorized && mfaValidated && recentReauthentication && superAdminIdentified && confirmationPhrase === "REINITIALISER ADEIO" && password.length > 0 && finalConfirmation && !busy);
  const canStart = Boolean(operationStatusLoaded && !operationLoadError && !operation && startConditions.every((condition) => condition.ready) && !busy);
  const canResume = Boolean(operation && operation.status !== "completed" && analysis && startConditions.every((condition) => condition.ready) && !busy);
  const resumeBlockers = startConditions.filter((condition) => !condition.ready).map((condition) => condition.label);

  return <div className="system-reset-page">
    <div className="admin-page-heading">
      <div>
        <div className="eyebrow eyebrow-green">MAINTENANCE DU SYSTÈME</div>
        <h1>Réinitialisation complète</h1>
        <p>Analysez les données ciblées, puis confirmez explicitement chaque réinitialisation.</p>
      </div>
    </div>

    <section className={`system-reset-environment ${runtime.enabled ? "is-ready" : "is-blocked"}`} aria-live="polite">
      <ShieldAlert size={20} aria-hidden="true" />
      <div><strong>{runtime.enabled ? "Cible autorisée" : "Réinitialisation indisponible"}</strong><p>{runtime.message}</p></div>
      <span>{runtime.mode === "local" ? "LOCAL" : runtime.mode === "production" ? "PRODUCTION" : "BLOQUÉ"}</span>
    </section>

    <section className="admin-card system-reset-admin-identity" aria-label="Compte Super Admin conservé">
      <ShieldAlert size={19} aria-hidden="true" />
      <div><strong>Compte Super Admin qui sera conservé</strong><span>{superAdmin.email ?? "Adresse e-mail non renseignée"}</span><code>{superAdmin.id}</code></div>
    </section>

    <section className={`system-reset-control-status ${controlAppearance}`} aria-live="polite" aria-label="État réel du réglage de réinitialisation">
      <h2>État lu dans la base de données</h2>
      <div className="system-reset-control-values">
        <p>Réinitialisation autorisée : <strong>{control ? control.resetAuthorized ? "OUI" : "NON" : "INDISPONIBLE"}</strong></p>
        <p>Verrou définitif : <strong>{control ? control.permanentlyLocked ? "OUI" : "NON" : "INDISPONIBLE"}</strong></p>
      </div>
      <ul className="system-reset-security-checklist" aria-label="Contrôles de sécurité">
        {securityChecklist.map((item) => <li className={item.ready ? "is-ready" : "is-pending"} key={item.label}>
          <span aria-hidden="true">{item.ready ? "✓" : "○"}</span><span>{item.label}</span><strong>{item.ready ? "Validé" : "À vérifier"}</strong>
        </li>)}
      </ul>
      <div className={`system-reset-freshness ${recentReauthentication ? "is-valid" : "is-stale"}`} aria-live="polite">
        <p>
          Dernière authentification : {security?.lastAuthenticationAt && authenticationAge !== null
            ? `il y a ${Math.floor(authenticationAge / 60)} min ${authenticationAge % 60} s`
            : "indisponible"}
          {security && ` (limite : ${Math.floor(security.authenticationLimitSeconds / 60)} min)`}
        </p>
        {recentReauthentication && authenticationRemaining !== null && <p>Temps restant : {Math.floor(authenticationRemaining / 60)} min {authenticationRemaining % 60} s</p>}
        {security && <small>Source serveur : {security.authenticationSource}; valeur : {security.lastAuthenticationAt ?? "absente"}; heure serveur : {security.serverTime}; limite : {security.authenticationLimitSeconds} s{security.freshnessError ? `; erreur claims : ${security.freshnessError}` : ""}</small>}
        {!recentReauthentication && security && <button className="admin-submit admin-submit-secondary" type="button" onClick={() => {
          setReauthTechnicalDetail(JSON.stringify({
            authenticationSource: security.authenticationSource,
            lastAuthenticationAt: security.lastAuthenticationAt,
            authenticationAgeSeconds: security.authenticationAgeSeconds,
            authenticationLimitSeconds: security.authenticationLimitSeconds,
            serverTime: security.serverTime,
            freshnessError: security.freshnessError,
          }, null, 2));
          void copyReauthenticationDetail(JSON.stringify({
            authenticationSource: security.authenticationSource,
            lastAuthenticationAt: security.lastAuthenticationAt,
            authenticationAgeSeconds: security.authenticationAgeSeconds,
            authenticationLimitSeconds: security.authenticationLimitSeconds,
            serverTime: security.serverTime,
            freshnessError: security.freshnessError,
          }, null, 2));
        }}>{reauthDetailCopied ? "Détail copié" : "Copier le détail technique"}</button>}
      </div>
      {!mfaValidated || !recentReauthentication ? <div className="system-reset-reauth-action">
        <p>{!mfaValidated ? "La session doit satisfaire le contrôle MFA." : "La dernière authentification est trop ancienne pour cette opération sensible."}</p>
        <button className="admin-submit admin-submit-secondary" type="button" disabled={!superAdmin.email || reauthBusy} onClick={openReauthentication}>
          <KeyRound size={17} /> Me réauthentifier
        </button>
        {!superAdmin.email && <p className="system-reset-button-reason">L’adresse e-mail du Super Admin est indisponible.</p>}
      </div> : null}
      {!control && <p className="system-reset-button-reason">L’état de system_reset_control n’a pas pu être lu. L’analyse reste bloquée.</p>}
    </section>

    {reauthOpen && <section className="admin-card system-reset-reauth-modal" aria-labelledby="system-reset-reauth-heading">
      <div className="system-reset-card-heading"><div><div className="eyebrow eyebrow-green">VÉRIFICATION DU COMPTE</div><h2 id="system-reset-reauth-heading">Réauthentification Super Admin</h2><p>{reauthNeedsMfa ? "Saisissez le code de votre application MFA pour terminer la vérification." : `Confirmez le mot de passe de ${superAdmin.email ?? "votre compte Super Admin"}.`}</p></div>
        <button type="button" className="system-reset-modal-close" aria-label="Fermer" disabled={reauthBusy} onClick={() => setReauthOpen(false)}><X size={19} /></button>
      </div>
      <form className="system-reset-reauth-form" onSubmit={reauthNeedsMfa ? submitReauthenticationMfa : submitReauthentication}>
        {!reauthNeedsMfa ? <label>Mot de passe du Super Admin
          <input type="password" autoComplete="current-password" value={reauthPassword} onChange={(event) => setReauthPassword(event.target.value)} required disabled={reauthBusy} />
        </label> : <>
          {reauthFactors.length > 1 && <label>Facteur MFA
            <select value={reauthFactorId} onChange={(event) => setReauthFactorId(event.target.value)} disabled={reauthBusy}>
              {reauthFactors.map((factor) => <option key={factor.id} value={factor.id}>{factor.friendly_name || "Application d’authentification"}</option>)}
            </select>
          </label>}
          <label>Code MFA à six chiffres
            <input type="text" inputMode="numeric" autoComplete="one-time-code" pattern="[0-9]{6}" maxLength={6} value={reauthCode} onChange={(event) => setReauthCode(event.target.value.replace(/\D/g, "").slice(0, 6))} required disabled={reauthBusy} />
          </label>
        </>}
        <div className="system-reset-reauth-actions">
          <button className="admin-submit" type="submit" disabled={reauthBusy || (!reauthNeedsMfa && !reauthPassword) || (reauthNeedsMfa && reauthCode.length !== 6)}>
            {reauthBusy ? <LoaderCircle size={17} className="system-reset-spinner" /> : <KeyRound size={17} />}
            {reauthNeedsMfa ? "Vérifier le code MFA" : "Continuer"}
          </button>
          {reauthNeedsMfa && <button className="admin-submit admin-submit-secondary" type="button" disabled={reauthBusy} onClick={() => { setReauthNeedsMfa(false); setReauthCode(""); setReauthError(""); }}>Recommencer avec le mot de passe</button>}
        </div>
        {!reauthBusy && ((!reauthNeedsMfa && !reauthPassword) || (reauthNeedsMfa && reauthCode.length !== 6)) && <p className="system-reset-button-reason">{reauthNeedsMfa ? "Saisissez le code MFA à six chiffres." : "Saisissez le mot de passe du Super Admin."}</p>}
      </form>
      {reauthError && <div className="system-reset-reauth-error" role="alert"><p>{reauthError}</p>{reauthTechnicalDetail && <button className="admin-submit admin-submit-secondary" type="button" onClick={() => void copyReauthenticationDetail()}><Clipboard size={16} />{reauthDetailCopied ? "Détail copié" : "Copier le détail technique"}</button>}</div>}
    </section>}

    {control?.resetAuthorized && !control.permanentlyLocked && <section className="system-reset-test-warning" role="alert"><AlertTriangle size={19} /><div><strong>Mode test : la comptabilité peut être effacée</strong><p>Après les essais, verrouillez la réinitialisation avant la mise en service. Le verrou ne pourra être levé que directement en base.</p></div></section>}
    {control?.permanentlyLocked && <section className="system-reset-locked" role="status"><ShieldAlert size={19} /><div><strong>Réinitialisation verrouillée définitivement</strong><p>La réactivation n’est pas disponible dans l’interface; elle nécessite une modification directe en base de données.</p></div></section>}
    {control && !control.resetAuthorized && !control.permanentlyLocked && <section className="system-reset-locked" role="status"><ShieldAlert size={19} /><div><strong>Réinitialisation désactivée par défaut</strong><p>Pour les essais, activez explicitement le réglage depuis le projet Supabase de test. Cette page ne peut pas activer la suppression.</p></div></section>}
    {control?.resetAuthorized && !control.permanentlyLocked && <><button className="admin-submit admin-submit-secondary system-reset-lock-button" type="button" disabled={busy || Boolean(operation && operation.status !== "completed")} onClick={() => void lockResetPermanently()}><ShieldAlert size={17} /> Verrouiller définitivement la réinitialisation avant la mise en service</button>{Boolean(operation && operation.status !== "completed") && <p className="system-reset-button-reason">Opération déjà en cours. Terminez ou reprenez-la avant de verrouiller.</p>}</>}

    <section className="admin-card system-reset-warning">
      <div className="system-reset-warning-icon"><AlertTriangle size={21} aria-hidden="true" /></div>
      <div><h2>Suppression définitive</h2><p>Aucune sauvegarde n’est exigée et aucune restauration ne sera garantie. Les paiements, rapports, historiques, comptes de test et fichiers concernés seront supprimés. Le compte Super Admin connecté et les éléments officiels de carte seront conservés.</p></div>
    </section>

    {message && <p role={messageIsError ? "alert" : "status"} className={messageIsError ? "form-error" : "form-success"}>{message}</p>}
    {analysisErrorDetail && <div className="system-reset-analysis-error" role="alert"><strong>Détail technique de l’analyse</strong><pre>{analysisErrorDetail}</pre><button className="admin-submit admin-submit-secondary" type="button" onClick={() => void copyAnalysisError()}><Clipboard size={17} />{analysisErrorCopied ? "Détail copié" : "Copier le détail technique"}</button></div>}
    {operationLoadError && <p role="alert" className="form-error">{operationLoadError} <button className="text-button" type="button" onClick={() => window.location.reload()}>Recharger l’état</button></p>}

    {operation && operation.status !== "completed" && <section className="admin-card system-reset-progress">
      <div className="system-reset-card-heading"><div><div className="eyebrow eyebrow-green">OPÉRATION EN COURS</div><h2>{operation.status === "failed" ? "Réinitialisation interrompue" : "État de la réinitialisation"}</h2></div><span className={`status-chip ${operation.status === "failed" ? "draft" : ""}`}>{operation.status === "failed" ? "À reprendre" : "En cours"}</span></div>
      <p>Étape : {phaseLabels[operation.phase] ?? operation.phase}. {typeof operation.pendingTargets === "number" ? `${operation.pendingTargets} cible(s) restent à traiter.` : "Le suivi durable permet de reprendre cette opération."}</p>
      {operation.phase === "database_pending" && operation.databaseStep && <p className="system-reset-database-step">Sous-étape en base : <strong>{databaseStepLabels[operation.databaseStep] ?? operation.databaseStep}</strong>. Chaque sous-étape a sa propre transaction et peut être reprise sans répéter une étape terminée.</p>}
      {operation.status === "failed" && <div className="system-reset-error" role="alert">
        <strong>{resetErrorLabel(operation.errorCode)}</strong>
        <p>{operation.errorDetail ?? (operation.errorCode?.startsWith("RESET_DATABASE_PHASE_FAILED:55000")
          ? "SQLSTATE 55000 : « Une opération publiée ne peut pas être supprimée. » Ce détail provient du journal Supabase; l’ancien suivi n’enregistrait pas le message SQL complet."
          : "Aucun détail technique supplémentaire n’a été enregistré pour cet échec.")}</p>
        {operation.errorCode && <code>{operation.errorCode}</code>}
        <button className="admin-submit admin-submit-secondary" type="button" disabled={!operation.errorDetail && !operation.errorCode} onClick={() => {
          const detail = [operation.errorCode, operation.errorDetail].filter(Boolean).join("\n");
          void navigator.clipboard.writeText(detail).then(() => { setCopiedError(true); window.setTimeout(() => setCopiedError(false), 1800); });
        }}><Clipboard size={17} />{copiedError ? "Détail copié" : "Copier le détail technique"}</button>
      </div>}
      <div className="system-reset-steps" aria-label="Progression des étapes">
        {(["database_pending", "storage_pending", "auth_pending", "verifying"] as const).map((phase, index) => {
          const order = ["database_pending", "storage_pending", "auth_pending", "verifying", "completed"];
          const current = order.indexOf(operation.phase);
          const step = order.indexOf(phase);
          const state = step < current ? "Terminée" : step === current ? (operation.status === "failed" ? "En erreur" : "En cours") : "À venir";
          return <div className={`system-reset-step ${state === "En erreur" ? "is-error" : state === "Terminée" ? "is-done" : ""}`} key={phase}><span>{index + 1}. {phaseLabels[phase]}</span><strong>{state}</strong></div>;
        })}
      </div>
      {operation.inventory && <div className="system-reset-resume-summary"><strong>Récapitulatif de l’analyse initiale</strong><div className="system-reset-metrics"><Metric label="Comptes Auth recensés" value={operation.inventory.authAccountsTotal} detail={`${operation.inventory.accountsToRemove} à supprimer`} /><Metric label="Fiches membres" value={operation.inventory.membersToRemove} /><Metric label="Lignes financières" value={operation.inventory.financialRowsToRemove} /><Metric label="Fichiers ciblés" value={operation.inventory.storageFilesToRemove} /></div><p>{operation.inventory.warning}</p></div>}
      {!analysis ? <div className="system-reset-resume-preflight">
        <p>Une analyse fraîche de l’état actuel est obligatoire avant chaque reprise. L’analyse ne modifie aucune donnée.</p>
        <button className="admin-submit system-reset-analyze-button" type="button" disabled={!canAnalyze} onClick={() => void analyze()}>
          {busy ? <LoaderCircle size={17} className="system-reset-spinner" /> : <ScanSearch size={17} />}
          Analyser l’état actuel avant reprise
        </button>
        {!canAnalyze && <p className="system-reset-button-reason">{analyzeBlocker}</p>}
      </div> : <>
        <div className="system-reset-resume-summary" role="status">
          <strong>{analysisFresh ? "Analyse fraîche de l’état actuel" : "Analyse expirée"}</strong>
          <div className="system-reset-metrics">
            <Metric label="Comptes Auth recensés" value={analysis.inventory.authAccountsTotal} detail={`${analysis.inventory.accountsToRemove} à supprimer`} />
            <Metric label="Fiches membres" value={analysis.inventory.membersToRemove} />
            <Metric label="Lignes financières" value={analysis.inventory.financialRowsToRemove} />
            <Metric label="Cibles restantes" value={operation.pendingTargets ?? 0} />
          </div>
          <p>
            Analyse du {new Date(analysis.inventory.generatedAt).toLocaleString("fr-FR")}.
            {analysisFresh
              ? " Les données seront revérifiées côté serveur juste avant la reprise."
              : " Cette analyse dépasse 3 minutes. Relancez-la avant de vérifier les conditions de reprise."}
          </p>
          {analysisExpired && <><button className="admin-submit system-reset-analyze-button" type="button" disabled={!canAnalyze} onClick={() => void analyze()}>
              {busy ? <LoaderCircle size={17} className="system-reset-spinner" /> : <ScanSearch size={17} />}
              Relancer l’analyse avant reprise
            </button>{!canAnalyze && <p className="system-reset-button-reason">{analyzeBlocker}</p>}</>}
        </div>
        <ConfirmationFields
          phrase={confirmationPhrase}
          onPhraseChange={(value) => { setConfirmationPhrase(value); setStartPreflight(null); }}
          password={password}
          onPasswordChange={(value) => { setPassword(value); setStartPreflight(null); }}
          finalConfirmation={finalConfirmation}
          onFinalConfirmationChange={(value) => { setFinalConfirmation(value); setStartPreflight(null); }}
          disabled={busy}
        />
        <div className="system-reset-start-checks" aria-live="polite" aria-label="Conditions avant reprise">
          <h3>Conditions avant reprise</h3>
          <ul>{startConditions.map((condition) => <li className={condition.ready ? "is-ready" : "is-pending"} key={condition.label}>
            <span>{condition.label}</span><strong>{condition.ready ? "Validé" : "À vérifier"}</strong>
          </li>)}</ul>
          <p>La prévalidation serveur vérifie le Super Admin, le MFA, le mot de passe, l’analyse, l’opération existante et le verrou. Elle ne reprend pas l’opération.</p>
        </div>
        <button className="admin-submit" type="button" disabled={!canValidateStart} onClick={() => void validateStart()}>
          {busy ? <LoaderCircle size={17} className="system-reset-spinner" /> : <ShieldAlert size={17} />}
          Vérifier les conditions de reprise
        </button>
        <p className="admin-form-note" role="status">
          {canResume
            ? "Tous les contrôles sont validés. Vous pouvez maintenant cliquer sur « Reprendre la réinitialisation »."
            : resumeBlockers.length
              ? `« Reprendre » reste désactivé. À compléter : ${resumeBlockers.join(" ; ")}. Après toute modification, relancez la vérification des conditions de reprise.`
              : "La vérification serveur est en cours."}
        </p>
      </>}
      <button className="admin-submit danger-submit" type="button" disabled={!canResume} onClick={() => void submitReset(true)}>
        {busy ? <LoaderCircle size={17} className="system-reset-spinner" /> : <RefreshCw size={17} />}
        {operation.status === "failed" ? "Reprendre la réinitialisation" : "Continuer la réinitialisation"}
      </button>
      {operation.status === "failed" && !analysis && <p className="admin-form-note">Lancez d’abord l’analyse pour activer le parcours de reprise.</p>}
    </section>}

    {operation?.status === "completed" && <section className="admin-card system-reset-complete" role="status">
      <CheckCircle2 size={22} aria-hidden="true" /><div><h2>Réinitialisation terminée</h2><p>La vérification finale a confirmé la conservation du Super Admin, des références et de la structure de sécurité.</p>
        {operation.deletionCounts && <ul className="system-reset-report">{Object.entries(operation.deletionCounts).map(([table, count]) => <li key={table}><span>{tableLabels[table] ?? table}</span><strong>{count}</strong></li>)}</ul>}
        <button className="admin-submit system-reset-analyze-button" type="button" disabled={!canAnalyze} onClick={() => void analyze()}><ScanSearch size={17} /> Analyser de nouveau</button>
        {!canAnalyze && <p className="system-reset-button-reason">{analyzeBlocker}</p>}
      </div>
    </section>}

    {counts && !operation && <section className="admin-card system-reset-analysis">
      <div className="system-reset-card-heading"><div><div className="eyebrow eyebrow-green">APERÇU DE SUPPRESSION</div><h2>Données recensées</h2></div><span className="status-chip">Lecture seule</span></div>
      <div className="system-reset-metrics">
        <Metric label="Comptes Auth recensés" value={counts.authAccountsTotal} detail={`${counts.accountsToRemove} à supprimer · 1 Super Admin à conserver`} />
        <Metric label="Fiches membres" value={counts.membersToRemove} />
        <Metric label="Lignes financières" value={counts.financialRowsToRemove} />
        <Metric label="Fichiers Storage" value={counts.storageFilesToRemove} />
      </div>
      <div className="system-reset-detail-grid">
        {analysis && <div className="system-reset-auth-list"><h3>Comptes Auth à supprimer ({analysis.targetAuthAccounts.length})</h3>{analysis.targetAuthAccounts.length ? <ul>{analysis.targetAuthAccounts.map((account) => <li key={account.id}><strong>{account.email ?? "E-mail non renseigné"}</strong><code>{account.id}</code></li>)}</ul> : <p>Aucun autre compte Auth à supprimer.</p>}</div>}
        <div><h3>Données visées</h3><ul className="system-reset-report">{Object.entries(counts.tableCounts).map(([table, count]) => <li key={table}><span>{tableLabels[table] ?? table}</span><strong>{count}</strong></li>)}</ul></div>
        <div><h3>Fichiers Storage</h3><ul className="system-reset-report">{Object.entries(counts.storageCounts).map(([bucket, count]) => <li key={bucket}><span>{["member-card-official-assets", "official-documents"].includes(bucket) ? `${bucket} · conservé` : `${bucket} · suppression prévue`}</span><strong>{count}</strong></li>)}</ul>
          <h3>Tables et références conservées</h3><ul className="system-reset-report">{Object.entries(counts.preservedCounts).map(([table, count]) => <li key={table}><span>{tableLabels[table] ?? table}</span><strong>{count}</strong></li>)}</ul>
          {counts.systemResetCounts && <><h3>Suivi technique de réinitialisation (conservé)</h3><ul className="system-reset-report">{Object.entries(counts.systemResetCounts).map(([table, count]) => <li key={table}><span>{tableLabels[table] ?? table}</span><strong>{count}</strong></li>)}</ul></>}
          <h3>Éléments conservés</h3><ul className="system-reset-preserved">{counts.preservedItems.map((item) => <li key={item}>{item}</li>)}</ul></div>
      </div>
      <p className="system-reset-irreversible">{counts.warning}</p>
      {analysis && <section className="system-reset-export" aria-label="Exports avant réinitialisation">
        <div><h3>Exporter une copie CSV avant suppression</h3><p>Les exports sont générés côté serveur et accessibles uniquement au Super Admin connecté avec MFA.</p></div>
        <div className="system-reset-export-actions">
          {([["operations", "Opérations"], ["contributions", "Cotisations"], ["members", "Membres"], ["reports", "Bilans"]] as const).map(([kind, label]) => <a className="admin-submit admin-submit-secondary" href={`/api/admin/system-reset?export=${kind}`} key={kind}><Download size={17} /> CSV {label}</a>)}
        </div>
      </section>}
      <div className="system-reset-confirmation">
        <h3>Confirmation renforcée requise</h3>
        <p>La réauthentification, la phrase exacte et la confirmation finale sont demandées sur chaque lancement ou reprise.</p>
        <ConfirmationFields
          phrase={confirmationPhrase}
          onPhraseChange={(value) => { setConfirmationPhrase(value); setStartPreflight(null); }}
          password={password}
          onPasswordChange={(value) => { setPassword(value); setStartPreflight(null); }}
          finalConfirmation={finalConfirmation}
          onFinalConfirmationChange={(value) => { setFinalConfirmation(value); setStartPreflight(null); }}
          disabled={busy}
        />
        <div className="system-reset-start-checks" aria-live="polite" aria-label="Conditions avant activation du bouton">
          <h3>Conditions d’activation</h3>
          <ul>{startConditions.map((condition) => <li className={condition.ready ? "is-ready" : "is-pending"} key={condition.label}>
            <span>{condition.label}</span><strong>{condition.ready ? "Validé" : "À vérifier"}</strong>
          </li>)}</ul>
          <p>La vérification préalable confirme le mot de passe, le MFA, l’absence d’une opération concurrente et la validité de l’inventaire. Elle ne lance aucune suppression.</p>
        </div>
        <button className="admin-submit" type="button" disabled={!canValidateStart} onClick={() => void validateStart()}>
          {busy ? <LoaderCircle size={17} className="system-reset-spinner" /> : <ShieldAlert size={17} />}
          Vérifier les conditions de sécurité
        </button>
        <button className="admin-submit danger-submit" type="button" disabled={!canStart} onClick={() => void submitReset()}>
          {busy ? <LoaderCircle size={17} className="system-reset-spinner" /> : <ShieldAlert size={17} />}
          Réinitialiser complètement ADEIO
        </button>
      </div>
    </section>}

    {!operation && !analysis && <section className="admin-card system-reset-start">
      <div className="system-reset-card-heading"><div><div className="eyebrow eyebrow-green">ANALYSE PRÉALABLE</div><h2>Examiner les données actuelles</h2><p>Le bouton d’analyse ne crée aucun suivi, ne modifie aucun enregistrement et ne supprime rien.</p></div><ScanSearch size={23} aria-hidden="true" /></div>
      <button className="admin-submit system-reset-analyze-button" type="button" disabled={!canAnalyze} onClick={() => void analyze()}>
        {busy ? <LoaderCircle size={17} className="system-reset-spinner" /> : <ScanSearch size={17} />}
        Analyser les données
      </button>
      {!canAnalyze && <p className="system-reset-button-reason">{analyzeBlocker}</p>}
    </section>}
  </div>;
}

function Metric({ label, value, detail }: { label: string; value: number; detail?: string }) {
  return <div className="system-reset-metric"><span>{label}</span><strong>{value.toLocaleString("fr-FR")}</strong>{detail && <small>{detail}</small>}</div>;
}

function ConfirmationFields({
  phrase, onPhraseChange, password, onPasswordChange, finalConfirmation, onFinalConfirmationChange, disabled,
}: {
  phrase: string;
  onPhraseChange: (value: string) => void;
  password: string;
  onPasswordChange: (value: string) => void;
  finalConfirmation: boolean;
  onFinalConfirmationChange: (value: boolean) => void;
  disabled: boolean;
}) {
  return <div className="system-reset-confirmation-fields">
    <label>Phrase exacte de confirmation
      <input type="text" autoComplete="off" value={phrase} onChange={(event) => onPhraseChange(event.target.value)} disabled={disabled} spellCheck={false} />
    </label>
    <label>Mot de passe du Super Admin pour se réauthentifier
      <input type="password" autoComplete="current-password" value={password} onChange={(event) => onPasswordChange(event.target.value)} disabled={disabled} />
    </label>
    <label className="system-reset-final-check">
      <input type="checkbox" checked={finalConfirmation} onChange={(event) => onFinalConfirmationChange(event.target.checked)} disabled={disabled} />
      <span>Je confirme la suppression définitive des données affichées. Je comprends qu’aucune restauration ne sera garantie.</span>
    </label>
  </div>;
}
