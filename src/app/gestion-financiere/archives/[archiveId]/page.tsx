import Link from "next/link";
import { ArrowLeft, ArrowRight } from "lucide-react";
import { notFound } from "next/navigation";
import { getSignedInUser } from "@/lib/auth";
import { formatFinancialDate, formatInr } from "@/lib/finance";
import { PaginationLinks } from "@/components/pagination-links";

type Props = { params: Promise<{ archiveId: string }>; searchParams: Promise<{ plan?: string; page?: string }> };
type Term = { id: string; title: string; starts_on: string; ends_on: string | null; is_current: boolean };
type Plan = { id: string; name: string; starts_on: string; ends_on: string | null; amount_inr: number | null; amount_fcfa: number | null; currency_code: string; status: string; executive_term_id: string | null };
type PlanDue = { id: string; amount_due_inr: number | null; amount_due_fcfa: number | null; currency_code: string; is_not_concerned: boolean; contribution_allocations: { amount_inr: number | null; amount_fcfa: number | null }[] };
type ArchiveMember = { id: string; member_number: string; first_name: string; last_name: string; status: string; contribution_dues: PlanDue[] };
type Transaction = { id: string; occurred_on: string; direction: string; label: string; amount_inr: number | null; amount_fcfa: number | null; currency_code: string; payment_method: string };
type FinancialReport = { id: string; title: string; period_start: string; period_end: string; published_at: string | null; version: number; previous_version_id: string | null };

const pageSize = 50;
const formatHistoricalAmount = (amount: number | null | undefined, currency: string) => currency === "INR"
  ? formatInr(Number(amount ?? 0))
  : `${new Intl.NumberFormat("fr-FR", { maximumFractionDigits: 0 }).format(Number(amount ?? 0))} XOF`;

