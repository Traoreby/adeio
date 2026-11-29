import Link from "next/link";
import { ArrowLeft, ArrowRight } from "lucide-react";
import { notFound } from "next/navigation";
import { getSignedInUser } from "@/lib/auth";
import { formatFinancialDate, formatInr } from "@/lib/finance";
import { PaginationLinks } from "@/components/pagination-links";

type Props = { params: Promise<{ archiveId: string }>; searchParams: Promise<{ plan?: string; page?: string }> };
type Term = { id: string; title: string; starts_on: string; ends_on: string | null; is_current: boolean };
type Plan = { id: string; name: string; starts_on: string; ends_on: string | null; amount_inr: number | null; amount_fcfa: number | null; currency_code: string; status: string; executive_term_id: string | null };
type Due = { id: string; member_id: string; period_start: string; period_end: string; due_on: string; amount_due_inr: number | null; amount_due_fcfa: number | null; currency_code: string; is_not_concerned: boolean };
type Member = { id: string; member_number: string; first_name: string; last_name: string; status: string };
type PaymentInfo = { id: string; paid_on: string; amount_inr: number | null; amount_fcfa: number | null; currency_code: string; payment_method: string; reference: string; note: string | null };
type Allocation = { due_id: string; amount_inr: number | null; amount_fcfa: number | null; contribution_payments: PaymentInfo | PaymentInfo[] | null };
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

  let dueRows: Due[] = [];
  let members: Member[] = [];
  let allocations: Allocation[] = [];
  let operationRows: Transaction[] = [];
  let reportRows: FinancialReport[] = [];
  let dueCount = 0;
  if (selectedPlan) {
    const [{ data: dues, count }, { data: transactions }, { data: reports }] = await Promise.all([
      supabase.from("contribution_dues").select("id,member_id,period_start,period_end,due_on,amount_due_inr,amount_due_fcfa,currency_code,is_not_concerned", { count: "exact" })
        .eq("plan_id", selectedPlan.id).eq("currency_code", selectedPlan.currency_code).order("period_start", { ascending: true })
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
    dueRows = (dues ?? []) as Due[];
    dueCount = count ?? 0;
    operationRows = (transactions ?? []) as Transaction[];
    reportRows = (reports ?? []) as FinancialReport[];
    const dueIds = dueRows.map((due) => due.id);
    const memberIds = [...new Set(dueRows.map((due) => due.member_id))];
    if (dueIds.length) {
      const [{ data: allocationRows }, { data: memberRows }] = await Promise.all([
        supabase.from("contribution_allocations")
          .select("due_id,amount_inr,amount_fcfa,contribution_payments!contribution_allocations_payment_id_member_id_fkey(id,paid_on,amount_inr,amount_fcfa,currency_code,payment_method,reference,note)")
          .in("due_id", dueIds),
        supabase.from("members").select("id,member_number,first_name,last_name,status").in("id", memberIds),
      ]);
      allocations = (allocationRows ?? []) as unknown as Allocation[];
      members = (memberRows ?? []) as Member[];
    }
  }

  const memberById = new Map(members.map((member) => [member.id, member]));
  const paidByDue = new Map<string, number>();
  const paymentById = new Map<string, { payment: PaymentInfo; dueIds: Set<string>; allocatedInPlan: number }>();
  for (const allocation of allocations) {
    const allocatedAmount = selectedPlan?.currency_code === "INR" ? allocation.amount_inr : allocation.amount_fcfa;
    paidByDue.set(allocation.due_id, (paidByDue.get(allocation.due_id) ?? 0) + Number(allocatedAmount ?? 0));
    const relation = allocation.contribution_payments;
    const payment = Array.isArray(relation) ? relation[0] : relation;
    if (!payment) continue;
    const group = paymentById.get(payment.id) ?? { payment, dueIds: new Set<string>(), allocatedInPlan: 0 };
    group.dueIds.add(allocation.due_id);
    group.allocatedInPlan += Number(allocatedAmount ?? 0);
    paymentById.set(payment.id, group);
  }
  const dueById = new Map(dueRows.map((due) => [due.id, due]));
  const amountForDue = (due: Due) => Number(selectedPlan?.currency_code === "INR" ? due.amount_due_inr ?? 0 : due.amount_due_fcfa ?? 0);
  const outstanding = dueRows.filter((due) => !due.is_not_concerned && (paidByDue.get(due.id) ?? 0) < amountForDue(due));

  return <>
    <div className="admin-page-heading archive-detail-heading"><div><Link href="/gestion-financiere/archives" className="text-link"><ArrowLeft size={15} /> Retour aux archives financières</Link><div className="eyebrow eyebrow-green">HISTORIQUE FINANCIER</div><h1>{requestedTerm?.title ?? "Plan sans mandat associé"}</h1><p>Consultez les échéances, paiements, opérations et bilans historiques sans déplacer ni recopier les écritures.</p></div></div>

    {requestedTerm && linkedPlans.length > 1 && <form className="admin-card finance-filter-bar" method="get"><label>Plan du mandat<select name="plan" defaultValue={selectedPlan?.id ?? ""}>{linkedPlans.map((plan) => <option key={plan.id} value={plan.id}>{plan.name}</option>)}</select></label><button className="admin-submit admin-submit-secondary" type="submit">Afficher</button></form>}

    {selectedPlan && archiveWindow && <>
      <nav className="archive-detail-nav" aria-label="Sections de l’historique financier">
        <a href="#archive-dues">Échéances</a>
        <a href="#archive-payments">Paiements</a>
        <a href="#archive-operations">Opérations</a>
        <a href="#archive-reports">Bilans publiés</a>
      </nav>
      <section className="admin-card archive-detail-section" id="archive-dues"><div className="admin-card-heading"><div><div className="eyebrow eyebrow-green">{requestedTerm?.title ?? "MANDAT NON RENSEIGNÉ"}</div><h2>{selectedPlan.name}</h2><p>{formatFinancialDate(archiveWindow.from)} – {archiveWindow.to ? formatFinancialDate(archiveWindow.to) : "Fin non renseignée"} · {formatHistoricalAmount(selectedPlan.currency_code === "INR" ? selectedPlan.amount_inr : selectedPlan.amount_fcfa, selectedPlan.currency_code)} par mois · {selectedPlan.status === "active" ? "Plan actif" : selectedPlan.status === "finished" ? "Plan terminé" : "Brouillon"}</p>{!archiveWindow.to && <small className="admin-form-note">La date de fin manque ; aucune opération ou aucun bilan ne sera rattaché par une période inventée.</small>}</div></div>
        <div className="admin-stats finance-stats"><div className="admin-stat"><span>Échéances de ce plan</span><strong>{dueCount}</strong></div><div className="admin-stat"><span>Échéances encore dues sur cette page</span><strong>{outstanding.length}</strong></div><div className="admin-stat"><span>Reste affiché ({selectedPlan.currency_code})</span><strong>{formatHistoricalAmount(outstanding.reduce((sum, due) => sum + amountForDue(due) - (paidByDue.get(due.id) ?? 0), 0), selectedPlan.currency_code)}</strong></div></div>
        <h3>Échéances et soldes</h3><div className="member-table-scroll"><table className="member-table"><thead><tr><th>Membre</th><th>Échéance</th><th>Initial</th><th>Payé</th><th>Reste</th><th>Statut</th></tr></thead><tbody>{dueRows.map((due) => { const member = memberById.get(due.member_id); const initial = amountForDue(due); const paid = due.is_not_concerned ? 0 : paidByDue.get(due.id) ?? 0; const remaining = due.is_not_concerned ? 0 : Math.max(0, initial - paid); return <tr key={due.id}><td><strong>{member ? `${member.first_name} ${member.last_name}` : "Membre introuvable"}</strong><small>{member?.member_number ?? "—"} · {member?.status === "archived" ? "Archivé" : member?.status === "active" ? "Actif" : "—"}</small></td><td>{new Intl.DateTimeFormat("fr-FR", { month: "long", year: "numeric", timeZone: "UTC" }).format(new Date(`${due.period_start}T00:00:00Z`))}<small>Année d’échéance {due.period_start.slice(0, 4)} · due le {formatFinancialDate(due.due_on)}</small></td><td>{formatHistoricalAmount(due.is_not_concerned ? 0 : initial, selectedPlan!.currency_code)}{due.is_not_concerned ? " · Non concerné" : ""}</td><td>{formatHistoricalAmount(paid, selectedPlan!.currency_code)}</td><td className={remaining ? "finance-amount" : ""}>{formatHistoricalAmount(remaining, selectedPlan!.currency_code)}</td><td>{due.is_not_concerned ? "Non concerné" : remaining === 0 ? "Payé" : paid > 0 ? "Arriéré partiel" : "Arriéré impayé"}</td></tr>; })}</tbody></table></div>
        <PaginationLinks pathname={`/gestion-financiere/archives/${archiveId}`} page={page} hasNext={dueCount > page * pageSize} query={{ plan: requestedTerm ? selectedPlan.id : "" }} />
      </section>

      <section className="admin-card archive-detail-section" id="archive-payments"><div className="admin-card-heading"><div><h2>Paiements alloués à ces échéances</h2><p>Chaque règlement affiche sa date réelle d’encaissement et l’année d’origine de l’échéance. Le paiement reste comptabilisé une fois, à sa date d’encaissement.</p></div></div><div className="admin-list">
        {[...paymentById.values()].sort((a, b) => b.payment.paid_on.localeCompare(a.payment.paid_on)).map(({ payment, dueIds, allocatedInPlan }) => { const linkedDues = [...dueIds].map((id) => dueById.get(id)).filter((due): due is Due => Boolean(due)); const years = [...new Set(linkedDues.map((due) => due.period_start.slice(0, 4)))].join(", "); const months = linkedDues.map((due) => new Intl.DateTimeFormat("fr-FR", { month: "long", year: "numeric", timeZone: "UTC" }).format(new Date(`${due.period_start}T00:00:00Z`))).join(", "); return <article className="admin-list-row" key={payment.id}><div><h3>{formatFinancialDate(payment.paid_on)} · {payment.payment_method === "online" ? "Online" : "Espèces"}</h3><p>Encaissement {payment.paid_on.slice(0, 4)} · échéance(s) {years || "—"} · {requestedTerm?.title ?? "Mandat non renseigné"}</p><small>{months} · Réf. {payment.reference}{payment.note ? ` · ${payment.note}` : ""}</small></div><strong>{formatHistoricalAmount(payment.currency_code === "INR" ? payment.amount_inr : payment.amount_fcfa, payment.currency_code)} reçus<br /><small>{formatHistoricalAmount(allocatedInPlan, selectedPlan!.currency_code)} alloués à ce plan</small></strong></article>; })}
        {!paymentById.size && <div className="admin-empty">Aucun paiement n’est alloué aux échéances de ce plan.</div>}
      </div></section>

      <section className="admin-card archive-detail-section" id="archive-operations"><div className="admin-card-heading"><div><h2>Opérations financières de la période</h2><p>Filtrées selon la date réelle de l’opération, et non selon l’année de l’échéance. Les anciennes devises restent affichées séparément, sans conversion.</p></div></div>{archiveWindow.to ? <><div className="member-table-scroll"><table className="member-table"><thead><tr><th>Date d’encaissement / opération</th><th>Nature</th><th>Libellé</th><th>Montant</th></tr></thead><tbody>{operationRows.map((transaction) => <tr key={transaction.id}><td>{formatFinancialDate(transaction.occurred_on)} · {transaction.occurred_on.slice(0, 4)}</td><td>{transaction.direction === "income" ? "Recette" : "Dépense"}</td><td>{transaction.label}</td><td>{formatHistoricalAmount(transaction.currency_code === "INR" ? transaction.amount_inr : transaction.amount_fcfa, transaction.currency_code)}</td></tr>)}</tbody></table></div>{!operationRows.length && <div className="admin-empty">Aucune opération publiée en {selectedPlan!.currency_code} n’est enregistrée dans cette période.</div>}</> : <div className="admin-empty">Impossible de filtrer les opérations par mandat : la date de fin du plan n’est pas renseignée.</div>}</section>

      <section className="admin-card archive-detail-section" id="archive-reports"><div className="admin-card-heading"><div><h2>Bilans financiers publiés</h2><p>Les versions historiques sont consultées sans recalcul ni modification.</p></div></div>{archiveWindow.to ? <div className="admin-list">{reportRows.map((report) => <article className="admin-list-row" key={report.id}><div><h3>{report.title} · version {report.version}</h3><p>Période {formatFinancialDate(report.period_start)} – {formatFinancialDate(report.period_end)} · publié le {report.published_at ? formatFinancialDate(report.published_at.slice(0, 10)) : "—"}</p><small>{report.previous_version_id ? "Version issue d’une correction historisée." : "Version d’origine."}</small></div><Link href={`/gestion-financiere/bilans/${report.id}`} className="text-link">Consulter <ArrowRight size={14} /></Link></article>)}{!reportRows.length && <div className="admin-empty">Aucun bilan publié ne couvre cette période.</div>}</div> : <div className="admin-empty">Impossible de filtrer les bilans par mandat : la date de fin du plan n’est pas renseignée.</div>}</section>
    </>}
    {!selectedPlan && requestedTerm && <div className="admin-empty">Aucun plan de cotisation n’est associé à ce mandat. Les données historiques ne seront pas rattachées artificiellement.</div>}
  </>;
}
