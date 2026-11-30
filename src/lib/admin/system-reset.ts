import "server-only";

import { createHash, createHmac, randomUUID, timingSafeEqual } from "node:crypto";
import { createClient, type SupabaseClient } from "@supabase/supabase-js";
import { createSupabaseServiceClient } from "@/lib/supabase/service";

export const RESET_CONFIRMATION_PHRASE = "REINITIALISER ADEIO";
const RESET_ANALYSIS_MAX_AGE_MS = 3 * 60 * 1000;
const RESET_PRODUCTION_PROJECT_REF = "hykesxrkjxmnjmwypker";
const RESETTABLE_TABLES = [
  "contribution_allocations",
  "contribution_payments",
  "contribution_dues",
  "contribution_plan_tariff_changes",
  "contribution_plan_tariffs",
  "contribution_plans",
  "financial_attachments",
  "financial_reports",
  "financial_transactions",
  "executive_members",
  "executive_terms",
  "member_card_issuances",
  "member_card_reviews",
  "member_qr_tokens",
  "membership_periods",
  "member_education_periods",
  "member_lifecycle_events",
  "member_onboarding",
  "member_private_details",
  "members",
  "announcements",
] as const;

const COUNT_TABLES = [
  ...RESETTABLE_TABLES,
  "profiles",
  "user_roles",
  "audit_log",
] as const;

const PRESERVED_TABLES = [
  "settings",
  "study_programs",
  "member_institutions",
  "executive_positions",
  "transaction_categories",
  "financial_years",
  "member_card_official_assets",
  "documents",
  "system_reset_control",
] as const;
const SYSTEM_RESET_TABLES = ["system_reset_runs", "system_reset_targets", "system_reset_locks"] as const;
const RESET_EXPORTS = {
  operations: ["financial_transactions"],
  contributions: ["contribution_plans", "contribution_plan_tariffs", "contribution_plan_tariff_changes", "contribution_dues", "contribution_payments", "contribution_allocations"],
  members: ["members", "profiles", "member_private_details", "membership_periods", "member_education_periods", "member_onboarding", "member_lifecycle_events"],
  reports: ["financial_reports"],
} as const;

const CLASSIFIED_TABLES = [...new Set([...COUNT_TABLES, ...PRESERVED_TABLES, ...SYSTEM_RESET_TABLES])];

const BUCKETS = [
  "member-photos",
  "financial-attachments",
  "financial-reports",
  "official-documents",
  "member-card-official-assets",
] as const;
const PERSONAL_DATA_BUCKETS = BUCKETS.filter((bucket) => !["member-card-official-assets", "official-documents"].includes(bucket));
const PERSONAL_DATA_BUCKET_SET = new Set<string>(PERSONAL_DATA_BUCKETS);
const PAGE_SIZE = 500;
const MAX_TARGETS_PER_ADVANCE = 100;

export type ResetRuntimeStatus = {
  enabled: boolean;
  mode: "local" | "production" | "disabled";
  message: string;
};
export type ResetControlStatus = { resetAuthorized: boolean; permanentlyLocked: boolean; lockedAt: string | null; lockedBy: string | null };

export type ResetInventory = {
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
  preservedRoleNames: string[];
  preservedItems: string[];
  warning: string;
};

export type ResetAnalysis = {
  inventory: ResetInventory;
  fingerprint: string;
  targetAuthIds: string[];
  targetAuthAccounts: { id: string; email: string | null }[];
  storageTargets: StorageTarget[];
};

export type ResetExportKind = keyof typeof RESET_EXPORTS;

function csvCell(value: string) {
  return `"${value.replaceAll('"', '""')}"`;
}

export async function exportSystemResetCsv(kind: ResetExportKind, actorId: string) {
  const service = requireServiceClient();
  const lines = ["table,row_json"];
  for (const table of RESET_EXPORTS[kind]) {
    let offset = 0;
    while (true) {
      let query = service.from(table).select("*").range(offset, offset + PAGE_SIZE - 1);
      if (table === "members") query = query.or(`user_id.is.null,user_id.neq.${actorId}`);
      if (table === "profiles") query = query.neq("user_id", actorId);
      const { data, error } = await query;
      if (error) throw new Error(`RESET_EXPORT_FAILED:${table}:${error.code ?? "unknown"}:${error.message}`);
      if (!data?.length) break;
      for (const row of data) lines.push(`${csvCell(table)},${csvCell(JSON.stringify(row))}`);
      if (data.length < PAGE_SIZE) break;
      offset += PAGE_SIZE;
    }
  }
  return lines.join("\r\n");
}

type StorageTarget = { bucket_id: string; object_name: string };
type ResetRun = {
  id: string;
  initiated_by?: string | null;
  preserved_super_admin_id?: string;
  status: "running" | "failed" | "completed";
  phase: "database_pending" | "storage_pending" | "auth_pending" | "verifying" | "completed";
  database_step?: string;
  inventory: Record<string, unknown>;
  deletion_counts: Record<string, number>;
  error_code: string | null;
  error_detail: string | null;
  pendingTargets?: number;
  created_at: string;
  updated_at: string;
  completed_at: string | null;
};

