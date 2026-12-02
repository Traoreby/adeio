import Link from "next/link";
import { redirect } from "next/navigation";
import { ArrowLeft, Banknote, CalendarClock, ReceiptText } from "lucide-react";
import { notFound } from "next/navigation";
import { getSignedInUser } from "@/lib/auth";
import { formatFinancialDate, formatInr } from "@/lib/finance";
import { PaginationLinks } from "@/components/pagination-links";
import { ContributionPaymentCorrection } from "@/components/contribution-payment-correction";

type Props = { params: Promise<{ memberId: string }>; searchParams: Promise<{ annee?: string; page?: string; statut?: string; erreur?: string; detail?: string }> };
type Identity = { id: string; member_number: string; first_name: string; last_name: string; sex: string | null; status: string };
type Summary = { initial_claim_inr: number; total_paid_inr: number; remaining_inr: number; payment_status: "up_to_date" | "partial" | "overdue"; total_count: number };
type Month = { month_number: number; month_due_inr: number; month_paid_inr: number; month_remaining_inr: number; payment_status: string };
type Payment = { payment_id: string; reference: string; paid_on: string; amount_inr: number; payment_method: "cash" | "online"; note: string | null; recorded_by: string | null; months: number[]; total_count: number };

const monthNames = ["Janvier", "Février", "Mars", "Avril", "Mai", "Juin", "Juillet", "Août", "Septembre", "Octobre", "Novembre", "Décembre"];

