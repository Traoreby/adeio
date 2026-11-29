import Link from "next/link";
import { ArrowLeft } from "lucide-react";
import { notFound } from "next/navigation";
import { getSignedInUser } from "@/lib/auth";
import { formatFinancialDate, formatInr } from "@/lib/finance";

type Props = {
  params: Promise<{ archiveId: string; memberId: string }>;
  searchParams: Promise<{ plan?: string }>;
};
type Term = { id: string; title: string };
type Plan = { id: string; name: string; starts_on: string; ends_on: string | null; amount_inr: number | null; amount_fcfa: number | null; currency_code: string; executive_term_id: string | null };
type Member = { id: string; member_number: string; first_name: string; last_name: string; status: string };
type Due = { id: string; period_start: string; period_end: string; due_on: string; amount_due_inr: number | null; amount_due_fcfa: number | null; currency_code: string; is_not_concerned: boolean };
type Payment = { id: string; paid_on: string; amount_inr: number | null; amount_fcfa: number | null; currency_code: string; payment_method: string; reference: string; note: string | null };
type Allocation = { due_id: string; amount_inr: number | null; amount_fcfa: number | null; contribution_payments: Payment | Payment[] | null };

const formatHistoricalAmount = (amount: number, currency: string) => currency === "INR"
  ? formatInr(amount)
  : `${new Intl.NumberFormat("fr-FR", { maximumFractionDigits: 0 }).format(amount)} XOF`;

