import Link from "next/link";
import { notFound, redirect } from "next/navigation";
import { z } from "zod";
import { getSignedInUser, hasRequiredMfa } from "@/lib/auth";
import { cancelMemberDeletionPreparationAction, resumeMemberDeletionAction } from "../actions";

export default async function MemberDeletionPage({ params, searchParams }: { params: Promise<{ id: string }>; searchParams: Promise<{ erreur?: string }> }) {
  const { supabase, user, roles } = await getSignedInUser();
  if (!supabase || !user || !roles.includes("super_admin")) redirect("/admin");
  if (!await hasRequiredMfa(supabase, user.id)) redirect("/auth/mfa?next=/admin/suppressions");
  const { id } = await params;
  if (!z.string().uuid().safeParse(id).success) notFound();
  const { data: operation, error } = await supabase.from("member_deletion_operations").select("*").eq("id", id).eq("owner_id", user.id).maybeSingle();
  if (error) return <p role="alert">Le suivi est indisponible : {error.message}</p>;
  if (!operation) notFound();
  const [storageCount, authCount] = await Promise.all([
    supabase.from("member_deletion_targets").select("id", { head: true, count: "exact" }).eq("operation_id", id).eq("kind", "storage").eq("done", false),
    supabase.from("member_deletion_targets").select("id", { head: true, count: "exact" }).eq("operation_id", id).eq("kind", "auth").eq("done", false),
  ]);
  const targetsError = storageCount.error ?? authCount.error;
  const { erreur } = await searchParams;
  // eslint-disable-next-line react-hooks/purity -- Server-only request clock; lease enforcement remains in SQL.
  const busy = operation.status === "running" && Date.parse(operation.lease_expires_at ?? "") > Date.now();
  const terminal = ["completed", "cancelled"].includes(operation.status);
  const preview = operation.preview as Record<string, string | number>;
  const lastError = operation.last_error as { code?: string; message?: string; step?: string } | null;
  const complete = (kind: string) => !targetsError && (kind === "storage" ? storageCount.count : authCount.count) === 0;
  return <div className="admin-card member-deletion-form">
    <Link href="/admin/suppressions">Retour au suivi des suppressions</Link>
    <h1>{operation.status === "completed" ? "Suppression vérifiée" : "Suppression de membre : préparation et suivi"}</h1>
    <p>Opération {id} · Membre {operation.member_id}</p>
    <p>{preview.member_name} {preview.member_number} · {operation.finance_mode === "keep" ? "Finances conservées" : "Finances liées à supprimer"}</p>
    <p>{preview.dues} échéances · {preview.payments} paiements · {preview.transactions} écritures · {preview.files} fichiers personnels</p>
    <p>Motif : {operation.reason}</p>
    <p>Compte Super Admin conservé : {user.email} ({user.id}).</p>
    <p>Le Super Admin, les autres comptes, les fichiers officiels et les bilans publiés sont conservés. La suppression financière est refusée si un bilan publié couvre les données.</p>
    <ol><li>Préparation : enregistrée</li><li>Base et audit : {operation.database_done ? "terminés" : "à traiter"}</li>
      <li>Fichiers personnels : {complete("storage") && operation.database_done ? "terminés" : "à traiter"}</li>
      <li>Compte Auth : {complete("auth") && operation.database_done ? "terminé" : "à traiter"}</li>
      <li>Vérification finale : {operation.status === "completed" ? "réussie" : "non terminée"}</li></ol>
    {(erreur || targetsError) && <p role="alert" className="form-error">{erreur ?? targetsError?.message}</p>}
    {lastError && <p role="alert">Étape {lastError.step} · {lastError.code} : {lastError.message}</p>}
    <details><summary>Historique technique des étapes et interruptions</summary><pre style={{ whiteSpace: "pre-wrap", fontSize: 14 }}>{JSON.stringify(operation.events, null, 2)}</pre></details>
    {busy && <p>Une exécution détient le verrou. Actualisez après son retour ou son expiration : {operation.lease_expires_at}.</p>}
    {!terminal && <form action={resumeMemberDeletionAction} className="member-deletion-form">
      <input type="hidden" name="operation_id" value={id} />
      <p>Action irréversible. Les cibles sont traitées par lots limités, avec un résultat enregistré après chaque cible. Une interruption conserve les étapes terminées.</p>
      <label>Saisissez SUPPRIMER CE MEMBRE<input name="confirmation" pattern="SUPPRIMER CE MEMBRE" required autoComplete="off" /></label>
      <label><input type="checkbox" name="confirmed" required /> Je confirme ce périmètre et comprends les conséquences.</label>
      <button className="button-danger" type="submit" disabled={busy || !!targetsError}>{operation.database_done ? "Poursuivre les étapes restantes" : "Confirmer et commencer"}</button>
    </form>}
    {!terminal && !operation.database_done && <form action={cancelMemberDeletionPreparationAction}>
      <input type="hidden" name="operation_id" value={id} /><button className="button-secondary" disabled={busy}>Annuler cette préparation sans supprimer les données</button>
    </form>}
  </div>;
}