export function getResetRuntimeStatus(): ResetRuntimeStatus {
  const rawUrl = process.env.NEXT_PUBLIC_SUPABASE_URL;
  if (!rawUrl) return { enabled: false, mode: "disabled", message: "L’URL Supabase n’est pas configurée." };

  let parsedUrl: URL;
  try {
    parsedUrl = new URL(rawUrl);
  } catch {
    return { enabled: false, mode: "disabled", message: "L’URL Supabase configurée est invalide." };
  }
  const hostname = parsedUrl.hostname.toLowerCase();

  if (["localhost", "127.0.0.1", "::1", "[::1]"].includes(hostname)) {
    return { enabled: true, mode: "local", message: "Cible localhost détectée. L’analyse et les actions ne peuvent joindre que cette instance locale." };
  }

  const projectRef = hostname.split(".")[0];
  if (parsedUrl.protocol === "https:" && hostname === `${RESET_PRODUCTION_PROJECT_REF}.supabase.co` && projectRef === RESET_PRODUCTION_PROJECT_REF) {
    if (!process.env.SUPABASE_SECRET_KEY && !process.env.SUPABASE_SERVICE_ROLE_KEY) {
      return { enabled: false, mode: "disabled", message: "La cible ADEIO est reconnue, mais la clé serveur privée Supabase manque dans cet environnement." };
    }
    if (!process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY && !process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY) {
      return { enabled: false, mode: "disabled", message: "La clé publique Supabase nécessaire à la réauthentification manque dans cet environnement." };
    }
    return { enabled: true, mode: "production", message: "Projet ADEIO distant reconnu. Chaque action reste protégée par Super Admin, MFA, réauthentification et confirmation renforcée." };
  }

  return {
    enabled: false,
    mode: "disabled",
    message: "Cible distante bloquée. Seul le projet Supabase ADEIO explicitement autorisé peut utiliser cette fonctionnalité.",
  };
}

export async function getResetControlStatus(): Promise<ResetControlStatus> {
  const service = requireServiceClient();
  const { data, error } = await service.from("system_reset_control")
    .select("reset_authorized,permanently_locked,locked_at,locked_by")
    .eq("singleton", true)
    .maybeSingle();
  if (error || !data) throw new Error("RESET_CONTROL_UNAVAILABLE");
  return { resetAuthorized: data.reset_authorized, permanentlyLocked: data.permanently_locked, lockedAt: data.locked_at, lockedBy: data.locked_by };
}

async function assertResetControlEnabled() {
  const control = await getResetControlStatus();
  if (!control.resetAuthorized || control.permanentlyLocked) throw new Error("RESET_PERMANENTLY_LOCKED");
}

function requireServiceClient() {
  const client = createSupabaseServiceClient();
  if (!client) throw new Error("RESET_SERVICE_UNAVAILABLE");
  return client;
}

async function listAuthUsers(client: SupabaseClient) {
  const users: { id: string; email: string | null }[] = [];
  for (let page = 1; page <= 1000; page += 1) {
    const { data, error } = await client.auth.admin.listUsers({ page, perPage: 100 });
    if (error) throw new Error(`RESET_AUTH_INVENTORY_UNAVAILABLE:${error.code ?? "unknown"}`);
    const pageUsers = data.users.map((user) => ({ id: user.id, email: user.email ?? null }));
    users.push(...pageUsers);
    if (pageUsers.length < 100) return users;
  }
  throw new Error("RESET_AUTH_INVENTORY_TOO_LARGE");
}

async function listBucketObjects(client: SupabaseClient, bucket: string): Promise<StorageTarget[]> {
  const result: StorageTarget[] = [];
  const folders = [""];
  while (folders.length) {
    const folder = folders.shift()!;
    for (let offset = 0; ; offset += PAGE_SIZE) {
      const { data, error } = await client.storage.from(bucket).list(folder, {
        limit: PAGE_SIZE,
        offset,
        sortBy: { column: "name", order: "asc" },
      });
      if (error || !data) throw new Error(`RESET_STORAGE_INVENTORY_UNAVAILABLE:${error?.statusCode ?? "unknown"}`);
      for (const entry of data) {
        const name = folder ? `${folder}/${entry.name}` : entry.name;
        if (entry.id === null) {
          folders.push(name);
        } else {
          if (name.startsWith("/") || name.split("/").some((part) => part === ".." || part === ".")) {
            throw new Error("RESET_STORAGE_PATH_INVALID");
          }
          result.push({ bucket_id: bucket, object_name: name });
        }
      }
      if (data.length < PAGE_SIZE) break;
    }
  }
  return result.sort((a, b) => a.object_name.localeCompare(b.object_name));
}

