import Link from "next/link";
import { ArrowRight, Search } from "lucide-react";
import { getSignedInUser } from "@/lib/auth";
import { formatFinancialDate, formatInr } from "@/lib/finance";
import { PaginationLinks } from "@/components/pagination-links";

type Props = { searchParams: Promise<{ mandat?: string; membre?: string; q?: string; page?: string }> };
type Term = { id: string; title: string; starts_on: string; ends_on: string | null };
type Arrear = {
  due_id: string; member_id: string; member_number: string; first_name: string; last_name: string;
  member_status: "active" | "archived"; period_start: string; due_on: string; due_year: number;
  plan_id: string; plan_name: string; term_id: string | null; term_title: string | null;
  amount_due_inr: number; amount_paid_inr: number; amount_remaining_inr: number;
  payment_status: "unpaid" | "partial"; total_arrear_members: number; total_claim_inr: number;
  total_paid_inr: number; total_remaining_inr: number; total_count: number;
};

const pageSize = 50;

export default async function FinancialArrearsPage({ searchParams }: Props) {
  const [{ supabase }, params] = await Promise.all([getSignedInUser(), searchParams]);
  if (!supabase) return null;
  const termId = /^[0-9a-f-]{36}$/i.test(params.mandat ?? "") ? params.mandat! : null;
  const status = params.membre === "active" || params.membre === "archived" ? params.membre : null;
  const search = params.q?.trim().slice(0, 80) ?? "";
  const page = Math.max(1, Math.min(10000, Number.parseInt(params.page ?? "1", 10) || 1));
  const [{ data: terms }, { data: arrears, error }] = await Promise.all([
    supabase.from("executive_terms").select("id,title,starts_on,ends_on").order("starts_on", { ascending: false }).limit(100),
    supabase.rpc("get_finance_arrears", {
      p_term_id: termId,
      p_member_status: status,
      p_year: null,
      p_search: search || null,
      p_limit: pageSize,
      p_offset: (page - 1) * pageSize,
    }),
  ]);
  const rows = (arrears ?? []) as Arrear[];
  const totals = rows[0];
  const totalCount = totals?.total_count ?? 0;
  return <>
    <div className="admin-page-heading"><div><div className="eyebrow eyebrow-green">RECOUVREMENT · INR</div><h1>Arriérés</h1><p>Chaque solde reste rattaché à son échéance et à son plan d’origine. Aucun doublon de dette n’est créé.</p></div></div>
    {error && <div role="alert" className="form-error finance-alert">La liste des arriérés n’a pas pu être chargée. La migration locale des fonctions de recouvrement doit être appliquée à la base de test utilisée.</div>}
    <div className="admin-stats finance-stats contribution-overview">
      <div className="admin-stat"><span>Membres avec arriérés</span><strong>{totals?.total_arrear_members ?? 0}</strong></div>
      <div className="admin-stat"><span>Créance initiale</span><strong>{formatInr(totals?.total_claim_inr)}</strong></div>
      <div className="admin-stat"><span>Déjà réglé</span><strong>{formatInr(totals?.total_paid_inr)}</strong></div>
      <div className="admin-stat"><span>Reste à recouvrer</span><strong>{formatInr(totals?.total_remaining_inr)}</strong></div>
    </div>
    <div className="admin-card">
      <div className="admin-card-heading"><div><h2>Soldes échus</h2><p>Page {page} · {rows.length} échéance(s) affichée(s), pagination côté serveur. Les échéances « Non concerné » et soldées sont exclues.</p></div></div>
      <form className="finance-filter-bar" method="get">
        <label>Mandat d’origine<select name="mandat" defaultValue={termId ?? ""}><option value="">Tous les mandats (y compris non renseignés)</option>{((terms ?? []) as Term[]).map((term) => <option key={term.id} value={term.id}>{term.title}</option>)}</select></label>
        <label>Statut du membre<select name="membre" defaultValue={status ?? ""}><option value="">Actifs et archivés</option><option value="active">Actif</option><option value="archived">Archivé</option></select></label>
        <label>Rechercher un membre<input name="q" defaultValue={search} placeholder="Nom ou numéro ADEIO" /></label>
        <button className="admin-submit admin-submit-secondary" type="submit"><Search size={15} /> Filtrer</button>
      </form>
      <div className="member-table-scroll"><table className="member-table"><thead><tr><th>Membre</th><th>Mandat d’origine</th><th>Échéance</th><th>Situation</th><th>Initial</th><th>Payé</th><th>Reste</th><th>Action</th></tr></thead><tbody>
        {rows.map((row) => <tr key={row.due_id}>
          <td><strong>{row.first_name} {row.last_name}</strong><small>{row.member_number} · {row.member_status === "archived" ? "Archivé" : "Actif"}</small></td>
          <td>{row.term_title ?? "Mandat non renseigné"}<small>{row.plan_name}</small></td>
          <td>{new Intl.DateTimeFormat("fr-FR", { month: "long", year: "numeric", timeZone: "UTC" }).format(new Date(`${row.period_start}T00:00:00Z`))}<small>À régler avant le {formatFinancialDate(row.due_on)} · année {row.due_year}</small></td>
          <td><span className={`status-chip ${row.payment_status === "partial" ? "draft" : ""}`}>{row.payment_status === "partial" ? "Partiellement payé" : "Impayé"}</span></td>
          <td>{formatInr(row.amount_due_inr)}</td><td>{formatInr(row.amount_paid_inr)}</td><td className="finance-amount">{formatInr(row.amount_remaining_inr)}</td>
          <td><div className="finance-quick-links"><Link href={`/gestion-financiere/cotisations/${row.member_id}?annee=${row.due_year}`} className="text-link">Détails</Link><Link href={`/gestion-financiere/cotisations?annee=${row.due_year}&membre=${row.member_id}`} className="text-link">Encaisser <ArrowRight size={14} /></Link></div></td>
        </tr>)}
      </tbody></table></div>
      {!rows.length && !error && <div className="admin-empty">Aucun arriéré échu ne correspond à ces filtres.</div>}
      <PaginationLinks pathname="/gestion-financiere/arrieres" page={page} hasNext={totalCount > page * pageSize} query={{ mandat: termId ?? "", membre: status ?? "", q: search }} />
    </div>
  </>;
}
