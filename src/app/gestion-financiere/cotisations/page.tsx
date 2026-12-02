import Link from "next/link";
import { CirclePlus, RefreshCw } from "lucide-react";
import { getSignedInUser } from "@/lib/auth";
import { formatFinancialDate, formatInr } from "@/lib/finance";
import { activateContributionPlanAction, previewContributionDuesAction, requestContributionTariffChangeAction, reviewContributionTariffChangeAction } from "@/app/gestion-financiere/actions";
import { ContributionPaymentForm } from "@/components/contribution-payment-form";
import { ContributionGenerationPanel } from "@/components/contribution-generation-panel";
import { ContributionPlanForm } from "@/components/contribution-plan-form";
import { ContributionPlanControls } from "@/components/contribution-plan-controls";
import { FinanceSubmitButton } from "@/components/finance-submit-button";
import { PaginationLinks } from "@/components/pagination-links";

type Props = { searchParams: Promise<{ plan?: string; statut?: string; erreur?: string; page?: string; annee?: string; situation?: string; q?: string; membre?: string }> };
type MemberOption = { id: string; member_number: string; first_name: string; last_name: string; member_status: "active" | "archived" };
type LedgerMember = { member_id: string; member_number: string; first_name: string; last_name: string; sex: string | null; initial_claim_inr: number; total_paid_inr: number; remaining_inr: number; treasurer_comment: string | null; payment_status: "up_to_date" | "partial" | "overdue"; total_count: number };