async function buildResetAnalysis(actorId: string): Promise<ResetAnalysis> {
  const service = requireServiceClient();
  const [dbInventoryResult, authUsers, bucketsResult] = await Promise.all([
    service.rpc("get_adeio_system_reset_inventory_counts", { p_actor_id: actorId }),
    listAuthUsers(service),
    service.storage.listBuckets(),
  ]);
  if (dbInventoryResult.error || !dbInventoryResult.data) {
    const error = dbInventoryResult.error;
    const cause = error
      ? [error.code ?? "no-code", error.message, error.details].filter(Boolean).join(":")
      : "RPC returned no data";
    throw new Error(`RESET_TABLE_INVENTORY_UNAVAILABLE:${cause}`);
  }
  const dbInventory = dbInventoryResult.data as {
    table_counts?: unknown;
    super_admin_ids?: unknown;
    actor_roles?: unknown;
    actor_profile_count?: unknown;
    unclassified_tables_with_data?: unknown;
  };
  if (!dbInventory.table_counts || typeof dbInventory.table_counts !== "object" || Array.isArray(dbInventory.table_counts)) {
    throw new Error("RESET_TABLE_INVENTORY_UNAVAILABLE:RPC table_counts payload missing or invalid");
  }
  const rawCounts = dbInventory.table_counts as Record<string, unknown>;
  const missingTables = CLASSIFIED_TABLES.filter((table) => !(table in rawCounts));
  const extraTables = Object.keys(rawCounts).filter((table) => !CLASSIFIED_TABLES.includes(table as (typeof CLASSIFIED_TABLES)[number]));
  if (missingTables.length || extraTables.length) {
    throw new Error(`RESET_TABLE_INVENTORY_UNAVAILABLE:classification mismatch; missing=${missingTables.join(",") || "none"}; extra=${extraTables.join(",") || "none"}`);
  }
  const allCounts = Object.fromEntries(CLASSIFIED_TABLES.map((table) => {
    const count = Number(rawCounts[table]);
    if (!Number.isSafeInteger(count) || count < 0) {
      throw new Error(`RESET_COUNT_UNAVAILABLE:${table}:invalid count value`);
    }
    return [table, count];
  })) as Record<(typeof CLASSIFIED_TABLES)[number], number>;
  const adminRows = dbInventory.super_admin_ids;
  const actorRoles = dbInventory.actor_roles;
  const actorProfileCount = Number(dbInventory.actor_profile_count);
  const unclassifiedTables = dbInventory.unclassified_tables_with_data;
  if (!Array.isArray(adminRows) || adminRows.length !== 1 || adminRows[0] !== actorId
      || !Array.isArray(actorRoles) || !actorRoles.includes("super_admin")
      || !Number.isSafeInteger(actorProfileCount) || actorProfileCount !== 1) {
    throw new Error("RESET_SOLE_SUPER_ADMIN_CHECK_FAILED");
  }
  if (!authUsers.some((user) => user.id === actorId)) throw new Error("RESET_SOLE_SUPER_ADMIN_CHECK_FAILED");
  if (bucketsResult.error || !bucketsResult.data) throw new Error(`RESET_BUCKET_INVENTORY_UNAVAILABLE:${bucketsResult.error?.statusCode ?? "unknown"}`);
  if (!Array.isArray(unclassifiedTables)) throw new Error("RESET_TABLE_INVENTORY_UNAVAILABLE:unclassified_tables_with_data payload missing or invalid");
  if (unclassifiedTables.length > 0) throw new Error("RESET_UNCLASSIFIED_DATA_TABLES");
  const actualBuckets = bucketsResult.data.map((bucket) => bucket.name).sort();
  const expectedBuckets = [...BUCKETS].sort();
  if (JSON.stringify(actualBuckets) !== JSON.stringify(expectedBuckets)) {
    throw new Error("RESET_UNCLASSIFIED_STORAGE_BUCKET");
  }

  const authUserIds = authUsers.map((user) => user.id).filter((id) => id !== actorId).sort();
  const targetAuthAccounts = authUsers.filter((user) => user.id !== actorId).map(({ id, email }) => ({ id, email })).sort((a, b) => a.id.localeCompare(b.id));
  const storageTargets: StorageTarget[] = [];
  const storageCounts: Record<string, number> = {};
  for (const bucket of BUCKETS) {
    const objects = await listBucketObjects(service, bucket);
    storageCounts[bucket] = objects.length;
    if (PERSONAL_DATA_BUCKET_SET.has(bucket)) storageTargets.push(...objects);
  }
  storageTargets.sort((a, b) => a.bucket_id.localeCompare(b.bucket_id) || a.object_name.localeCompare(b.object_name));

  const tableCounts = Object.fromEntries(COUNT_TABLES.map((table) => {
    const preservedRows = table === "profiles" ? actorProfileCount : table === "user_roles" ? actorRoles.length : 0;
    return [table, allCounts[table] - preservedRows];
  }));
  const nonFinanceTables = new Set([
    "profiles", "user_roles", "audit_log", "members", "member_private_details",
    "membership_periods", "member_qr_tokens", "member_onboarding", "member_education_periods",
    "member_lifecycle_events", "member_card_reviews", "member_card_issuances", "executive_members",
    "executive_terms", "announcements",
  ]);
  const financialRowsToRemove = Object.entries(tableCounts)
    .filter(([table]) => !nonFinanceTables.has(table))
    .reduce((sum, [, count]) => sum + count, 0);
  const inventory: ResetInventory = {
    generatedAt: new Date().toISOString(),
    authAccountsTotal: authUsers.length,
    accountsToRemove: authUserIds.length,
    membersToRemove: tableCounts.members ?? 0,
    financialRowsToRemove,
    storageFilesToRemove: storageTargets.length,
    tableCounts,
    storageCounts,
    systemResetCounts: Object.fromEntries(SYSTEM_RESET_TABLES.map((table) => [table, allCounts[table]])),
    preservedCounts: {
      ...Object.fromEntries(PRESERVED_TABLES.map((table) => [table, allCounts[table]])),
      profiles_for_super_admin: actorProfileCount,
      user_roles_for_super_admin: actorRoles.length,
    },
    preservedRoleNames: (actorRoles as string[]).slice().sort(),
    preservedItems: [
      "Compte Super Admin courant, UUID, rôle, profil et accès",
      "Filières, établissements, postes exécutifs, catégories et années financières",
      "Paramètres système et éléments officiels de carte (signature/cachet)",
      "Documents officiels de l’association et leurs fichiers Storage",
      "Buckets Storage, tables, colonnes, relations, fonctions, RPC, RLS et permissions",
      "Historique technique des opérations de réinitialisation",
    ],
    warning: "Suppression définitive des données listées. Aucune restauration ne sera garantie.",
  };
  const fingerprint = createHash("sha256")
    .update(JSON.stringify({ actorId, inventory: { ...inventory, generatedAt: undefined }, authUserIds, storageTargets }))
    .digest("hex");
  return { inventory, fingerprint, targetAuthIds: authUserIds, targetAuthAccounts, storageTargets };
}

