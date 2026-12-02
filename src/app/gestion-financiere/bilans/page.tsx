import Link from "next/link";
import { FileBarChart2, FileText, Plus } from "lucide-react";
import { getSignedInUser } from "@/lib/auth";
import { formatFinancialDate } from "@/lib/finance";
import { FinanceSubmitButton } from "@/components/finance-submit-button";
import { PaginationLinks } from "@/components/pagination-links";
import { createFinancialReportDraftAction } from "@/app/gestion-financiere/actions";
import { FinancialReportActions } from "@/components/financial-report-actions";

type Props = { searchParams: Promise<{ statut?: string; erreur?: string; page?: string }> };

const statusMessages: Record<string, string> = {
  "brouillon-cree": "Le brouillon a été créé.",
  "brouillon-enregistre": "Le brouillon a été enregistré.",
  "rapport-publie": "Le rapport a été publié et est disponible aux membres.",
  "nouvelle-version": "Une nouvelle version de travail a été créée.",
  "bilan-retire": "Le bilan a été retiré. Les membres ne le voient plus.",
  "bilan-republie": "Le bilan a été republié.",
  "bilan-remplace": "La nouvelle version a été publiée et l’ancienne marquée comme remplacée.",
  "bilan-supprime": "Le bilan a été supprimé.",
  "bilan-supprime-fichier-orphelin": "Le bilan a été supprimé de la base, mais son ancien fichier n’a pas pu être supprimé. Il sera traité par le nettoyage des fichiers orphelins.",
};
const errorMessages: Record<string, string> = {
  "periode-invalide": "Vérifiez les dates de début et de fin du rapport.",
  "creation-impossible": "Le brouillon n’a pas pu être créé. Vérifiez les droits du Trésorier et réessayez.",
  "version-impossible": "La nouvelle version n’a pas pu être créée.",
  "version-existe": "Une nouvelle version existe déjà à partir de ce rapport. Ouvrez le brouillon le plus récent.",
  "rapport-invalide": "La période ou le contenu du rapport est invalide. Ouvrez le brouillon, vérifiez les valeurs et réessayez.",
  "motif-invalide": "Le motif est obligatoire et doit contenir au moins 10 caractères.",
  "bilan-etat-incompatible": "Le statut actuel du bilan ne permet pas cette action.",
  "bilan-version-liee": "Cette version conserve une version suivante. Supprimez d’abord la version la plus récente.",
  "action-bilan-impossible": "L’action n’a pas pu être exécutée. Vérifiez les droits et réessayez.",
};
const reportStatusLabel: Record<string, string> = { draft: "Brouillon", published: "Publié", withdrawn: "Retiré", replaced: "Remplacé" };

