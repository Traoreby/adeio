import Link from "next/link";
import { ArrowRight, Search } from "lucide-react";
import { getSignedInUser } from "@/lib/auth";
import { formatInr } from "@/lib/finance";
import { PaginationLinks } from "@/components/pagination-links";

type Props = { searchParams: Promise<{ mandat?: string; membre?: string; q?: string; page?: string }> };
type Term = { id: string; title: string; starts_on: string; ends_on: string | null };
type ArrearMember = {
  member_id: string; member_number: string; first_name: string; last_name: string;
  member_status: "active" | "archived"; overdue_due_count: number;
  total_claim_inr: number; total_paid_inr: number; total_remaining_inr: number;
  total_arrear_members: number; total_count: number;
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
    supabase.rpc("get_finance_arrears_members", {
      p_term_id: termId,
      p_member_status: status,
      p_search: search || null,
      p_limit: pageSize,
      p_offset: (page - 1) * pageSize,
    }),
  ]);
  const rows = (arrears ?? []) as ArrearMember[];
  const totals = rows[0];
  const totalCount = totals?.total_count ?? 0;
  return <>
    <div className="admin-page-heading"><div><div className="eyebrow eyebrow-green">RECOUVREMENT · INR</div><h1>Soldes échus</h1><p>Une ligne par membre. Chaque solde reste lié à ses échéances et à son plan d’origine.</p></div></div>
    {error && <div role="alert" className="form-error finance-alert">La liste des soldes échus n’a pas pu être chargée. Vérifiez que la migration locale des vues d’arriérés est appliquée à la base de test.</div>}
    <div className="admin-stats finance-stats contribution-overview">
      <div className="admin-stat"><span>Membres avec arriérés</span><strong>{totals?.total_arrear_members ?? 0}</strong></div>
      <div className="admin-stat"><span>Créance initiale</span><strong>{formatInr(totals?.total_claim_inr)}</strong></div>
      <div className="admin-stat"><span>Déjà réglé</span><strong>{formatInr(totals?.total_paid_inr)}</strong></div>
      <div className="admin-stat"><span>Reste à recouvrer</span><strong>{formatInr(totals?.total_remaining_inr)}</strong></div>
    </div>
    <div className="admin-card">
      <div className="admin-card-heading"><div><h2>Liste des membres</h2><p>Page {page} · {rows.length} membre(s) affiché(s), pagination côté serveur. Les mois « Non concerné » et soldés sont exclus.</p></div></div>
      <form className="finance-filter-bar" method="get">
        <label>Mandat d’origine<select name="mandat" defaultValue={termId ?? ""}><option value="">Tous les mandats (y compris non renseignés)</option>{((terms ?? []) as Term[]).map((term) => <option key={term.id} value={term.id}>{term.title}</option>)}</select></label>
        <label>Statut du membre<select name="membre" defaultValue={status ?? ""}><option value="">Actifs et archivés</option><option value="active">Actif</option><option value="archived">Archivé</option></select></label>
        <label>Rechercher un membre<input name="q" defaultValue={search} placeholder="Nom ou numéro ADEIO" /></label>
        <button className="admin-submit admin-submit-secondary" type="submit"><Search size={15} /> Filtrer</button>
      </form>
      <div className="member-table-scroll arrears-table-scroll"><table className="member-table arrears-member-table"><thead><tr><th>Membre</th><th>Statut</th><th>Échéances ouvertes</th><th>Reste à payer</th><th>Action</th></tr></thead><tbody>
        {rows.map((member) => <tr key={member.member_id}>
          <td data-label="Membre"><Link href={`/gestion-financiere/arrieres/${member.member_id}`} className="arrears-member-link"><strong>{member.first_name} {member.last_name}</strong><small>{member.member_number}</small></Link></td>
          <td data-label="Statut"><span className={`status-chip ${member.member_status === "archived" ? "draft" : ""}`}>{member.member_status === "archived" ? "Archivé" : "Actif"}</span></td>
          <td data-label="Échéances ouvertes">{member.overdue_due_count} échéance(s)</td>
          <td data-label="Reste à payer" className="finance-amount"><strong>{formatInr(member.total_remaining_inr)}</strong></td>
          <td data-label="Action"><Link href={`/gestion-financiere/arrieres/${member.member_id}`} className="text-link">Détails <ArrowRight size={14} /></Link></td>
        </tr>)}
      </tbody></table></div>
      {!rows.length && !error && <div className="admin-empty">Aucun solde échu ne correspond à ces filtres.</div>}
      <PaginationLinks pathname="/gestion-financiere/arrieres" page={page} hasNext={totalCount > page * pageSize} query={{ mandat: termId ?? "", membre: status ?? "", q: search }} />
    </div>
  </>;
}