export async function analyzeSystemReset(actorId: string) {
  const env = getResetRuntimeStatus();
  if (!env.enabled) throw new Error("RESET_ENVIRONMENT_BLOCKED");
  await assertResetControlEnabled();
  const analysis = await buildResetAnalysis(actorId);
  return {
    inventory: analysis.inventory,
    fingerprint: analysis.fingerprint,
    analysisToken: issueAnalysisToken(actorId, analysis.fingerprint),
    targetAuthAccounts: analysis.targetAuthAccounts,
  };
}

function analysisSigningKey() {
  const key = process.env.SUPABASE_SECRET_KEY || process.env.SUPABASE_SERVICE_ROLE_KEY;
  if (!key) throw new Error("RESET_SERVICE_UNAVAILABLE");
  return key;
}

function issueAnalysisToken(actorId: string, fingerprint: string) {
  const payload = Buffer.from(JSON.stringify({ actorId, fingerprint, issuedAt: Date.now(), nonce: randomUUID() })).toString("base64url");
  const signature = createHmac("sha256", analysisSigningKey()).update(payload).digest("base64url");
  return `${payload}.${signature}`;
}

function assertFreshAnalysisToken(actorId: string, fingerprint: string, token: string) {
  const [payload, suppliedSignature, ...extra] = token.split(".");
  if (!payload || !suppliedSignature || extra.length) throw new Error("RESET_ANALYSIS_REQUIRED");
  const expectedSignature = createHmac("sha256", analysisSigningKey()).update(payload).digest();
  let actualSignature: Buffer;
  try {
    actualSignature = Buffer.from(suppliedSignature, "base64url");
  } catch {
    throw new Error("RESET_ANALYSIS_REQUIRED");
  }
  if (actualSignature.length !== expectedSignature.length || !timingSafeEqual(actualSignature, expectedSignature)) {
    throw new Error("RESET_ANALYSIS_REQUIRED");
  }

  try {
    const claims = JSON.parse(Buffer.from(payload, "base64url").toString("utf8")) as { actorId?: unknown; fingerprint?: unknown; issuedAt?: unknown };
    const age = Date.now() - Number(claims.issuedAt);
    if (claims.actorId !== actorId || claims.fingerprint !== fingerprint || !Number.isFinite(age) || age < 0 || age > RESET_ANALYSIS_MAX_AGE_MS) {
      throw new Error("RESET_ANALYSIS_STALE");
    }
  } catch (error) {
    if (error instanceof Error && error.message === "RESET_ANALYSIS_STALE") throw error;
    throw new Error("RESET_ANALYSIS_REQUIRED");
  }
}

export async function validateSystemResetStart(input: { actorId: string; password: string; fingerprint: string; analysisToken: string }) {
  const env = getResetRuntimeStatus();
  if (!env.enabled) throw new Error("RESET_ENVIRONMENT_BLOCKED");
  await assertResetControlEnabled();
  if (!input.password || !/^[a-f0-9]{64}$/.test(input.fingerprint)) throw new Error("RESET_CONFIRMATION_REQUIRED");
  assertFreshAnalysisToken(input.actorId, input.fingerprint, input.analysisToken);
  if (!(await verifyPassword(input.actorId, input.password))) throw new Error("RESET_REAUTHENTICATION_FAILED");

  const analysis = await buildResetAnalysis(input.actorId);
  if (analysis.fingerprint !== input.fingerprint) throw new Error("RESET_ANALYSIS_STALE");

  const service = requireServiceClient();
  const [{ data: runs, error: runsError }, { data: lock, error: lockError }] = await Promise.all([
    service.from("system_reset_runs").select("id,status").in("status", ["running", "failed"]).limit(1),
    service.from("system_reset_locks").select("run_id,lease_expires_at").eq("lock_id", 1).maybeSingle(),
  ]);
  if (runsError || lockError) throw new Error("RESET_PREFLIGHT_STATE_UNAVAILABLE");
  if (lock?.lease_expires_at && Date.parse(lock.lease_expires_at) > Date.now()) {
    throw new Error("RESET_ALREADY_RUNNING");
  }
  if (runs?.length) throw new Error("RESET_RESUME_REQUIRED");

  return { fingerprint: analysis.fingerprint, lockAvailable: true, noOperationInProgress: true };
}

