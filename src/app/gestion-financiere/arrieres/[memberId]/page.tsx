import Link from "next/link";
import { ArrowLeft, ArrowRight } from "lucide-react";
import { notFound } from "next/navigation";
import { getSignedInUser } from "@/lib/auth";
import { formatFinancialDate, formatInr } from "@/lib/finance";
import { PaginationLinks } from "@/components/pagination-links";

type Props = { params: Promise<{ memberId: string }>; searchParams: Promise<{ page?: string }> };
type ArrearDetail = {
  member_id: string; member_number: string; first_name: string; last_name: string;
  member_status: "active" | "archived"; due_id: string | null; term_id: string | null;
  term_title: string | null; plan_name: string | null; period_start: string | null;
  due_on: string | null; due_year: number | null; amount_due_inr: number | null;
  amount_paid_inr: number | null; amount_remaining_inr: number | null;
  payment_status: "unpaid" | "partial" | null; overdue_due_count: number;
  total_claim_inr: number; total_paid_inr: number; total_remaining_inr: number;
  total_count: number;
};

const pageSize = 50;

export default async function FinancialArrearsMemberPage({ params, searchParams }: Props) {
  const [{ memberId }, query, { supabase }] = await Promise.all([params, searchParams, getSignedInUser()]);
  if (!supabase || !/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(memberId)) notFound();
  const page = Math.max(1, Math.min(10000, Number.parseInt(query.page ?? "1", 10) || 1));
  const { data, error } = await supabase.rpc("get_finance_member_arrears", {
    p_member_id: memberId,
    p_limit: pageSize,
    p_offset: (page - 1) * pageSize,
  });
  if (error) throw new Error("Le détail des soldes échus n’a pas pu être chargé.");
  const rows = (data ?? []) as ArrearDetail[];
  const member = rows[0];
  if (!member) notFound();
  const dues = rows.filter((row): row is ArrearDetail & { due_id: string; period_start: string; due_on: string; due_year: number; amount_due_inr: number; amount_paid_inr: number; amount_remaining_inr: number; payment_status: "unpaid" | "partial" } => Boolean(row.due_id && row.period_start && row.due_on && row.due_year !== null && row.amount_due_inr !== null && row.amount_paid_inr !== null && row.amount_remaining_inr !== null && row.payment_status));

  return <>
    <div className="admin-page-heading arrears-detail-heading">
      <div>
        <Link href="/gestion-financiere/arrieres" className="text-link"><ArrowLeft size={15} /> Retour aux soldes échus</Link>
        <div className="eyebrow eyebrow-green">DÉTAIL DES ARRIÉRÉS</div>
        <h1>{member.first_name} {member.last_name}</h1>
        <p>{member.member_number} · {member.member_status === "archived" ? "Archivé" : "Actif"}</p>
      </div>
    </div>

    <section className="admin-stats finance-stats contribution-overview" aria-label="Récapitulatif des arriérés">
      <div className="admin-stat"><span>Total des cotisations dues</span><strong>{formatInr(member.total_claim_inr)}</strong></div>
      <div className="admin-stat"><span>Total déjà payé</span><strong>{formatInr(member.total_paid_inr)}</strong></div>
      <div className="admin-stat"><span>Solde restant</span><strong>{formatInr(member.total_remaining_inr)}</strong></div>
      <div className="admin-stat"><span>Échéances ouvertes</span><strong>{member.overdue_due_count}</strong></div>
    </section>

    <section className="admin-card arrears-due-list">
      <div className="admin-card-heading"><div><h2>Échéances à recouvrer</h2><p>Les paiements déjà reçus sont rapprochés des allocations de chaque échéance d’origine.</p></div></div>
      {dues.length ? <div className="arrears-due-grid">{dues.map((due) => {
        const month = new Intl.DateTimeFormat("fr-FR", { month: "long", year: "numeric", timeZone: "UTC" }).format(new Date(`${due.period_start}T00:00:00Z`));
        return <article className="arrears-due-card" key={due.due_id}>
          <div className="arrears-due-card-heading"><div><span className="eyebrow eyebrow-green">{month}</span><h3>{due.term_title ?? "Mandat non renseigné"}</h3><p>{due.plan_name ?? "Plan non renseigné"} · année d’échéance {due.due_year}</p></div><span className={`status-chip ${due.payment_status === "partial" ? "draft" : ""}`}>{due.payment_status === "partial" ? "Partiellement payé" : "Impayé"}</span></div>
          <p className="arrears-due-date">À régler avant le {formatFinancialDate(due.due_on)}</p>
          <dl className="arrears-due-amounts"><div><dt>Montant initial</dt><dd>{formatInr(due.amount_due_inr)}</dd></div><div><dt>Déjà payé</dt><dd>{formatInr(due.amount_paid_inr)}</dd></div><div><dt>Reste à payer</dt><dd>{formatInr(due.amount_remaining_inr)}</dd></div></dl>
          <Link className="admin-submit arrears-collect-link" href={`/gestion-financiere/cotisations?annee=${due.due_year}&membre=${member.member_id}`}>Encaisser <ArrowRight size={15} /></Link>
        </article>;
      })}</div> : <div className="admin-empty">Ce membre n’a plus de solde échu à recouvrer.</div>}
      <PaginationLinks pathname={`/gestion-financiere/arrieres/${memberId}`} page={page} hasNext={member.total_count > page * pageSize} query={{}} />
    </section>
  </>;
}