export default async function FinancialArchiveMemberPage({ params, searchParams }: Props) {
  const [{ archiveId, memberId }, query, { supabase }] = await Promise.all([params, searchParams, getSignedInUser()]);
  const isUuid = (value: string) => /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);
  if (!supabase || !isUuid(archiveId) || !isUuid(memberId)) notFound();
  const planId = query.plan && isUuid(query.plan) ? query.plan : archiveId;

  const [termResult, planResult, memberResult] = await Promise.all([
    supabase.from("executive_terms").select("id,title").eq("id", archiveId).maybeSingle(),
    supabase.from("contribution_plans").select("id,name,starts_on,ends_on,amount_inr,amount_fcfa,currency_code,executive_term_id").eq("id", planId).maybeSingle(),
    supabase.from("members").select("id,member_number,first_name,last_name,status").eq("id", memberId).maybeSingle(),
  ]);
  if (termResult.error || planResult.error || memberResult.error) {
    return <div className="admin-card" role="alert"><h2>Le détail de ce membre n’a pas pu être chargé</h2><p>Réessayez dans un instant.</p><Link className="text-link" href={`/gestion-financiere/archives/${archiveId}`}><ArrowLeft size={15} /> Retour à l’archive</Link></div>;
  }
  const term = termResult.data as Term | null;
  const plan = planResult.data as Plan | null;
  const member = memberResult.data as Member | null;
  if (!plan || !member || (term && plan.executive_term_id !== term.id) || (!term && (plan.id !== archiveId || plan.executive_term_id !== null))) notFound();

  const { data: dueData, error: duesError } = await supabase.from("contribution_dues")
    .select("id,period_start,period_end,due_on,amount_due_inr,amount_due_fcfa,currency_code,is_not_concerned")
    .eq("plan_id", plan.id).eq("member_id", member.id).eq("currency_code", plan.currency_code)
    .order("period_start", { ascending: true }).limit(200);
  const dues = (dueData ?? []) as Due[];
  const { data: allocationData, error: allocationsError } = dues.length
    ? await supabase.from("contribution_allocations")
      .select("due_id,amount_inr,amount_fcfa,contribution_payments!contribution_allocations_payment_id_member_id_fkey(id,paid_on,amount_inr,amount_fcfa,currency_code,payment_method,reference,note)")
      .in("due_id", dues.map((due) => due.id)).eq("member_id", member.id)
    : { data: [] as Allocation[], error: null };
  if (duesError || allocationsError) {
    return <div className="admin-card" role="alert"><h2>Les échéances de ce membre n’ont pas pu être chargées</h2><p>Les données financières de cette archive n’ont pas été modifiées.</p><Link className="text-link" href={`/gestion-financiere/archives/${archiveId}${term ? `?plan=${plan.id}` : ""}`}><ArrowLeft size={15} /> Retour à la liste des membres</Link></div>;
  }

  const allocations = (allocationData ?? []) as unknown as Allocation[];
  const dueById = new Map(dues.map((due) => [due.id, due]));
  const paidByDue = new Map<string, number>();
  const paymentsById = new Map<string, { payment: Payment; dueMonths: Set<string>; allocated: number }>();
  for (const allocation of allocations) {
    const allocated = Number(plan.currency_code === "INR" ? allocation.amount_inr ?? 0 : allocation.amount_fcfa ?? 0);
    paidByDue.set(allocation.due_id, (paidByDue.get(allocation.due_id) ?? 0) + allocated);
    const paymentValue = Array.isArray(allocation.contribution_payments) ? allocation.contribution_payments[0] : allocation.contribution_payments;
    if (!paymentValue) continue;
    const group = paymentsById.get(paymentValue.id) ?? { payment: paymentValue, dueMonths: new Set<string>(), allocated: 0 };
    const due = dueById.get(allocation.due_id);
    if (due) group.dueMonths.add(new Intl.DateTimeFormat("fr-FR", { month: "long", year: "numeric", timeZone: "UTC" }).format(new Date(`${due.period_start}T00:00:00Z`)));
    group.allocated += allocated;
    paymentsById.set(paymentValue.id, group);
  }

  const amountForDue = (due: Due) => Number(plan.currency_code === "INR" ? due.amount_due_inr ?? 0 : due.amount_due_fcfa ?? 0);
  const totalDue = dues.reduce((total, due) => total + (due.is_not_concerned ? 0 : amountForDue(due)), 0);
  const totalPaid = dues.reduce((total, due) => total + (due.is_not_concerned ? 0 : paidByDue.get(due.id) ?? 0), 0);
  const totalRemaining = Math.max(0, totalDue - totalPaid);
  const paymentHistory = [...paymentsById.values()].sort((a, b) => b.payment.paid_on.localeCompare(a.payment.paid_on));
  const archiveHref = `/gestion-financiere/archives/${archiveId}${term ? `?plan=${plan.id}` : ""}`;

  return <>
    <div className="admin-page-heading archive-detail-heading"><div>
      <Link href={archiveHref} className="text-link"><ArrowLeft size={15} /> Retour à la liste des membres</Link>
      <div className="eyebrow eyebrow-green">DÉTAIL FINANCIER DU MEMBRE</div>
      <h1>{member.first_name} {member.last_name}</h1>
      <p>{member.member_number} · {member.status === "archived" ? "Archivé" : member.status === "active" ? "Actif" : member.status} · {term?.title ?? "Plan sans mandat associé"}</p>
    </div></div>

    <section className="admin-stats finance-stats contribution-overview" aria-label="Récapitulatif financier du membre">
      <div className="admin-stat"><span>Total dû</span><strong>{formatHistoricalAmount(totalDue, plan.currency_code)}</strong></div>
      <div className="admin-stat"><span>Total payé</span><strong>{formatHistoricalAmount(totalPaid, plan.currency_code)}</strong></div>
      <div className="admin-stat"><span>Reste à payer</span><strong>{formatHistoricalAmount(totalRemaining, plan.currency_code)}</strong></div>
      <div className="admin-stat"><span>Mois concernés</span><strong>{dues.length}</strong></div>
    </section>

    <section className="admin-card archive-detail-section">
      <div className="admin-card-heading"><div><h2>Échéances de {member.first_name} {member.last_name}</h2><p>{plan.name} · {formatFinancialDate(plan.starts_on)} – {plan.ends_on ? formatFinancialDate(plan.ends_on) : "Fin non renseignée"}</p></div></div>
      {dues.length ? <div className="member-table-scroll"><table className="member-table"><thead><tr><th>Mandat d’origine</th><th>Échéance</th><th>Montant dû</th><th>Payé</th><th>Reste</th><th>Statut</th></tr></thead><tbody>{dues.map((due) => {
        const dueAmount = due.is_not_concerned ? 0 : amountForDue(due);
        const paid = due.is_not_concerned ? 0 : paidByDue.get(due.id) ?? 0;
        const remaining = Math.max(0, dueAmount - paid);
        const status = due.is_not_concerned ? "Non concerné" : remaining === 0 ? "Payé" : paid > 0 ? "Partiellement payé" : "Impayé";
        const month = new Intl.DateTimeFormat("fr-FR", { month: "long", year: "numeric", timeZone: "UTC" }).format(new Date(`${due.period_start}T00:00:00Z`));
        return <tr key={due.id}><td>{term?.title ?? "Mandat non renseigné"}</td><td>{month}<small>Année d’échéance {due.period_start.slice(0, 4)} · due le {formatFinancialDate(due.due_on)}</small></td><td>{formatHistoricalAmount(dueAmount, plan.currency_code)}</td><td>{formatHistoricalAmount(paid, plan.currency_code)}</td><td className={remaining ? "finance-amount" : ""}>{formatHistoricalAmount(remaining, plan.currency_code)}</td><td>{status}</td></tr>;
      })}</tbody></table></div> : <div className="admin-empty">Aucune échéance n’est enregistrée pour ce membre dans ce plan.</div>}
    </section>

    <section className="admin-card archive-detail-section">
      <div className="admin-card-heading"><div><h2>Historique des paiements</h2><p>Chaque paiement conserve sa date réelle d’encaissement et les échéances auxquelles il a été affecté.</p></div></div>
      {paymentHistory.length ? <div className="admin-list">{paymentHistory.map(({ payment, dueMonths, allocated }) => <article className="admin-list-row" key={payment.id}>
        <div><h3>{formatFinancialDate(payment.paid_on)} · {payment.payment_method === "online" ? "Online" : "Espèces"}</h3><p>Année d’encaissement {payment.paid_on.slice(0, 4)} · mois concernés : {[...dueMonths].join(", ") || "—"}</p><small>Référence {payment.reference}{payment.note ? ` · ${payment.note}` : ""}</small></div>
        <strong>{formatHistoricalAmount(Number(plan.currency_code === "INR" ? payment.amount_inr ?? 0 : payment.amount_fcfa ?? 0), payment.currency_code)} reçus<br /><small>{formatHistoricalAmount(allocated, plan.currency_code)} affectés à ce plan</small></strong>
      </article>)}</div> : <div className="admin-empty">Aucun paiement n’est affecté aux échéances de ce membre dans ce plan.</div>}
    </section>
  </>;
}