export async function validateSystemResetResume(input: { actorId: string; password: string; fingerprint: string; analysisToken: string; runId: string }) {
  const env = getResetRuntimeStatus();
  if (!env.enabled) throw new Error("RESET_ENVIRONMENT_BLOCKED");
  await assertResetControlEnabled();
  if (!input.password || !/^[a-f0-9]{64}$/.test(input.fingerprint)) throw new Error("RESET_CONFIRMATION_REQUIRED");
  assertFreshAnalysisToken(input.actorId, input.fingerprint, input.analysisToken);
  if (!(await verifyPassword(input.actorId, input.password))) throw new Error("RESET_REAUTHENTICATION_FAILED");

  const analysis = await buildResetAnalysis(input.actorId);
  if (analysis.fingerprint !== input.fingerprint) throw new Error("RESET_ANALYSIS_STALE");

  const service = requireServiceClient();
  const [runResult, runsResult, lockResult] = await Promise.all([
    service.from("system_reset_runs")
      .select("id,initiated_by,preserved_super_admin_id,status,phase")
      .eq("id", input.runId)
      .maybeSingle(),
    service.from("system_reset_runs")
      .select("id,status")
      .in("status", ["running", "failed"]),
    service.from("system_reset_locks")
      .select("run_id,lease_expires_at")
      .eq("lock_id", 1)
      .maybeSingle(),
  ]);
  if (runResult.error || runsResult.error || lockResult.error) throw new Error("RESET_PREFLIGHT_STATE_UNAVAILABLE");

  const run = runResult.data;
  if (!run || run.initiated_by !== input.actorId || run.preserved_super_admin_id !== input.actorId || !["failed", "running"].includes(run.status)) {
    throw new Error("RESET_RUN_RESUME_FAILED");
  }
  if (runsResult.data?.some((item) => item.id !== input.runId)) throw new Error("RESET_ALREADY_RUNNING");
  if (lockResult.data?.lease_expires_at && Date.parse(lockResult.data.lease_expires_at) > Date.now()) {
    throw new Error("RESET_ALREADY_RUNNING");
  }

  return { fingerprint: analysis.fingerprint, runId: input.runId, lockAvailable: true, noOperationInProgress: true };
}

async function verifyPassword(actorId: string, password: string) {
  const service = requireServiceClient();
  const { data: account, error: accountError } = await service.auth.admin.getUserById(actorId);
  const email = account.user?.email;
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const publishableKey = process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY;
  if (accountError || !email || !url || !publishableKey) return false;

  const verifier = createClient(url, publishableKey, {
    auth: { autoRefreshToken: false, persistSession: false, detectSessionInUrl: false },
  });
  const { data, error } = await verifier.auth.signInWithPassword({ email, password });
  return !error && data.user?.id === actorId;
}

async function updateRun(service: SupabaseClient, runId: string, values: Record<string, unknown>) {
  const { error } = await service.from("system_reset_runs").update(values).eq("id", runId);
  if (error) throw new Error("RESET_PROGRESS_WRITE_FAILED");
}

type VerifyResetLease = () => Promise<void>;

async function renewResetLease(service: SupabaseClient, runId: string, actorId: string, leaseToken: string) {
  const { data, error } = await service.rpc("renew_adeio_system_reset_lock", {
    p_run_id: runId,
    p_actor_id: actorId,
    p_lease_token: leaseToken,
  });
  if (error || data !== true) throw new Error("RESET_LOCK_LOST");
}

