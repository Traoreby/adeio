import Link from "next/link";
import { Archive, ArrowRight } from "lucide-react";
import { redirect } from "next/navigation";
import { getSignedInUser } from "@/lib/auth";
import { formatFinancialDate, formatInr } from "@/lib/finance";

type Props = { searchParams: Promise<{ mandat?: string; plan?: string }> };
type Term = { id: string; title: string; starts_on: string; ends_on: string | null; is_current: boolean };
type Plan = { id: string; name: string; starts_on: string; ends_on: string | null; amount_inr: number | null; amount_fcfa: number | null; currency_code: string; status: string; executive_term_id: string | null };

const formatHistoricalAmount = (amount: number | null | undefined, currency: string) => currency === "INR"
  ? formatInr(Number(amount ?? 0))
  : `${new Intl.NumberFormat("fr-FR", { maximumFractionDigits: 0 }).format(Number(amount ?? 0))} XOF`;

export default async function FinancialArchivesPage({ searchParams }: Props) {
  const [{ supabase }, params] = await Promise.all([getSignedInUser(), searchParams]);
  if (!supabase) return null;

  // Keep old archive links working while using a clean detail URL going forward.
  const archiveId = params.mandat ?? params.plan;
  if (archiveId && /^[0-9a-f-]{36}$/i.test(archiveId)) redirect(`/gestion-financiere/archives/${archiveId}`);

  const [{ data: terms }, { data: plans }] = await Promise.all([
    supabase.from("executive_terms").select("id,title,starts_on,ends_on,is_current").order("starts_on", { ascending: false }).limit(100),
    supabase.from("contribution_plans").select("id,name,starts_on,ends_on,amount_inr,amount_fcfa,currency_code,status,executive_term_id").order("starts_on", { ascending: false }).limit(200),
  ]);
  const termRows = (terms ?? []) as Term[];
  const planRows = (plans ?? []) as Plan[];
  const plansByTerm = new Map<string, Plan[]>();
  for (const plan of planRows) {
    if (!plan.executive_term_id) continue;
    plansByTerm.set(plan.executive_term_id, [...(plansByTerm.get(plan.executive_term_id) ?? []), plan]);
  }
  const unlinkedPlans = planRows.filter((plan) => !plan.executive_term_id);
  const localToday = new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Kolkata", year: "numeric", month: "2-digit", day: "2-digit" }).format(new Date());
  const activeTerms = termRows.filter((term) => term.starts_on <= localToday && (!term.ends_on || term.ends_on >= localToday)).length;
  const finishedTerms = termRows.filter((term) => Boolean(term.ends_on && term.ends_on < localToday)).length;

  return <>
    <div className="admin-page-heading"><div><div className="eyebrow eyebrow-green">HISTORIQUE FINANCIER</div><h1>Archives financières</h1><p>Choisissez un mandat pour consulter ses cotisations, règlements, opérations et bilans publiés. Les données historiques restent rattachées à leurs écritures d’origine.</p></div><span className="admin-heading-mark"><Archive size={20} /></span></div>
    <div className="admin-stats finance-stats archive-overview">
      <div className="admin-stat"><span>Mandats enregistrés</span><strong>{termRows.length}</strong></div>
      <div className="admin-stat"><span>Mandats en cours</span><strong>{activeTerms}</strong></div>
      <div className="admin-stat"><span>Mandats terminés</span><strong>{finishedTerms}</strong></div>
      <div className="admin-stat"><span>Plans sans mandat lié</span><strong>{unlinkedPlans.length}</strong></div>
    </div>

    <section className="admin-card archive-term-list">
      <div className="admin-card-heading"><div><div className="eyebrow eyebrow-green">CONSULTATION PAR MANDAT</div><h2>Mandats enregistrés</h2><p>Les archives sont ouvertes dans une page dédiée pour garder la liste simple à parcourir.</p></div></div>
      {termRows.length ? <div className="admin-list">{termRows.map((term) => {
        const state = term.starts_on > localToday ? "À venir" : term.ends_on && term.ends_on < localToday ? "Terminé" : "En cours";
        const linkedPlans = plansByTerm.get(term.id) ?? [];
        return <article className="admin-list-row archive-term-row" key={term.id}>
          <div><h3>{term.title}</h3><p>{formatFinancialDate(term.starts_on)} – {term.ends_on ? formatFinancialDate(term.ends_on) : "Fin non renseignée"} · {linkedPlans.length ? `${linkedPlans.length} plan${linkedPlans.length > 1 ? "s" : ""}` : "Aucun plan associé"}</p>
            <div className="archive-term-plans">{linkedPlans.length ? linkedPlans.map((plan) => <span key={plan.id}>{plan.name} · {formatHistoricalAmount(plan.currency_code === "INR" ? plan.amount_inr : plan.amount_fcfa, plan.currency_code)} / mois</span>) : <span>Les archives de cotisation apparaîtront ici lorsqu’un plan sera associé.</span>}</div>
          </div>
          <span className={`status-chip ${state === "Terminé" ? "draft" : ""}`}>{state}</span>
          <Link className="text-link" href={`/gestion-financiere/archives/${term.id}`}>Consulter <ArrowRight size={14} /></Link>
        </article>;
      })}</div> : <div className="admin-empty archive-no-terms">Créez d&apos;abord le mandat du bureau en fonction pour y rattacher les cotisations. <Link href="/admin/bureau" className="text-link">Créer le mandat du Bureau exécutif <ArrowRight size={14} /></Link><span>Aucun plan historique ne sera rattaché automatiquement.</span></div>}
    </section>

    {unlinkedPlans.length > 0 && <section className="admin-card archive-unlinked-plans">
      <div className="admin-card-heading"><div><h2>Plans sans mandat associé</h2><p>Ces plans restent consultables séparément. Aucun rattachement historique n’a été inventé.</p></div></div>
      <div className="admin-list">{unlinkedPlans.map((plan) => <article className="admin-list-row" key={plan.id}><div><h3>{plan.name}</h3><p>{formatFinancialDate(plan.starts_on)} – {plan.ends_on ? formatFinancialDate(plan.ends_on) : "Fin non renseignée"} · {formatHistoricalAmount(plan.currency_code === "INR" ? plan.amount_inr : plan.amount_fcfa, plan.currency_code)} par mois</p></div><span className={`status-chip ${plan.status === "finished" ? "draft" : ""}`}>{plan.status === "active" ? "Actif" : plan.status === "finished" ? "Terminé" : "Brouillon"}</span><Link className="text-link" href={`/gestion-financiere/archives/${plan.id}`}>Consulter <ArrowRight size={14} /></Link>{termRows.length > 0 && <Link className="text-link" href="/gestion-financiere/cotisations">Gérer le rattachement <ArrowRight size={14} /></Link>}</article>)}</div>
    </section>}
  </>;
}