export default async function ContributionMemberDetailsPage({ params, searchParams }: Props) {
  const [{ memberId }, query, { supabase, roles }] = await Promise.all([params, searchParams, getSignedInUser()]);
  if (!supabase || !/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(memberId)) notFound();
  if (!roles.some((role) => role === "treasurer" || role === "auditor" || role === "super_admin")) redirect("/espace-membre?erreur=acces-refuse");
  const currentYear = Number(new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Kolkata", year: "numeric" }).format(new Date()));
  const { data: financialYearRows, error: financialYearsError } = await supabase.from("financial_years").select("year").eq("is_active", true).order("year", { ascending: false }).limit(100);
  const financialYears = (financialYearRows ?? []).map((item) => Number(item.year)).filter((item) => Number.isInteger(item) && item >= 1900 && item <= 2200);
  const requestedYear = /^\d{4}$/.test(query.annee ?? "") ? Number(query.annee) : null;
  const year = requestedYear && financialYears.includes(requestedYear)
    ? requestedYear
    : financialYears.includes(currentYear) ? currentYear : financialYears[0] ?? currentYear;
  const page = Math.max(1, Math.min(10000, Number.parseInt(query.page ?? "1", 10) || 1));
  const pageSize = 50;
  const { data: identityRows, error: identityError } = await supabase.rpc("get_finance_member_contribution_identity", { p_member_id: memberId });
  if (identityError) throw new Error("La fiche du membre n’a pas pu être chargée.");
  const member = (identityRows as Identity[] | null)?.[0];
  if (!member) notFound();
  const [{ data: summaries }, { data: months }, { data: paymentRows }] = await Promise.all([
    supabase.rpc("get_contribution_year_summary", { p_year: year, p_search: member.member_number, p_status: null, p_limit: 1, p_offset: 0 }),
    supabase.rpc("get_contribution_month_breakdown", { p_member_id: memberId, p_year: year }),
    supabase.rpc("get_contribution_payment_history", { p_year: year, p_month: null, p_method: null, p_search: member.member_number, p_limit: pageSize, p_offset: (page - 1) * pageSize }),
  ]);
  const summary = (summaries as Summary[] | null)?.[0];
  const monthlyRows = (months ?? []) as Month[];
  const payments = (paymentRows ?? []) as Payment[];
  const paymentIds = payments.map((payment) => payment.payment_id);
  const { data: correctionRows } = paymentIds.length
    ? await supabase.from("contribution_payments").select("id,corrected_at,corrected_by,correction_reason").in("id", paymentIds)
    : { data: [] as { id: string; corrected_at: string | null; corrected_by: string | null; correction_reason: string | null }[] };
  const correctionActorIds = [...new Set((correctionRows ?? []).map((row) => row.corrected_by).filter((id): id is string => Boolean(id)))];
  const { data: correctionActors } = correctionActorIds.length
    ? await supabase.from("profiles").select("user_id,display_name").in("user_id", correctionActorIds)
    : { data: [] as { user_id: string; display_name: string | null }[] };
  const correctionByPayment = new Map((correctionRows ?? []).map((row) => [row.id, row]));
  const correctionActorNames = new Map((correctionActors ?? []).map((row) => [row.user_id, row.display_name?.trim() || "Personnel financier"]));
  const paymentCount = payments[0]?.total_count ?? 0;
  const monthLabel = (number: number) => monthNames[number - 1] ?? "Mois inconnu";
  const statusText = (status: string) => status === "not_concerned" ? "Non concerné" : status === "paid_early" ? "Payé en avance" : status === "overdue" ? "En retard" : status === "not_due" ? "Pas encore échu" : status === "paid" ? "Payé" : status === "partial" ? "Partiellement payé" : status === "not_generated" ? "Non généré" : "Non payé";
  const financeMessages: Record<string, string> = {
    "paiement-corrige": "Le paiement a été corrigé ; ses allocations et les soldes concernés ont été recalculés.",
    "paiement-supprime": "Le paiement a été retiré ; une contrepassation comptable a été enregistrée et les soldes recalculés.",
    "correction-paiement-invalide": "Vérifiez les données et saisissez un motif d’au moins 10 caractères.",
    "suppression-paiement-invalide": "Saisissez un motif d’au moins 10 caractères.",
    "paiement-correction-acces-refuse": "Cette action est réservée au Trésorier, au Commissaire aux comptes et au Super Admin avec une session autorisée.",
    "paiement-bilan-publie": query.detail || "Un bilan publié couvre cette date. Retirez ou remplacez ce bilan, corrigez le paiement, puis republiez-le.",
    "paiement-correction-solde": "Le nouveau montant dépasse le solde disponible des échéances échues ; aucune correction n’a été enregistrée.",
    "correction-paiement-impossible": "La correction n’a pas abouti. Aucune modification partielle n’a été conservée.",
    "suppression-paiement-impossible": "La suppression n’a pas abouti. Aucune modification partielle n’a été conservée.",
  };

  return <>
    <div className="admin-page-heading contribution-detail-heading"><div><Link href={`/gestion-financiere/cotisations?annee=${year}`} className="text-link"><ArrowLeft size={15} /> Retour aux cotisations</Link><div className="eyebrow eyebrow-green">DÉTAIL DU MEMBRE · {year}</div><h1>{member.first_name} {member.last_name}</h1><p>{member.member_number} · {member.sex === "male" ? "Homme" : member.sex === "female" ? "Femme" : "Genre non renseigné"} · {member.status === "active" ? "Actif" : "Archivé"}</p></div><form className="contribution-year-select" method="get"><label htmlFor="detail-year">Année financière</label><select id="detail-year" name="annee" required disabled={!financialYears.length || Boolean(financialYearsError)} defaultValue={financialYears.includes(year) ? year : ""}>{financialYears.length ? financialYears.map((financialYear) => <option key={financialYear} value={financialYear}>{financialYear}</option>) : <option value="">Aucune année active</option>}</select><button className="admin-submit admin-submit-secondary" type="submit" disabled={!financialYears.length || Boolean(financialYearsError)}>Afficher</button></form></div>
    {query.statut && financeMessages[query.statut] && <div role="status" className="form-success finance-alert">{financeMessages[query.statut]}</div>}
    {query.erreur && financeMessages[query.erreur] && <div role="alert" className="form-error finance-alert">{financeMessages[query.erreur]}</div>}
    {financialYearsError && <div role="alert" className="form-error finance-alert">Le référentiel des années financières n’est pas disponible. Appliquez la migration locale 202611290002_financial_year_reference avant de filtrer par année.</div>}
    <div className="admin-stats finance-stats contribution-detail-stats"><div className="admin-stat"><span><Banknote size={14} /> Cotisations attendues</span><strong>{formatInr(summary?.initial_claim_inr)}</strong></div><div className="admin-stat"><span>Total payé</span><strong>{formatInr(summary?.total_paid_inr)}</strong></div><div className="admin-stat"><span><CalendarClock size={14} /> Solde restant</span><strong>{formatInr(summary?.remaining_inr)}</strong></div></div>
    <div className="admin-card"><div className="admin-card-heading"><div><h2>Les 12 mois de {year}</h2><p>Les paiements sont rapprochés des échéances mensuelles enregistrées.</p></div></div><div className="member-table-scroll"><table className="member-table"><thead><tr><th>Mois</th><th>Montant dû</th><th>Montant payé</th><th>Solde restant</th><th>Situation</th></tr></thead><tbody>{monthlyRows.map((month) => <tr key={month.month_number}><td>{monthLabel(month.month_number)}</td><td>{formatInr(month.month_due_inr)}</td><td>{formatInr(month.month_paid_inr)}</td><td className={month.month_remaining_inr > 0 ? "finance-amount" : ""}>{formatInr(month.month_remaining_inr)}</td><td><span className={`status-chip ${month.payment_status === "unpaid" || month.payment_status === "partial" ? "draft" : ""}`}>{statusText(month.payment_status)}</span></td></tr>)}</tbody></table></div></div>
    <div className="admin-card"><div className="admin-card-heading"><div><h2><ReceiptText size={18} /> Historique des paiements</h2><p>La liste est filtrée par année d’échéance. Un règlement réparti sur deux années apparaît dans les deux vues avec la même référence. Le montant indiqué est celui du reçu entier.</p></div></div><div className="admin-list">{payments.map((payment) => { const correction = correctionByPayment.get(payment.payment_id); return <article className="admin-list-row contribution-payment-history-row" key={payment.payment_id}><div><h3>{formatFinancialDate(payment.paid_on)} · {payment.payment_method === "online" ? "Online" : "Espèces"}</h3><p>Année d’encaissement {payment.paid_on.slice(0, 4)} · année de l’échéance {year} · {payment.months.map(monthLabel).join(", ")} · Référence {payment.reference}</p><small>{payment.note || "Aucun commentaire"}{payment.recorded_by ? ` · Enregistré par ${payment.recorded_by}` : ""}</small>{correction?.corrected_at && <p className="contribution-payment-corrected">Corrigé le {formatFinancialDate(correction.corrected_at)} par {correctionActorNames.get(correction.corrected_by ?? "") ?? "Personnel financier"}{correction.correction_reason ? ` · Motif : ${correction.correction_reason}` : ""}</p>}</div><div className="contribution-payment-history-actions"><strong>Reçu : {formatInr(payment.amount_inr)}</strong><ContributionPaymentCorrection paymentId={payment.payment_id} memberId={memberId} year={year} reference={payment.reference} paidOn={payment.paid_on} amountInr={payment.amount_inr} method={payment.payment_method} note={payment.note} /></div></article>; })}{!payments.length && <div className="admin-empty">Aucun paiement alloué aux échéances de cette année.</div>}</div><PaginationLinks pathname={`/gestion-financiere/cotisations/${memberId}`} page={page} hasNext={paymentCount > page * pageSize} query={{ annee: String(year) }} /></div>
  </>;
}