async function advanceResetRun(service: SupabaseClient, runId: string, actorId: string, leaseToken: string, verifyLease: VerifyResetLease) {
  const { data: run, error: runError } = await service
    .from("system_reset_runs")
    .select("id,initiated_by,preserved_super_admin_id,status,phase,database_step,inventory,deletion_counts,error_code,error_detail,created_at,updated_at,completed_at")
    .eq("id", runId)
    .maybeSingle();
  if (runError || !run || run.initiated_by !== actorId || run.preserved_super_admin_id !== actorId || run.status === "completed") {
    throw new Error("RESET_RUN_NOT_FOUND");
  }

  if (run.phase === "database_pending") {
    let databaseFinished = false;
    for (let step = 0; step < 8; step += 1) {
      await verifyLease();
      const { error } = await service.rpc("purge_adeio_operational_data", { p_run_id: runId, p_actor_id: actorId, p_lease_token: leaseToken });
      if (error) {
        const failure = new Error(`RESET_DATABASE_PHASE_FAILED:${error.code ?? "unknown"}`);
        const technicalDetail = [
          `SQLSTATE ${error.code ?? "unknown"}`,
          `Message : ${error.message}`,
          error.details ? `Détail : ${error.details}` : null,
          error.hint ? `Indication : ${error.hint}` : null,
        ].filter(Boolean).join("\n");
        Object.assign(failure, { technicalDetail });
        throw failure;
      }
      await verifyLease();
      const { data: afterStep, error: stepReadError } = await service.from("system_reset_runs").select("phase").eq("id", runId).maybeSingle();
      if (stepReadError || !afterStep) throw new Error("RESET_PROGRESS_READ_FAILED");
      if (afterStep.phase !== "database_pending") {
        databaseFinished = true;
        break;
      }
    }
    if (!databaseFinished) throw new Error("RESET_DATABASE_STEP_LIMIT_REACHED");
  }

  const { data: currentRun, error: currentError } = await service
    .from("system_reset_runs")
    .select("phase,deletion_counts")
    .eq("id", runId)
    .single();
  if (currentError || !currentRun) throw new Error("RESET_RUN_NOT_FOUND");

  if (currentRun.phase === "storage_pending") {
    const { data: targets, error } = await service
      .from("system_reset_targets")
      .select("id,target_type,auth_user_id,bucket_id,object_name,status")
      .eq("run_id", runId)
      .eq("target_type", "storage_object")
      .in("status", ["pending", "failed"])
      .order("id", { ascending: true })
      .limit(MAX_TARGETS_PER_ADVANCE);
    if (error || !targets) throw new Error("RESET_TARGET_READ_FAILED");
    const buckets = [...new Set(targets.map((item) => item.bucket_id).filter((value): value is string => Boolean(value)))];
    for (const bucket of buckets) {
      const group = targets.filter((item) => item.bucket_id === bucket);
      const paths = group.map((item) => item.object_name).filter((value): value is string => Boolean(value));
      if (!paths.length) continue;
      if (!PERSONAL_DATA_BUCKET_SET.has(bucket)) throw new Error("RESET_PROTECTED_BUCKET_TARGET_REJECTED");
      await verifyLease();
      const { error: storageError } = await service.storage.from(bucket).remove(paths);
      if (storageError) {
        await service.from("system_reset_targets").update({ status: "failed", error_code: "storage-delete-failed", error_detail: storageError.message, updated_at: new Date().toISOString() }).in("id", group.map((item) => item.id));
        const failure = new Error("RESET_STORAGE_PHASE_FAILED");
        Object.assign(failure, { technicalDetail: storageError.message });
        throw failure;
      }
      await verifyLease();
      const { error: markError } = await service.from("system_reset_targets").update({ status: "deleted", error_code: null, error_detail: null, updated_at: new Date().toISOString() }).in("id", group.map((item) => item.id));
      if (markError) throw new Error("RESET_PROGRESS_WRITE_FAILED");
    }
    const { count, error: pendingError } = await service
      .from("system_reset_targets")
      .select("id", { count: "exact", head: true })
      .eq("run_id", runId)
      .eq("target_type", "storage_object")
      .neq("status", "deleted");
    if (pendingError || count === null) throw new Error("RESET_TARGET_READ_FAILED");
    if (count === 0) await updateRun(service, runId, { phase: "auth_pending", updated_at: new Date().toISOString() });
  }

  const { data: phaseRun, error: phaseReadError } = await service.from("system_reset_runs").select("phase,deletion_counts").eq("id", runId).single();
  if (phaseReadError || !phaseRun) throw new Error("RESET_RUN_NOT_FOUND");

  if (phaseRun.phase === "auth_pending") {
    const { data: targets, error } = await service
      .from("system_reset_targets")
      .select("id,target_type,auth_user_id,bucket_id,object_name,status")
      .eq("run_id", runId)
      .eq("target_type", "auth_user")
      .in("status", ["pending", "failed"])
      .order("id", { ascending: true })
      .limit(10);
    if (error || !targets) throw new Error("RESET_TARGET_READ_FAILED");
    for (const target of targets) {
      if (!target.auth_user_id || target.auth_user_id === actorId) throw new Error("RESET_AUTH_TARGET_INVALID");
      await verifyLease();
      const { data: authUser, error: lookupError } = await service.auth.admin.getUserById(target.auth_user_id);
      if (lookupError && lookupError.status !== 404) {
        await service.from("system_reset_targets").update({ status: "failed", error_code: "auth-lookup-failed", error_detail: lookupError.message, updated_at: new Date().toISOString() }).eq("id", target.id);
        const failure = new Error("RESET_AUTH_PHASE_FAILED");
        Object.assign(failure, { technicalDetail: lookupError.message });
        throw failure;
      }
      if (authUser.user) {
        await verifyLease();
        const { error: deleteError } = await service.auth.admin.deleteUser(target.auth_user_id, false);
        if (deleteError) {
          await service.from("system_reset_targets").update({ status: "failed", error_code: "auth-delete-failed", error_detail: deleteError.message, updated_at: new Date().toISOString() }).eq("id", target.id);
          const failure = new Error("RESET_AUTH_PHASE_FAILED");
          Object.assign(failure, { technicalDetail: deleteError.message });
          throw failure;
        }
      }
      await verifyLease();
      const { error: markError } = await service.from("system_reset_targets").update({ status: "deleted", error_code: null, error_detail: null, updated_at: new Date().toISOString() }).eq("id", target.id);
      if (markError) throw new Error("RESET_PROGRESS_WRITE_FAILED");
    }
    const { count, error: pendingError } = await service
      .from("system_reset_targets")
      .select("id", { count: "exact", head: true })
      .eq("run_id", runId)
      .eq("target_type", "auth_user")
      .neq("status", "deleted");
    if (pendingError || count === null) throw new Error("RESET_TARGET_READ_FAILED");
    if (count === 0) await updateRun(service, runId, { phase: "verifying", updated_at: new Date().toISOString() });
  }

  const { data: finalRun, error: finalRunError } = await service
    .from("system_reset_runs")
    .select("id,status,phase,database_step,deletion_counts,inventory")
    .eq("id", runId)
    .single();
  if (finalRunError || !finalRun) throw new Error("RESET_RUN_NOT_FOUND");
  if (finalRun.phase === "verifying") {
    await verifyLease();
    const finalAnalysis = await buildResetAnalysis(actorId);
    if (finalAnalysis.inventory.accountsToRemove !== 0 || finalAnalysis.inventory.membersToRemove !== 0 || finalAnalysis.inventory.financialRowsToRemove !== 0 || finalAnalysis.inventory.storageFilesToRemove !== 0) {
      throw new Error("RESET_FINAL_VERIFICATION_FAILED");
    }
    const protectedCountsBefore = (finalRun.inventory as { preservedCounts?: Record<string, number> }).preservedCounts ?? {};
    if (JSON.stringify(finalAnalysis.inventory.preservedCounts) !== JSON.stringify(protectedCountsBefore)) {
      throw new Error("RESET_PRESERVED_DATA_VERIFICATION_FAILED");
    }
    const protectedStorageBefore = (finalRun.inventory as { storageCounts?: Record<string, number> }).storageCounts ?? {};
    if (finalAnalysis.inventory.storageCounts["member-card-official-assets"] !== protectedStorageBefore["member-card-official-assets"] || finalAnalysis.inventory.storageCounts["official-documents"] !== protectedStorageBefore["official-documents"]) {
      throw new Error("RESET_PRESERVED_DATA_VERIFICATION_FAILED");
    }
    const protectedRolesBefore = (finalRun.inventory as { preservedRoleNames?: string[] }).preservedRoleNames ?? [];
    if (JSON.stringify(finalAnalysis.inventory.preservedRoleNames) !== JSON.stringify(protectedRolesBefore)) {
      throw new Error("RESET_PRESERVED_DATA_VERIFICATION_FAILED");
    }
    const { data: totals, error: totalsError } = await service.from("system_reset_targets").select("target_type,status").eq("run_id", runId);
    if (totalsError || !totals || totals.some((item) => item.status !== "deleted")) throw new Error("RESET_TARGETS_INCOMPLETE");
    const targetSummary = {
      auth_accounts: totals.filter((item) => item.target_type === "auth_user").length,
      storage_objects: totals.filter((item) => item.target_type === "storage_object").length,
    };
    const finalReport = { ...finalRun.deletion_counts, ...targetSummary };
    await verifyLease();
    const { data: completion, error: completionError } = await service.rpc("complete_adeio_system_reset", {
      p_run_id: runId,
      p_actor_id: actorId,
      p_lease_token: leaseToken,
      p_final_report: finalReport,
    });
    if (completionError || !completion) throw new Error("RESET_FINAL_VERIFICATION_FAILED");
    return { status: "completed" as const, runId, phase: "completed", deletionCounts: completion as Record<string, number>, inventory: finalRun.inventory as ResetInventory };
  }

  const { data: progressTargets, error: progressError } = await service
    .from("system_reset_targets")
    .select("target_type,status")
    .eq("run_id", runId);
  if (progressError || !progressTargets) throw new Error("RESET_TARGET_READ_FAILED");
  const pendingTargets = progressTargets.filter((item) => item.status !== "deleted").length;
  return {
    status: "running" as const,
    runId,
    phase: finalRun.phase,
    databaseStep: finalRun.database_step,
    pendingTargets,
    deletionCounts: finalRun.deletion_counts as Record<string, number>,
    inventory: finalRun.inventory as ResetInventory,
  };
}