export default async function FinanceContributionsPage({ searchParams }: Props) {
  const [{ supabase, roles }, params] = await Promise.all([getSignedInUser(), searchParams]);
  if (!supabase) return null;
  const currentYear = Number(new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Kolkata", year: "numeric" }).format(new Date()));
  const localToday = new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Kolkata", year: "numeric", month: "2-digit", day: "2-digit" }).format(new Date());
  const { data: financialYearRows, error: financialYearsError } = await supabase.from("financial_years").select("year").eq("is_active", true).order("year", { ascending: false }).limit(100);
  const financialYears = (financialYearRows ?? []).map((item) => Number(item.year)).filter((item) => Number.isInteger(item) && item >= 1900 && item <= 2200);
  const requestedYear = /^\d{4}$/.test(params.annee ?? "") ? Number(params.annee) : null;
  const year = requestedYear && financialYears.includes(requestedYear)
    ? requestedYear
    : financialYears.includes(currentYear) ? currentYear : financialYears[0] ?? currentYear;
  const page = Math.max(1, Math.min(10000, Number.parseInt(params.page ?? "1", 10) || 1));
  const pageSize = 50;
  const validStatus = ["up_to_date", "partial", "overdue"].includes(params.situation ?? "") ? params.situation! : null;
  const search = params.q?.trim().slice(0, 80) ?? "";
  const planFilter = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(params.plan ?? "") ? params.plan : undefined;
  const [{ data: plans }, { data: terms, error: termsError }, { data: members, error: recoveryMembersError }, { data: ledger }, { data: tariffChanges }] = await Promise.all([
    supabase.from("contribution_plans").select("id,name,amount_inr,starts_on,ends_on,is_active,status,executive_term_id,first_due_period_start").eq("currency_code", "INR").order("starts_on", { ascending: false }).limit(50),
    supabase.from("executive_terms").select("id,title,starts_on,ends_on,is_current").not("ends_on", "is", null).order("starts_on", { ascending: false }).limit(50),
    planFilter ? supabase.rpc("get_finance_plan_payment_members", { p_plan_id: planFilter, p_member_id: null }) : supabase.rpc("get_finance_recovery_members", { p_year: year, p_member_id: null }),
    supabase.rpc("get_contribution_year_summary", { p_year: year, p_search: search || null, p_status: validStatus, p_limit: pageSize, p_offset: (page - 1) * pageSize }),
    supabase.from("contribution_plan_tariff_changes").select("id,plan_id,old_amount_inr,new_amount_inr,effective_from,reason,impact_snapshot,status,requested_at,review_note").order("requested_at", { ascending: false }).limit(50),
  ]);
  const eligibleMembers = (members ?? []) as MemberOption[];
  const rows = (ledger ?? []) as LedgerMember[];
  const totalCount = rows[0]?.total_count ?? 0;
  const currentTerm = terms?.find(term => term.starts_on <= localToday && term.ends_on >= localToday);
  const { data: termTotals, error: termTotalsError } = currentTerm
    ? await supabase.rpc("get_finance_contribution_term_overview", { p_term_id: currentTerm.id })
    : { data: null, error: null };
  const totals = termTotals?.[0];
  const canManagePlans = roles.some((role) => role === "treasurer" || role === "super_admin");
  const isSuperAdmin = roles.includes("super_admin");
  const planControls = canManagePlans ? await Promise.all((plans ?? []).map(async (plan) => {
    const { data } = await supabase.rpc("get_contribution_plan_controls", { p_plan_id: plan.id });
    return [plan.id, data?.[0] ?? null] as const;
  })) : [];
  const controlsByPlan = new Map(planControls);
  const alerts: Record<string, string> = {
    "plan-invalide": "Vérifiez le mandat et le montant INR. Le mandat doit durer exactement douze mois.",
    "plan-deja-existant": "Un plan existe déjà pour ce mandat.",
    "plan-date-invalide": "La date de début n’est pas valide.",
    "plan-date-bloquee": "La date de début est verrouillée par le mandat ou l’historique financier du plan.",
    "plan-rattachement-invalide": "Sélectionnez un plan et un mandat valides.",
    "plan-rattachement-impossible": "Le rattachement est impossible : les dates doivent correspondre exactement et le plan ne doit avoir aucune échéance ou paiement.",
    "plan-suppression-bloquee": "Le plan ne peut pas être supprimé car il est lié à des échéances, paiements, allocations ou à un historique tarifaire.",
    "tarif-invalide": "La demande de modification tarifaire n’a pas abouti. Vérifiez le mois, le montant et le motif.",
    "generation-impossible": "Les échéances mensuelles n’ont pas pu être générées.",
    "generation-conflit-plan": "Une échéance INR existe déjà pour un membre à la même date de début dans un autre plan. Vérifiez les plans concernés. Aucune échéance de cette génération n’a été enregistrée.",
    "paiement-invalide": "Vérifiez le membre, la date, le montant reçu et la répartition des mois.",
    "repartition-invalide": "La répartition doit égaler le montant reçu et respecter le solde restant de chaque mois.",
    "recouvrement-archive-invalide": "Pour un membre archivé, choisissez uniquement des échéances INR existantes, échues et encore dues ; répartissez exactement le montant reçu sans dépasser leur solde.",
    "paiement-impossible": "Le paiement n’a pas été enregistré. Vérifiez l’année, le membre et les mois sélectionnés.",
    "paiement-acces-refuse": "Votre rôle ou votre authentification renforcée ne permet pas d’enregistrer ce paiement.",
    "paiement-membre-introuvable": "Le membre sélectionné n’existe plus ou n’est pas éligible à ce recouvrement.",
    "paiement-donnees-invalides": "Les informations du paiement sont invalides. Vérifiez la date, le montant et le mode choisi.",
    "paiement-erreur-base": "Le paiement a été annulé par une erreur de configuration de la base financière. Aucune donnée n’a été enregistrée ; la correction doit être synchronisée sur Supabase.",
    "annee-financiere-inactive": "Cette année financière n’existe pas ou est inactive. Choisissez une année active dans la liste.",
  };
  const planCards = (plans ?? []).map(async (plan) => {
    const planYear = Number(plan.starts_on.slice(0, 4));
    const planInTerm = Boolean(plan.executive_term_id && plan.starts_on <= localToday && plan.ends_on >= localToday);
    const control = controlsByPlan.get(plan.id);
    const term = terms?.find((item) => item.id === plan.executive_term_id);
    const planStartDate = new Date(`${plan.starts_on}T00:00:00Z`);
    const periodStarts = Array.from({ length: 12 }, (_, index) => {
      const absoluteMonth = planStartDate.getUTCMonth() + index;
      const year = planStartDate.getUTCFullYear() + Math.floor(absoluteMonth / 12);
      const month = absoluteMonth % 12;
      const day = Math.min(planStartDate.getUTCDate(), new Date(Date.UTC(year, month + 1, 0)).getUTCDate());
      return new Date(Date.UTC(year, month, day)).toISOString().slice(0, 10);
    });
    const todayMonth = `${currentYear}-${new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Kolkata", month: "2-digit" }).format(new Date())}-01`;
    const active = plan.status === "active" && planInTerm;
    const planStatusLabel = plan.status === "draft" ? "Brouillon"
      : plan.ends_on < localToday ? "Terminé"
        : plan.starts_on > localToday ? "À venir"
          : !plan.executive_term_id ? "Sans mandat" : "Actif";
    const initialFirstPeriod = plan.first_due_period_start ?? plan.starts_on;
    const initialPreviewResult = active && canManagePlans
      ? await previewContributionDuesAction(plan.id, initialFirstPeriod)
      : null;
    const initialPreview = initialPreviewResult?.preview ?? null;
    const attachableTerms = !plan.executive_term_id ? (terms ?? []).filter((candidate) =>
      candidate.starts_on === plan.starts_on && candidate.ends_on === plan.ends_on
      && !(plans ?? []).some((other) => other.executive_term_id === candidate.id)) : [];
    const periods = periodStarts.map((start) => ({
      value: start,
      label: new Intl.DateTimeFormat("fr-FR", { month: "long", year: "numeric", timeZone: "UTC" }).format(new Date(`${start}T00:00:00Z`)),
    }));
    return <article className="finance-plan-card" key={plan.id}>
      <div className="admin-card-heading"><div><h3>{plan.name} · {formatInr(plan.amount_inr)}</h3><p>{term?.title ?? "Plan sans mandat associé"} · {formatFinancialDate(plan.starts_on)} – {formatFinancialDate(plan.ends_on)}</p></div><span className={`status-chip ${planStatusLabel !== "Actif" ? "draft" : ""}`}>{planStatusLabel}</span></div>
      {plan.status === "draft" && canManagePlans && <form action={activateContributionPlanAction}><input type="hidden" name="plan_id" value={plan.id} /><FinanceSubmitButton pendingLabel="Activation…">Activer le plan</FinanceSubmitButton></form>}
      {plan.status === "active" && !plan.executive_term_id && <p className="admin-form-note">Ce plan historique n’est pas lié à un mandat. Il reste consultable, mais aucune nouvelle échéance ne sera créée à partir de lui.</p>}
      {active && canManagePlans && <section>
        <p className="admin-form-note">Le suivi annuel filtre la consultation ({year}). La génération couvre les périodes autorisées jusqu’au {formatFinancialDate(plan.ends_on)}.</p>
        {financialYears.filter((consultationYear) => consultationYear !== year && consultationYear >= planYear && consultationYear <= Number(plan.ends_on.slice(0, 4))).map((consultationYear) =>
          <Link key={consultationYear} className="text-link" href={`/gestion-financiere/cotisations?annee=${consultationYear}#suivi-annuel`}>Consulter les échéances de {consultationYear}</Link>
        )}
        {initialPreview ? <ContributionGenerationPanel key={`${plan.id}:${initialFirstPeriod}:${plan.first_due_period_start ?? "a-fixer"}`} planId={plan.id} financialYear={planYear} initialFirstPeriod={initialFirstPeriod} periods={periods} initialPreview={initialPreview} historicalFirstPeriod={plan.first_due_period_start} />
          : <p className="admin-form-note" role="status">{initialPreviewResult?.error ?? "La base n’a renvoyé aucun aperçu pour ce plan."}</p>}
        {canManagePlans && <details className="tariff-request"><summary>Demander une modification du tarif</summary><form action={requestContributionTariffChangeAction} className="admin-form"><input type="hidden" name="plan_id" value={plan.id} /><label>Mois d’application<select name="effective_from" required defaultValue=""><option value="" disabled>Choisir un mois futur</option>{periodStarts.filter((start) => start.slice(0, 7) > todayMonth.slice(0, 7)).map((start) => <option key={start} value={start}>{new Intl.DateTimeFormat("fr-FR", { month: "long", year: "numeric", timeZone: "UTC" }).format(new Date(`${start}T00:00:00Z`))}</option>)}</select></label><label>Nouveau montant mensuel (INR)<input name="new_amount_inr" type="text" inputMode="numeric" placeholder="Ex. 100" required /></label><label>Motif<textarea name="reason" minLength={5} maxLength={1000} required /></label><FinanceSubmitButton pendingLabel="Envoi…">Envoyer la demande</FinanceSubmitButton></form></details>}
      </section>}
      {canManagePlans && control && <ContributionPlanControls planId={plan.id} startsOn={plan.starts_on} endsOn={plan.ends_on} canEditStart={control.can_edit_start} canDelete={control.can_delete} hasDues={control.has_dues} hasPayments={control.has_payments} hasAllocations={control.has_allocations} attachableTerms={attachableTerms} />}
      {canManagePlans && !control && <p className="admin-form-note">Les contrôles de modification du plan ne sont pas disponibles tant que le contrôle serveur des échéances n’a pas répondu.</p>}
    </article>;
  });
  const statusLabel = (status: LedgerMember["payment_status"]) => status === "overdue" ? "En retard" : status === "partial" ? "Partiellement payé" : "À jour";
  return <>
    <div className="admin-page-heading"><div><div className="eyebrow eyebrow-green">COTISATIONS · INR</div><h1>Cotisations et arriérés</h1><p>Suivez les créances, les versements et les soldes des membres pour une année financière.</p></div></div>
    {financialYearsError && <div role="alert" className="form-error finance-alert">Le référentiel des années financières n’est pas disponible. Appliquez la migration locale 202611290002_financial_year_reference avant d’enregistrer ou filtrer un paiement.</div>}
    {params.statut && <div role="status" className="form-success finance-alert">{({"plan-cree":"Plan de cotisation créé pour le mandat.","plan-active":"Plan activé.","plan-date-modifiee":"Date de début du plan mise à jour.","plan-rattache":"Plan rattaché au mandat sans réécrire ses dates ni ses écritures.","plan-supprime":"Plan sans activité financière supprimé ; sa trace est conservée dans le journal d’audit.","tarif-demande":"Demande tarifaire envoyée au Super Admin.","tarif-approuve":"Nouveau tarif approuvé et appliqué aux échéances futures admissibles.","tarif-refuse":"Demande tarifaire refusée.","paiement-enregistre":"Paiement enregistré selon la répartition choisie."} as Record<string,string>)[params.statut] ?? params.statut.replaceAll("-", " ")}</div>}
    {params.erreur && alerts[params.erreur] && <div role="alert" className="form-error finance-alert">{alerts[params.erreur]}</div>}

    <section aria-labelledby="contribution-term-overview">
      <h2 id="contribution-term-overview">Cotisations du mandat en cours</h2>
      {termsError || termTotalsError || (currentTerm && !totals) ? <p role="alert">Les indicateurs du mandat sont indisponibles.</p> : !currentTerm ? <p>Aucun mandat en cours.</p> : <>
        <p>{currentTerm.title} · {formatFinancialDate(currentTerm.starts_on)} – {formatFinancialDate(currentTerm.ends_on)}</p>
        <p>Ces indicateurs couvrent le mandat entier. Le filtre annuel ci-dessous agit sur le suivi détaillé.</p>
        <div className="admin-stats finance-stats contribution-overview">
          <div className="admin-stat"><span>Total des cotisations attendues</span><strong>{formatInr(totals.expected_inr)}</strong></div>
          <div className="admin-stat"><span>Total encaissé</span><strong>{formatInr(totals.collected_inr)}</strong></div>
          <div className="admin-stat"><span>Total restant à payer</span><strong>{formatInr(totals.remaining_inr)}</strong></div>
          <div className="admin-stat"><span>Membres à jour</span><strong>{totals.members_paid}</strong></div>
          <div className="admin-stat"><span>Membres avec un solde</span><strong>{totals.members_with_balance}</strong></div>
          <div className="admin-stat"><span>Mois impayés</span><strong>{totals.unpaid_months}</strong></div>
        </div>
        <p>Les mois impayés incluent les périodes futures et les paiements partiels. Ils ne représentent pas tous des retards.</p>
      </>}
    </section>

    <div className="contribution-toolbox">
      <details className="admin-card contribution-tool" open={Boolean(params.membre || planFilter)}><summary><CirclePlus size={19} /> Enregistrer un paiement</summary><p>Choisissez les échéances échues ou futures et répartissez vous-même le montant reçu. Les membres archivés apparaissent uniquement s’ils ont une échéance échue avec un solde restant.</p><nav aria-label="Périmètre des paiements"><Link href={`?annee=${year}`}>Par année financière</Link>{(plans ?? []).map(plan => <p key={plan.id}><Link aria-current={plan.id === planFilter ? "page" : undefined} href={`?annee=${year}&plan=${plan.id}`}>{plan.name} — mandat entier</Link></p>)}</nav>{!planFilter && financialYearsError ? <div className="admin-empty">Impossible d’ouvrir le formulaire tant que le référentiel des années financières n’est pas disponible.</div> : recoveryMembersError ? <div role="alert" className="form-error">La liste des membres à recouvrer n’a pas pu être chargée. Vérifiez que la migration locale des fonctions de recouvrement est appliquée à la base de test.</div> : eligibleMembers.length ? <ContributionPaymentForm key={planFilter ?? year} planId={planFilter} members={eligibleMembers} financialYears={financialYears} initialYear={year} initialMemberId={eligibleMembers.some((member) => member.id === params.membre) ? params.membre : ""} /> : <div className="admin-empty">Aucun membre ne possède d’échéance INR avec un solde pouvant être encaissé dans cette sélection.</div>}</details>
      <details className="admin-card contribution-tool"><summary><RefreshCw size={19} /> Plans et échéances</summary><p>Un mandat du Bureau exécutif correspond à un plan unique couvrant ses douze mois. Les nouveaux membres éligibles sont rattachés automatiquement.</p>
        {canManagePlans && <div className="contribution-plan-create"><h3>Créer un plan pour un mandat</h3><ContributionPlanForm terms={(terms ?? []).filter((term) => term.ends_on >= localToday && !(plans ?? []).some((plan) => plan.executive_term_id === term.id))} /></div>}
        {planCards.length ? <div className="admin-list">{await Promise.all(planCards)}</div> : <div className="admin-empty">Aucun plan. Créez-en un pour le mandat concerné.</div>}
        {(tariffChanges ?? []).length > 0 && <section className="tariff-requests"><h3>Historique des demandes tarifaires</h3>{tariffChanges!.map((change) => <article className="admin-list-row" key={change.id}><div><strong>{formatInr(change.old_amount_inr)} → {formatInr(change.new_amount_inr)} dès {formatFinancialDate(change.effective_from)}</strong><p>{change.reason}</p><small>Échéances déjà générées concernées : {change.impact_snapshot?.unpaid ?? 0} impayée(s), {change.impact_snapshot?.partial ?? 0} partielle(s), {change.impact_snapshot?.notConcerned ?? 0} non concernée(s), {change.impact_snapshot?.partialAboveNewRate ?? 0} paiement(s) partiel(s) incompatibles avec le nouveau tarif. Les périodes créées plus tard reprendront le tarif approuvé ; les paiements complets restent inchangés.</small><span className={`status-chip ${change.status === "pending" ? "draft" : ""}`}>{change.status === "pending" ? "En attente" : change.status === "approved" ? "Approuvée" : "Refusée"}</span></div>{isSuperAdmin && change.status === "pending" && <div className="tariff-review-actions">{[true,false].map((approve) => <form action={reviewContributionTariffChangeAction} key={String(approve)}><input type="hidden" name="request_id" value={change.id} /><input type="hidden" name="approve" value={String(approve)} /><input name="review_note" maxLength={1000} placeholder="Note (facultative)" /><button className={approve ? "admin-submit" : "admin-submit admin-submit-secondary"} type="submit">{approve ? "Approuver" : "Refuser"}</button></form>)}</div>}</article>)}</section>}
      </details>
    </div>

    <div className="admin-card contribution-ledger-card">
      <div className="admin-card-heading" id="suivi-annuel"><div><div className="eyebrow eyebrow-green">SUIVI ANNUEL</div><h2>Situation des membres · {year}</h2><p>Les soldes sont calculés à partir des échéances et paiements enregistrés.</p></div></div>
      <form className="finance-filter-bar" method="get"><label>Année financière<select name="annee" required disabled={!financialYears.length} defaultValue={financialYears.includes(year) ? year : ""}>{financialYears.length ? financialYears.map((financialYear) => <option key={financialYear} value={financialYear}>{financialYear}</option>) : <option value="">Aucune année active</option>}</select></label><label>Rechercher un membre<input name="q" defaultValue={search} placeholder="Nom ou numéro ADEIO" /></label><label>Situation<select name="situation" defaultValue={params.situation ?? ""}><option value="">Toutes</option><option value="up_to_date">À jour</option><option value="partial">Partiellement payé</option><option value="overdue">En retard</option></select></label><button className="admin-submit admin-submit-secondary" type="submit" disabled={!financialYears.length}>Filtrer</button></form>
      <div className="member-table-scroll"><table className="member-table contribution-ledger"><thead><tr><th>Membre</th><th>Genre</th><th>Créance initiale</th><th>Total payé</th><th>Solde restant</th><th>Commentaire</th><th>Situation</th><th>Action</th></tr></thead><tbody>{rows.map((member) => <tr key={member.member_id}><td><strong>{member.first_name} {member.last_name}</strong><small>{member.member_number}</small></td><td>{member.sex === "male" ? "M" : member.sex === "female" ? "F" : "—"}</td><td>{formatInr(member.initial_claim_inr)}</td><td>{formatInr(member.total_paid_inr)}</td><td className={member.remaining_inr ? "finance-amount" : ""}>{formatInr(member.remaining_inr)}</td><td>{member.treasurer_comment || "—"}</td><td><span className={`status-chip ${member.payment_status === "overdue" ? "draft" : ""}`}>{statusLabel(member.payment_status)}</span></td><td><Link href={`/gestion-financiere/cotisations/${member.member_id}?annee=${year}`} className="text-link">Voir les détails</Link></td></tr>)}</tbody></table></div>
      {!rows.length && <div className="admin-empty">Aucune créance trouvée pour cette année. Créez un plan puis générez les échéances.</div>}
      <PaginationLinks pathname="/gestion-financiere/cotisations" page={page} hasNext={totalCount > page * pageSize} query={{ annee: String(year), q: search, situation: params.situation ?? "" }} />
    </div>
  </>;
}
