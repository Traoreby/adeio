import Link from "next/link";
import { notFound, redirect } from "next/navigation";
import { ArrowLeft, Download, FileBarChart2 } from "lucide-react";
import { getSignedInUser } from "@/lib/auth";
import { formatFinancialDate } from "@/lib/finance";
import { calculateFinancialReportData, createBlankFinancialReportData, isFinancialReportData } from "@/lib/financial-report";
import { FinancialReportEditor } from "@/components/financial-report-editor";
import { FinancialReportActions } from "@/components/financial-report-actions";
import { FinancialReportTable } from "@/components/financial-report-table";
import { publishManualFinancialReportAction, replaceFinancialReportAction, saveFinancialReportDraftAction } from "@/app/gestion-financiere/actions";

type Props = { params: Promise<{ id: string }>; searchParams: Promise<{ statut?: string; erreur?: string; mode?: string }> };
const financeRoles = ["treasurer", "auditor", "super_admin"];
const messages: Record<string, string> = {
  "rapport-invalide": "Vérifiez les champs numériques, les dates et le motif. Ajoutez au moins une information avant de publier.",
  "enregistrement-impossible": "Le brouillon n’a pas pu être enregistré. Il a peut-être déjà été publié ou votre session doit être actualisée.",
  "publication-impossible": "Le rapport n’a pas pu être publié. Vérifiez son contenu et réessayez.",
  "motif-invalide": "Le motif est obligatoire et doit contenir au moins 10 caractères.",
  "acces-refuse": "Cette action est réservée au Trésorier, au Commissaire aux comptes et au Super Admin.",
  "bilan-etat-incompatible": "Le statut actuel du bilan ne permet pas cette action.",
  "bilan-version-liee": "Cette version conserve une version suivante. Supprimez d’abord la version la plus récente.",
  "action-bilan-impossible": "L’action n’a pas pu être exécutée. Vérifiez le journal et réessayez.",
};
const statusLabel: Record<string, string> = { draft: "Brouillon", published: "Publié", withdrawn: "Retiré", replaced: "Remplacé" };