export async function executeSystemReset(input: {
  actorId: string;
  password: string;
  confirmationPhrase: string;
  finalConfirmation: boolean;
  fingerprint?: string;
  analysisToken: string;
  runId?: string;
}) {
  const env = getResetRuntimeStatus();
  if (!env.enabled) throw new Error("RESET_ENVIRONMENT_BLOCKED");
  await assertResetControlEnabled();
  if (input.confirmationPhrase !== RESET_CONFIRMATION_PHRASE || input.finalConfirmation !== true || input.password.length < 1) {
    throw new Error("RESET_CONFIRMATION_REQUIRED");
  }
  if (!input.fingerprint) throw new Error("RESET_ANALYSIS_REQUIRED");
  assertFreshAnalysisToken(input.actorId, input.fingerprint, input.analysisToken);
  if (!(await verifyPassword(input.actorId, input.password))) throw new Error("RESET_REAUTHENTICATION_FAILED");

  const service = requireServiceClient();
  let runId = input.runId;
  const analysis = await buildResetAnalysis(input.actorId);
  if (analysis.fingerprint !== input.fingerprint) throw new Error("RESET_ANALYSIS_STALE");

  if (!runId) {
    const { data: run, error } = await service.rpc("create_adeio_system_reset_run", {
      p_actor_id: input.actorId,
      p_inventory: analysis.inventory,
      p_auth_user_ids: analysis.targetAuthIds,
      p_storage_targets: analysis.storageTargets,
    });
    if (error?.code === "23505") throw new Error("RESET_ALREADY_RUNNING");
    if (error || typeof run !== "string") throw new Error("RESET_RUN_CREATE_FAILED");
    runId = run;
  } else {
    const { data: run, error: runError } = await service
      .from("system_reset_runs")
      .select("id,initiated_by,preserved_super_admin_id,status")
      .eq("id", runId)
      .maybeSingle();
    if (runError) throw new Error("RESET_PREFLIGHT_STATE_UNAVAILABLE");
    if (!run || run.initiated_by !== input.actorId || run.preserved_super_admin_id !== input.actorId || !["failed", "running"].includes(run.status)) {
      throw new Error("RESET_RUN_RESUME_FAILED");
    }
  }

  const leaseToken = randomUUID();
  const { data: acquired, error: lockError } = await service.rpc("acquire_adeio_system_reset_lock", {
    p_run_id: runId,
    p_actor_id: input.actorId,
    p_lease_token: leaseToken,
  });
  if (lockError || acquired !== true) {
    if (!input.runId) {
      await service.from("system_reset_runs")
        .update({ status: "failed", error_code: "RESET_LOCK_ACQUISITION_FAILED", updated_at: new Date().toISOString() })
        .eq("id", runId)
        .eq("initiated_by", input.actorId)
        .eq("status", "running");
    }
    throw new Error("RESET_ALREADY_RUNNING");
  }

  let leaseLost = false;
  let heartbeatInFlight: Promise<void> | null = null;
  const verifyLease: VerifyResetLease = async () => {
    if (leaseLost) throw new Error("RESET_LOCK_LOST");
    await assertResetControlEnabled();
    await renewResetLease(service, runId!, input.actorId, leaseToken);
  };
  const heartbeat = setInterval(() => {
    if (heartbeatInFlight || leaseLost) return;
    heartbeatInFlight = renewResetLease(service, runId!, input.actorId, leaseToken)
      .catch(() => { leaseLost = true; })
      .finally(() => { heartbeatInFlight = null; });
  }, 30_000);
  heartbeat.unref?.();

  try {
    if (input.runId) {
      const { error: runError } = await service
        .from("system_reset_runs")
        .update({ status: "running", error_code: null, error_detail: null, updated_at: new Date().toISOString() })
        .eq("id", runId)
        .eq("initiated_by", input.actorId)
        .eq("status", "failed");
      if (runError) throw new Error("RESET_RUN_RESUME_FAILED");
      const { error: targetError } = await service
        .from("system_reset_targets")
        .update({ status: "pending", error_code: null, error_detail: null, updated_at: new Date().toISOString() })
        .eq("run_id", runId)
        .eq("status", "failed");
      if (targetError) throw new Error("RESET_RUN_RESUME_FAILED");
    }
    return await advanceResetRun(service, runId, input.actorId, leaseToken, verifyLease);
  } catch (error) {
    const message = error instanceof Error ? error.message : "RESET_OPERATION_FAILED";
    const technicalDetail = error instanceof Error && "technicalDetail" in error && typeof error.technicalDetail === "string"
      ? error.technicalDetail
      : null;
    if (!leaseLost) {
      try {
        await verifyLease();
        await service.from("system_reset_runs").update({ status: "failed", error_code: message, error_detail: technicalDetail, updated_at: new Date().toISOString() }).eq("id", runId);
      } catch {
        // Never let a runner that lost its lease overwrite the current run state.
      }
    }
    const { data: failedRun } = await service.from("system_reset_runs").select("inventory,deletion_counts,phase,database_step,error_detail").eq("id", runId).maybeSingle();
    return { status: "failed" as const, runId, errorCode: message, errorDetail: failedRun?.error_detail ?? technicalDetail, inventory: failedRun?.inventory as ResetInventory | undefined, deletionCounts: failedRun?.deletion_counts as Record<string, number> | undefined, phase: failedRun?.phase, databaseStep: failedRun?.database_step };
  } finally {
    clearInterval(heartbeat);
    await heartbeatInFlight;
    await service.rpc("release_adeio_system_reset_lock", { p_run_id: runId, p_lease_token: leaseToken });
  }
}

export async function getLatestResetRun(actorId: string) {
  const env = getResetRuntimeStatus();
  if (!env.enabled) return { run: null, runtime: env };
  const service = requireServiceClient();
  const { data: run, error } = await service
    .from("system_reset_runs")
    .select("id,status,phase,database_step,inventory,deletion_counts,error_code,error_detail,created_at,updated_at,completed_at")
    .eq("initiated_by", actorId)
    .order("created_at", { ascending: false })
    .limit(1)
    .maybeSingle();
  if (error) throw new Error("RESET_STATUS_UNAVAILABLE");
  if (!run) return { run: null, runtime: env };
  const { count, error: targetError } = await service
    .from("system_reset_targets")
    .select("id", { count: "exact", head: true })
    .eq("run_id", run.id)
    .neq("status", "deleted");
  if (targetError || count === null) throw new Error("RESET_STATUS_UNAVAILABLE");
  return { run: { ...run, pendingTargets: count } as ResetRun, runtime: env };
}