export default async function FinancialArchiveDetailPage({ params, searchParams }: Props) {
  const [{ supabase }, { archiveId }, query] = await Promise.all([getSignedInUser(), params, searchParams]);
  if (!supabase || !/^[0-9a-f-]{36}$/i.test(archiveId)) notFound();
  const [{ data: term, error: termError }, { data: legacyPlan, error: legacyPlanError }] = await Promise.all([
    supabase.from("executive_terms").select("id,title,starts_on,ends_on,is_current").eq("id", archiveId).maybeSingle(),
    supabase.from("contribution_plans").select("id,name,starts_on,ends_on,amount_inr,amount_fcfa,currency_code,status,executive_term_id").eq("id", archiveId).is("executive_term_id", null).maybeSingle(),
  ]);
  if (termError || legacyPlanError) return <div className="admin-card" role="alert"><h2>Cette archive n’a pas pu être chargée</h2><p>Réessayez dans un instant. Si le problème persiste, vérifiez l’accès aux archives financières.</p><Link className="text-link" href="/gestion-financiere/archives"><ArrowLeft size={15} /> Retour aux archives financières</Link></div>;
  const requestedTerm = term as Term | null;
  const requestedLegacyPlan = legacyPlan as Plan | null;
  if (!requestedTerm && !requestedLegacyPlan) notFound();

  const { data: linkedRows } = requestedTerm
    ? await supabase.from("contribution_plans").select("id,name,starts_on,ends_on,amount_inr,amount_fcfa,currency_code,status,executive_term_id").eq("executive_term_id", requestedTerm.id).order("starts_on", { ascending: true }).limit(20)
    : { data: [] };
  const linkedPlans = (linkedRows ?? []) as Plan[];
  const selectedPlan = requestedTerm
    ? linkedPlans.find((plan) => plan.id === query.plan) ?? linkedPlans[0] ?? null
    : requestedLegacyPlan;
  const archiveWindow = selectedPlan ? { from: selectedPlan.starts_on, to: selectedPlan.ends_on } : null;
  const page = Math.max(1, Math.min(10000, Number.parseInt(query.page ?? "1", 10) || 1));

  let archiveMembers: ArchiveMember[] = [];
  let archiveMemberCount = 0;
  let membersError = false;
  let operationRows: Transaction[] = [];
  let reportRows: FinancialReport[] = [];
  if (selectedPlan) {
    const [{ data: memberRows, count: memberCount, error: memberQueryError }, { data: transactions }, { data: reports }] = await Promise.all([
      supabase.from("members").select(`
        id,member_number,first_name,last_name,status,
        contribution_dues!contribution_dues_member_id_fkey!inner(
          id,amount_due_inr,amount_due_fcfa,currency_code,is_not_concerned,
          contribution_allocations!contribution_allocations_due_id_member_id_fkey(amount_inr,amount_fcfa)
        )`, { count: "exact" })
        .eq("contribution_dues.plan_id", selectedPlan.id).eq("contribution_dues.currency_code", selectedPlan.currency_code)
        .order("last_name", { ascending: true }).order("first_name", { ascending: true })
        .range((page - 1) * pageSize, page * pageSize - 1),
      selectedPlan.ends_on
        ? supabase.from("financial_transactions").select("id,occurred_on,direction,label,amount_inr,amount_fcfa,currency_code,payment_method")
          .eq("currency_code", selectedPlan.currency_code).eq("is_published", true).gte("occurred_on", selectedPlan.starts_on)
          .lte("occurred_on", selectedPlan.ends_on).order("occurred_on", { ascending: false }).limit(200)
        : Promise.resolve({ data: [] as Transaction[] }),
      selectedPlan.ends_on
        ? supabase.from("financial_reports").select("id,title,period_start,period_end,published_at,version,previous_version_id")
          .not("published_at", "is", null).lte("period_start", selectedPlan.ends_on).gte("period_end", selectedPlan.starts_on)
          .order("published_at", { ascending: false }).limit(100)
        : Promise.resolve({ data: [] as FinancialReport[] }),
    ]);
    archiveMembers = (memberRows ?? []) as unknown as ArchiveMember[];
    archiveMemberCount = memberCount ?? 0;
    membersError = Boolean(memberQueryError);
    operationRows = (transactions ?? []) as Transaction[];
    reportRows = (reports ?? []) as FinancialReport[];
  }

  const amountForDue = (due: PlanDue) => Number(selectedPlan?.currency_code === "INR" ? due.amount_due_inr ?? 0 : due.amount_due_fcfa ?? 0);
  const memberSummaries = archiveMembers.map((member) => {
    const dues = member.contribution_dues ?? [];
    const totalDue = dues.reduce((sum, due) => sum + (due.is_not_concerned ? 0 : amountForDue(due)), 0);
    const totalPaid = dues.reduce((sum, due) => sum + (due.is_not_concerned ? 0 : (due.contribution_allocations ?? []).reduce((paid, allocation) => paid + Number(selectedPlan?.currency_code === "INR" ? allocation.amount_inr ?? 0 : allocation.amount_fcfa ?? 0), 0)), 0);
    const totalRemaining = Math.max(0, totalDue - totalPaid);
    const openDueCount = dues.filter((due) => !due.is_not_concerned && amountForDue(due) > (due.contribution_allocations ?? []).reduce((paid, allocation) => paid + Number(selectedPlan?.currency_code === "INR" ? allocation.amount_inr ?? 0 : allocation.amount_fcfa ?? 0), 0)).length;
    return { member, totalDue, totalPaid, totalRemaining, openDueCount };
  });
  const pageRemaining = memberSummaries.reduce((sum, member) => sum + member.totalRemaining, 0);
  const pageMembersWithBalance = memberSummaries.filter((member) => member.totalRemaining > 0).length;

  return <>
    <div className="admin-page-heading archive-detail-heading"><div><Link href="/gestion-financiere/archives" className="text-link"><ArrowLeft size={15} /> Retour aux archives financières</Link><div className="eyebrow eyebrow-green">HISTORIQUE FINANCIER</div><h1>{requestedTerm?.title ?? "Plan sans mandat associé"}</h1><p>Consultez les échéances, paiements, opérations et bilans historiques sans déplacer ni recopier les écritures.</p></div></div>

    {requestedTerm && linkedPlans.length > 1 && <form className="admin-card finance-filter-bar" method="get"><label>Plan du mandat<select name="plan" defaultValue={selectedPlan?.id ?? ""}>{linkedPlans.map((plan) => <option key={plan.id} value={plan.id}>{plan.name}</option>)}</select></label><button className="admin-submit admin-submit-secondary" type="submit">Afficher</button></form>}

    {selectedPlan && archiveWindow && <>
      <nav className="archive-detail-nav" aria-label="Sections de l’historique financier">
        <a href="#archive-members">Situation par membre</a>
        <a href="#archive-operations">Opérations</a>
        <a href="#archive-reports">Bilans publiés</a>
      </nav>
      <section className="admin-card archive-detail-section" id="archive-members"><div className="admin-card-heading"><div><div className="eyebrow eyebrow-green">{requestedTerm?.title ?? "MANDAT NON RENSEIGNÉ"}</div><h2>Situation par membre</h2><p>{selectedPlan.name} · {formatFinancialDate(archiveWindow.from)} – {archiveWindow.to ? formatFinancialDate(archiveWindow.to) : "Fin non renseignée"} · {formatHistoricalAmount(selectedPlan.currency_code === "INR" ? selectedPlan.amount_inr : selectedPlan.amount_fcfa, selectedPlan.currency_code)} par mois · {selectedPlan.status === "active" ? "Plan actif" : selectedPlan.status === "finished" ? "Plan terminé" : "Brouillon"}</p>{!archiveWindow.to && <small className="admin-form-note">La date de fin manque ; aucune opération ou aucun bilan ne sera rattaché par une période inventée.</small>}</div></div>
        <div className="admin-stats finance-stats"><div className="admin-stat"><span>Membres du plan · cette page</span><strong>{memberSummaries.length}</strong></div><div className="admin-stat"><span>Membres avec un solde</span><strong>{pageMembersWithBalance}</strong></div><div className="admin-stat"><span>Reste à recouvrer · cette page</span><strong>{formatHistoricalAmount(pageRemaining, selectedPlan.currency_code)}</strong></div></div>
        {membersError ? <div role="alert" className="form-error finance-alert">La situation des membres pour cette archive n’a pas pu être chargée.</div> : memberSummaries.length ? <div className="admin-list">{memberSummaries.map(({ member, totalDue, totalPaid, totalRemaining, openDueCount }) => <article className="admin-list-row archive-member-row" key={member.id}>
          <div><Link href={`/gestion-financiere/archives/${archiveId}/membres/${member.id}${requestedTerm ? `?plan=${selectedPlan.id}` : ""}`} className="archive-member-name"><strong>{member.first_name} {member.last_name}</strong></Link><p>{member.member_number} · {member.status === "archived" ? "Archivé" : member.status === "active" ? "Actif" : member.status}</p></div>
          <div className="archive-member-summary"><span>{openDueCount} échéance(s) ouverte(s)</span><small>Dû {formatHistoricalAmount(totalDue, selectedPlan.currency_code)} · payé {formatHistoricalAmount(totalPaid, selectedPlan.currency_code)}</small></div>
          <strong className={totalRemaining > 0 ? "finance-amount" : ""}>{formatHistoricalAmount(totalRemaining, selectedPlan.currency_code)} restant</strong>
          <Link href={`/gestion-financiere/archives/${archiveId}/membres/${member.id}${requestedTerm ? `?plan=${selectedPlan.id}` : ""}`} className="text-link">Détails <ArrowRight size={14} /></Link>
        </article>)}</div> : <div className="admin-empty">Aucun membre n’a d’échéance enregistrée pour ce plan.</div>}
        <PaginationLinks pathname={`/gestion-financiere/archives/${archiveId}`} page={page} hasNext={archiveMemberCount > page * pageSize} query={{ plan: requestedTerm ? selectedPlan.id : "" }} />
      </section>

      <section className="admin-card archive-detail-section" id="archive-operations"><div className="admin-card-heading"><div><h2>Opérations financières de la période</h2><p>Filtrées selon la date réelle de l’opération, et non selon l’année de l’échéance. Les anciennes devises restent affichées séparément, sans conversion.</p></div></div>{archiveWindow.to ? <><div className="member-table-scroll"><table className="member-table"><thead><tr><th>Date d’encaissement / opération</th><th>Nature</th><th>Libellé</th><th>Montant</th></tr></thead><tbody>{operationRows.map((transaction) => <tr key={transaction.id}><td>{formatFinancialDate(transaction.occurred_on)} · {transaction.occurred_on.slice(0, 4)}</td><td>{transaction.direction === "income" ? "Recette" : "Dépense"}</td><td>{transaction.label}</td><td>{formatHistoricalAmount(transaction.currency_code === "INR" ? transaction.amount_inr : transaction.amount_fcfa, transaction.currency_code)}</td></tr>)}</tbody></table></div>{!operationRows.length && <div className="admin-empty">Aucune opération publiée en {selectedPlan!.currency_code} n’est enregistrée dans cette période.</div>}</> : <div className="admin-empty">Impossible de filtrer les opérations par mandat : la date de fin du plan n’est pas renseignée.</div>}</section>

      <section className="admin-card archive-detail-section" id="archive-reports"><div className="admin-card-heading"><div><h2>Bilans financiers publiés</h2><p>Les versions historiques sont consultées sans recalcul ni modification.</p></div></div>{archiveWindow.to ? <div className="admin-list">{reportRows.map((report) => <article className="admin-list-row" key={report.id}><div><h3>{report.title} · version {report.version}</h3><p>Période {formatFinancialDate(report.period_start)} – {formatFinancialDate(report.period_end)} · publié le {report.published_at ? formatFinancialDate(report.published_at.slice(0, 10)) : "—"}</p><small>{report.previous_version_id ? "Version issue d’une correction historisée." : "Version d’origine."}</small></div><Link href={`/gestion-financiere/bilans/${report.id}`} className="text-link">Consulter <ArrowRight size={14} /></Link></article>)}{!reportRows.length && <div className="admin-empty">Aucun bilan publié ne couvre cette période.</div>}</div> : <div className="admin-empty">Impossible de filtrer les bilans par mandat : la date de fin du plan n’est pas renseignée.</div>}</section>
    </>}
    {!selectedPlan && requestedTerm && <div className="admin-empty">Aucun plan de cotisation n’est associé à ce mandat. Les données historiques ne seront pas rattachées artificiellement.</div>}
  </>;
}