export default async function FinanceReportsPage({ searchParams }: Props) {
  const [{ supabase, user, roles }, params] = await Promise.all([getSignedInUser(), searchParams]);
  if (!supabase || !user) return null;
  const page = Math.max(1, Math.min(10000, Number.parseInt(params.page ?? "1", 10) || 1));
  const pageSize = 20;
  const { data: reportRows } = await supabase.from("financial_reports")
    .select("id,title,period_start,period_end,published_at,created_at,updated_at,created_by,author_name,published_by,version,previous_version_id,report_data,status,withdrawn_at,withdrawn_by,withdrawal_reason,republished_at,republished_by,republication_reason,replaced_at,replaced_by,replacement_reason,replaced_by_report_id")
    .order("created_at", { ascending: false }).order("id", { ascending: false })
    .range((page - 1) * pageSize, (page - 1) * pageSize + pageSize);
  const reports = (reportRows ?? []).slice(0, pageSize);
  const actorIds = [...new Set(reports.flatMap((report) => [report.created_by, report.withdrawn_by, report.republished_by, report.replaced_by]).filter((id): id is string => Boolean(id)))];
  const { data: authors } = actorIds.length
    ? await supabase.from("profiles").select("user_id,display_name").in("user_id", actorIds)
    : { data: [] as { user_id: string; display_name: string | null }[] };
  const names = new Map((authors ?? []).map((author) => [author.user_id, author.display_name]));
  const canCreate = roles.includes("treasurer") && !roles.includes("super_admin");
  const canManageReports = roles.some((role) => ["treasurer", "auditor", "super_admin"].includes(role));

  return <>
    <div className="admin-page-heading"><div><div className="eyebrow eyebrow-green">TRANSPARENCE FINANCIÈRE</div><h1>Bilans financiers</h1><p>Créez un rapport manuel unique pour l’association, enregistrez un brouillon ou publiez-le directement aux membres.</p></div><span className="admin-heading-mark"><FileBarChart2 size={20} /></span></div>
    {params.statut && statusMessages[params.statut] && <div role="status" className="form-success finance-alert">{statusMessages[params.statut]}</div>}
    {params.erreur && errorMessages[params.erreur] && <div role="alert" className="form-error finance-alert">{errorMessages[params.erreur]}</div>}
    {canCreate && <div className="admin-card financial-report-create-card">
      <div className="admin-card-heading"><div><h2><Plus size={18} /> Nouveau rapport financier</h2><p>Choisissez la période. Le tableau sera saisi manuellement et ne sera pas alimenté depuis le livre de caisse.</p></div></div>
      <form action={createFinancialReportDraftAction} className="admin-form finance-form financial-report-create-form">
        <div className="admin-form-grid"><div><label htmlFor="report-period-start">Date de début</label><input id="report-period-start" name="period_start" type="date" required /></div><div><label htmlFor="report-period-end">Date de fin</label><input id="report-period-end" name="period_end" type="date" required /></div></div>
        <p className="financial-report-title-preview">Titre généré automatiquement : <strong>RAPPORT FINANCIER [DATE DE DÉBUT] AU [DATE DE FIN]</strong></p>
        <FinanceSubmitButton pendingLabel="Création du brouillon…">Créer un brouillon</FinanceSubmitButton>
      </form>
    </div>}

    <div className="admin-card">
      <div className="admin-card-heading"><div><h2><FileText size={17} /> Historique des rapports</h2><p>Les publications restent immuables. Les retraits et corrections sont tracés avec leur motif.</p></div></div>
      <div className="admin-list financial-report-history-list">{reports.map((report) => {
        const isPublished = report.status === "published";
        const author = report.author_name?.trim() || (report.created_by ? names.get(report.created_by)?.trim() : null) || "Auteur non renseigné";
        const status = report.status ?? (report.published_at ? "published" : "draft");
        return <article className="admin-list-row financial-report-history-row" key={report.id}>
          <div className="financial-report-history-copy"><div className="financial-report-history-title"><h3>{report.title}</h3><span className={`status-chip financial-report-status-${status}`}>{reportStatusLabel[status] ?? status}</span><span className="financial-report-version">Version {report.version ?? 1}</span></div>
            <p>Période : {formatFinancialDate(report.period_start)} – {formatFinancialDate(report.period_end)} · Créé le {formatFinancialDate(report.created_at)} · {author}{report.published_at ? ` · Publié le ${formatFinancialDate(report.published_at)}` : ""}</p>
            {report.withdrawal_reason && <p>Retiré le {formatFinancialDate(report.withdrawn_at)} par {report.withdrawn_by ? names.get(report.withdrawn_by)?.trim() || "Utilisateur financier" : "Utilisateur financier"} · Motif : {report.withdrawal_reason}</p>}
            {report.republication_reason && <p>Republication le {formatFinancialDate(report.republished_at)} par {report.republished_by ? names.get(report.republished_by)?.trim() || "Utilisateur financier" : "Utilisateur financier"} · Motif : {report.republication_reason}</p>}
            {report.replacement_reason && <p>Corrigé le {formatFinancialDate(report.replaced_at)} par {report.replaced_by ? names.get(report.replaced_by)?.trim() || "Utilisateur financier" : "Utilisateur financier"} · Motif : {report.replacement_reason}</p>}
            {report.replaced_by_report_id && <small>Nouvelle version enregistrée : {report.replaced_by_report_id}</small>}
          </div>
          <div className="financial-report-history-actions">
            {isPublished && <><Link className="button-secondary" href={`/finances/rapports/${report.id}`}>Consulter</Link><a className="text-link" href={`/api/finances/reports/${report.id}`} target="_blank" rel="noreferrer">PDF</a><a className="text-link" href={`/api/finances/reports/${report.id}/excel`}>Excel</a></>}
            {canCreate && status === "draft" && <Link className="button-secondary" href={`/gestion-financiere/bilans/${report.id}`}>Ouvrir le brouillon</Link>}
            {canManageReports && <><Link className="button-secondary" href={`/gestion-financiere/bilans/${report.id}`}>Détails</Link><FinancialReportActions reportId={report.id} status={status} /></>}
          </div>
        </article>;
      })}{!reports.length && <p className="admin-empty">Aucun rapport n’a encore été créé.</p>}</div>
      <PaginationLinks pathname="/gestion-financiere/bilans" page={page} hasNext={(reportRows?.length ?? 0) > pageSize} />
    </div>
  </>;
}