export default async function ManageFinancialReportPage({ params, searchParams }: Props) {
  const [{ id }, query, { supabase, user, roles }] = await Promise.all([params, searchParams, getSignedInUser()]);
  if (!supabase || !user) return null;
  if (!roles.some((role) => financeRoles.includes(role))) redirect("/espace-membre?erreur=acces-refuse");
  const { data: report, error } = await supabase.from("financial_reports")
    .select("id,title,period_start,period_end,summary,published_at,published_by,created_at,created_by,author_name,version,previous_version_id,report_data,status,withdrawn_at,withdrawn_by,withdrawal_reason,republished_at,republished_by,republication_reason,replaced_at,replaced_by,replacement_reason,replaced_by_report_id,snapshot_hash")
    .eq("id", id).maybeSingle();
  if (error || !report) notFound();

  if (report.status === "draft") {
    if (!roles.includes("treasurer") || roles.includes("super_admin")) redirect("/gestion-financiere/bilans");
    const data = calculateFinancialReportData(isFinancialReportData(report.report_data) ? report.report_data : createBlankFinancialReportData());
    return <>
      <div className="admin-page-heading"><div><div className="eyebrow eyebrow-green">BROUILLON · RAPPORT MANUEL</div><h1>{report.title}</h1><p>Renseignez les lignes. La publication fige un instantané du rapport.</p></div><span className="admin-heading-mark"><FileBarChart2 size={20} /></span></div>
      {query.statut === "brouillon-cree" && <div role="status" className="form-success finance-alert">Brouillon créé. Vous pouvez compléter le tableau.</div>}
      {query.statut === "brouillon-enregistre" && <div role="status" className="form-success finance-alert">Brouillon enregistré.</div>}
      {query.erreur && messages[query.erreur] && <div role="alert" className="form-error finance-alert">{messages[query.erreur]}</div>}
      <p className="financial-report-editor-back"><Link className="text-link" href="/gestion-financiere/bilans"><ArrowLeft size={16} /> Retour à l’historique</Link></p>
      <div className="admin-card"><FinancialReportEditor reportId={report.id} title={report.title} periodStart={report.period_start} periodEnd={report.period_end} initialData={data} saveAction={saveFinancialReportDraftAction} publishAction={publishManualFinancialReportAction} /></div>
    </>;
  }

  if (query.mode === "remplacer") {
    if (report.status !== "published") redirect(`/gestion-financiere/bilans/${id}`);
    if (!isFinancialReportData(report.report_data)) redirect(`/gestion-financiere/bilans/${id}?erreur=rapport-invalide`);
    return <>
      <div className="admin-page-heading"><div><div className="eyebrow eyebrow-green">CORRECTION · VERSION {report.version + 1}</div><h1>Remplacer « {report.title} »</h1><p>La nouvelle version gardera la même période. Après publication, les membres verront la version corrigée et l’ancienne dans son historique.</p></div><span className="admin-heading-mark"><FileBarChart2 size={20} /></span></div>
      <p className="financial-report-editor-back"><Link className="text-link" href={`/gestion-financiere/bilans/${report.id}`}><ArrowLeft size={16} /> Retour au bilan</Link></p>
      <div className="admin-card"><FinancialReportEditor reportId={report.id} title={report.title} periodStart={report.period_start} periodEnd={report.period_end} initialData={calculateFinancialReportData(report.report_data)} saveAction={replaceFinancialReportAction} publishAction={replaceFinancialReportAction} replacementAction={replaceFinancialReportAction} /></div>
    </>;
  }

  const actorIds = [report.withdrawn_by, report.republished_by, report.replaced_by].filter((value): value is string => Boolean(value));
  const { data: actors } = actorIds.length ? await supabase.from("profiles").select("user_id,display_name").in("user_id", actorIds) : { data: [] as { user_id: string; display_name: string | null }[] };
  const actorNames = new Map((actors ?? []).map((actor) => [actor.user_id, actor.display_name?.trim() || "Utilisateur financier"]));
  const data = isFinancialReportData(report.report_data) ? report.report_data : null;

  return <>
    <div className="admin-page-heading"><div><div className="eyebrow eyebrow-green">ARCHIVE FINANCIÈRE · VERSION {report.version}</div><h1>{report.title}</h1><p>Période du {formatFinancialDate(report.period_start)} au {formatFinancialDate(report.period_end)}</p></div><span className="admin-heading-mark"><FileBarChart2 size={20} /></span></div>
    {query.statut && <div role="status" className="form-success finance-alert">{({ "bilan-retire": "Le bilan a été retiré. Les membres ne le voient plus.", "bilan-republie": "Le bilan a été republié.", "bilan-remplace": "La nouvelle version a été publiée et l’ancienne marquée comme remplacée.", "nouvelle-version": "La nouvelle version de travail a été créée." } as Record<string, string>)[query.statut] ?? "Action terminée."}</div>}
    {query.erreur && messages[query.erreur] && <div role="alert" className="form-error finance-alert">{messages[query.erreur]}</div>}
    <p className="financial-report-editor-back"><Link className="text-link" href="/gestion-financiere/bilans"><ArrowLeft size={16} /> Retour à l’historique</Link></p>
    <section className="admin-card financial-report-status-card">
      <div className="financial-report-history-title"><h2>{statusLabel[report.status] ?? report.status}</h2><span className={`status-chip financial-report-status-${report.status}`}>{statusLabel[report.status] ?? report.status}</span></div>
      <p>Créé le {formatFinancialDate(report.created_at)} · {report.author_name || "Auteur non renseigné"}{report.published_at ? ` · Publié le ${formatFinancialDate(report.published_at)}` : ""}</p>
      {report.withdrawal_reason && <p>Motif du retrait : {report.withdrawal_reason}</p>}
      {report.withdrawn_at && <p>Retiré le {formatFinancialDate(report.withdrawn_at)} par {report.withdrawn_by ? actorNames.get(report.withdrawn_by) ?? "Utilisateur financier" : "Utilisateur financier"}</p>}
      {report.republication_reason && <p>Republication le {formatFinancialDate(report.republished_at)} par {report.republished_by ? actorNames.get(report.republished_by) ?? "Utilisateur financier" : "Utilisateur financier"} · Motif : {report.republication_reason}</p>}
      {report.replacement_reason && <p>Motif du remplacement : {report.replacement_reason}</p>}
      {report.replaced_at && <p>Corrigé le {formatFinancialDate(report.replaced_at)} par {report.replaced_by ? actorNames.get(report.replaced_by) ?? "Utilisateur financier" : "Utilisateur financier"}</p>}
      {report.replaced_by_report_id && <p>Nouvelle version : <Link className="text-link" href={`/gestion-financiere/bilans/${report.replaced_by_report_id}`}>consulter la version {report.version + 1}</Link></p>}
      {report.previous_version_id && <p>Version précédente : <Link className="text-link" href={`/gestion-financiere/bilans/${report.previous_version_id}`}>consulter l’historique</Link></p>}
      {report.status === "published" && <p>Pour corriger un paiement de cette période : retirez ce bilan, corrigez le paiement, puis republiez le bilan après vérification.</p>}
      {report.status === "withdrawn" && <p>Le bilan n’est plus visible par les membres. Vous pouvez corriger les paiements de sa période, puis le republier après vérification.</p>}
      {report.status === "published" && <div className="financial-report-history-actions"><a className="button-secondary" href={`/api/finances/reports/${report.id}`}><Download size={16} /> PDF</a><a className="button-secondary" href={`/api/finances/reports/${report.id}/excel`}><Download size={16} /> Excel</a></div>}
      <FinancialReportActions reportId={report.id} status={report.status} />
    </section>
    {data ? <div className="admin-card financial-report-public-card"><FinancialReportTable data={data} /></div> : <div className="admin-card"><p>Ce bilan historique ne contient pas de tableau manuel. {report.status === "published" && report.summary}</p></div>}
  </>;
}
