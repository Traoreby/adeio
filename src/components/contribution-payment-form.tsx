"use client";

import { useEffect, useMemo, useState, useTransition } from "react";
import { recordContributionPaymentAction, setContributionDueConcernStatusAction } from "@/app/gestion-financiere/actions";
import { FinanceSubmitButton } from "@/components/finance-submit-button";

type MemberOption = { id: string; member_number: string; first_name: string; last_name: string; member_status: "active" | "archived" };
type DueMonth = { period_start?: string; due_id: string | null; month_number: number; month_due_inr: number; month_paid_inr: number; month_remaining_inr: number; payment_status: string };
type Props = { planId?: string; members: MemberOption[]; financialYears: number[]; initialYear: number; initialMemberId?: string };

const statusLabels: Record<string, string> = { paid: "Payé", paid_early: "Payé en avance", partial: "Partiellement payé", unpaid: "Non payé", overdue: "En retard", not_generated: "Non généré" };

const monthNames = ["Janvier", "Février", "Mars", "Avril", "Mai", "Juin", "Juillet", "Août", "Septembre", "Octobre", "Novembre", "Décembre"];

export function ContributionPaymentForm({ planId, members, financialYears, initialYear, initialMemberId = "" }: Props) {
  const [memberId, setMemberId] = useState(initialMemberId);
  const [year, setYear] = useState(String(initialYear));
  const [months, setMonths] = useState<DueMonth[]>([]);
  const [selected, setSelected] = useState<Record<string, string>>({});
  const [amountReceived, setAmountReceived] = useState("");
  const [loadedKey, setLoadedKey] = useState("");
  const [loadError, setLoadError] = useState("");
  const [reloadVersion, setReloadVersion] = useState(0);
  const [concernStatusMonth, setConcernStatusMonth] = useState<number | null>(null);
  const [concernReason, setConcernReason] = useState("");
  const [concernFeedback, setConcernFeedback] = useState("");
  const [concernFeedbackError, setConcernFeedbackError] = useState(false);
  const [isConcernPending, startConcernTransition] = useTransition();
  const requestKey = memberId && /^\d{4}$/.test(year) ? `${memberId}:${year}` : "";
  const loading = Boolean(requestKey && loadedKey !== requestKey);
  const visibleLoadError = requestKey && loadedKey === requestKey ? loadError : "";
  const selectedMember = members.find((member) => member.id === memberId);
  const selectedMemberIsArchived = selectedMember?.member_status === "archived";
  const [validationError, setValidationError] = useState("");
  const [paidOn, setPaidOn] = useState(() => new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Kolkata", year: "numeric", month: "2-digit", day: "2-digit" }).format(new Date()));
  const allocatedTotal = useMemo(() => Object.values(selected).reduce((sum, value) => sum + (Number(value) || 0), 0), [selected]);

  useEffect(() => {
    if (!requestKey) return;
    const controller = new AbortController();
    fetch(`/api/finances/contributions?member_id=${encodeURIComponent(memberId)}&year=${encodeURIComponent(year)}${planId ? `&plan_id=${encodeURIComponent(planId)}` : ""}`, { signal: controller.signal, cache: "no-store" })
      .then(async (response) => {
        const result = await response.json() as { months?: DueMonth[]; error?: string };
        if (!response.ok) throw new Error(result.error ?? "Le détail des mois n’a pas pu être chargé.");
        if (controller.signal.aborted) return;
        setMonths(result.months ?? []);
        setLoadError("");
        setLoadedKey(requestKey);
      })
      .catch((error: unknown) => {
        if (error instanceof DOMException && error.name === "AbortError") return;
        setLoadError(error instanceof Error ? error.message : "Le détail des mois n’a pas pu être chargé.");
        setLoadedKey(requestKey);
      });
    return () => controller.abort();
  }, [memberId, requestKey, year, reloadVersion, planId]);

  const allocations = Object.entries(selected).filter(([, amount]) => Number(amount) > 0).map(([dueId, amount]) => ({ due_id: dueId, amount_inr: Number(amount) }));
  const allocationJson = JSON.stringify(allocations);

  function toggleMonth(row: DueMonth, checked: boolean) {
    if (!row.due_id) return;
    setValidationError("");
    setSelected((current) => {
      const next = { ...current };
      if (checked) next[row.due_id!] = "";
      else delete next[row.due_id!];
      return next;
    });
  }

  function changeAllocation(row: DueMonth, value: string) {
    if (!row.due_id) return;
    const digits = value.replace(/\D/g, "").slice(0, 13);
    setSelected((current) => ({ ...current, [row.due_id!]: digits }));
    setValidationError("");
  }

  function changeMonthConcernStatus(month: DueMonth) {
    if (!month.due_id || isConcernPending || !concernReason.trim()) return;
    const isNotConcerned = month.payment_status !== "not_concerned";
    startConcernTransition(async () => {
      const result = await setContributionDueConcernStatusAction({ dueId: month.due_id!, isNotConcerned, reason: concernReason });
      setConcernFeedback(result.message);
      setConcernFeedbackError(!result.ok);
      if (!result.ok) return;
      setSelected((current) => {
        const next = { ...current };
        delete next[month.due_id!];
        return next;
      });
      setAmountReceived("");
      setConcernStatusMonth(null);
      setConcernReason("");
      setLoadedKey("");
      setReloadVersion((current) => current + 1);
    });
  }

  function validate(formData: FormData) {
    if (loading) { setValidationError("Attendez le chargement des soldes mensuels."); return false; }
    if (Object.values(selected).some((amount) => !Number.isInteger(Number(amount)) || Number(amount) <= 0)) {
      setValidationError("Saisissez manuellement un montant positif pour chaque mois sélectionné."); return false;
    }
    if (!allocations.length) { setValidationError("Sélectionnez au moins un mois et indiquez sa répartition."); return false; }
    if (allocations.some((allocation) => allocation.amount_inr > (months.find((month) => month.due_id === allocation.due_id)?.month_remaining_inr ?? 0))) {
      setValidationError("Une répartition dépasse le solde restant du mois sélectionné."); return false;
    }
    if (!Number.isSafeInteger(Number(amountReceived)) || Number(amountReceived) <= 0 || Number(amountReceived) !== allocatedTotal) {
      setValidationError("Le montant reçu doit être égal à la somme des montants répartis."); return false;
    }
    formData.set("allocations_json", allocationJson);
    return true;
  }

  return <form action={recordContributionPaymentAction} className="admin-form finance-form" onSubmit={(event) => {
    const formData = new FormData(event.currentTarget);
    if (!validate(formData)) { event.preventDefault(); return; }
    const hidden = event.currentTarget.querySelector<HTMLInputElement>('input[name="allocations_json"]');
    if (hidden) hidden.value = allocationJson;
  }}>
    {planId && <input type="hidden" name="plan_id" value={planId} />}
    <input type="hidden" name="allocations_json" value={allocationJson} readOnly />
    <div><label htmlFor="payment-member">Membre avec un solde à recouvrer</label><select id="payment-member" name="member_id" required value={memberId} onChange={(event) => { setMemberId(event.target.value); setSelected({}); setAmountReceived(""); setLoadedKey(""); setValidationError(""); setConcernStatusMonth(null); setConcernReason(""); setConcernFeedback(""); }}><option value="">Choisir un membre</option>{members.map((member) => <option value={member.id} key={member.id}>{member.member_number} · {member.first_name} {member.last_name} · {member.member_status === "archived" ? "Archivé" : "Actif"}</option>)}</select>{selectedMemberIsArchived && <p className="admin-form-note">Ce membre reste archivé. Seuls ses soldes d’échéances historiques échus peuvent être encaissés ; son compte et son statut ne seront pas modifiés.</p>}</div>
    <div className="admin-form-grid">{planId ? <div><input type="hidden" name="financial_year" value={year} /><p>Échéances du mandat entier</p></div> : <div><label htmlFor="payment-financial-year">Année financière</label><select id="payment-financial-year" name="financial_year" required disabled={!financialYears.length} value={financialYears.includes(Number(year)) ? year : ""} onChange={(event) => { setYear(event.target.value); setSelected({}); setAmountReceived(""); setLoadedKey(""); setValidationError(""); setConcernStatusMonth(null); setConcernReason(""); setConcernFeedback(""); }}><option value="" disabled>{financialYears.length ? "Choisir une année" : "Aucune année active"}</option>{financialYears.map((financialYear) => <option key={financialYear} value={financialYear}>{financialYear}</option>)}</select></div>}<div><label htmlFor="payment-date">Date du paiement</label><input id="payment-date" name="paid_on" type="date" required value={paidOn} onChange={(event) => setPaidOn(event.target.value)} /></div></div>
    <div className="admin-form-grid"><div><label htmlFor="payment-method">Mode de paiement</label><select id="payment-method" name="payment_method" required defaultValue="cash"><option value="cash">Espèces</option><option value="online">Online</option></select></div><div><label htmlFor="payment-amount">Montant total reçu (INR)</label><input id="payment-amount" name="amount_inr" type="number" min="1" max="1000000000000" step="1" required value={amountReceived} onChange={(event) => { setAmountReceived(event.target.value); setValidationError(""); }} placeholder="Ex. 1200" /></div></div>
    <fieldset className="contribution-month-picker"><legend>Mois concernés et répartition (INR)</legend>
      {loading && <p role="status">Chargement des soldes mensuels…</p>}
      {visibleLoadError && <p role="alert" className="form-error">{visibleLoadError}</p>}
      {!loading && !visibleLoadError && months.map((month) => {
        const checked = Boolean(month.due_id && Object.hasOwn(selected, month.due_id));
        const isNotConcerned = month.payment_status === "not_concerned";
        const isNotDue = selectedMemberIsArchived && month.payment_status === "not_due";
        const hasPayment = month.month_paid_inr > 0;
        const changingStatus = concernStatusMonth === month.month_number;
        return <div className="contribution-month-row" key={month.month_number}>
          <label><input type="checkbox" disabled={!month.due_id || isNotConcerned || isNotDue || month.month_remaining_inr <= 0} checked={checked} onChange={(event) => toggleMonth(month, event.target.checked)} /> <span>{monthNames[month.month_number - 1]}{month.period_start ? ` ${month.period_start.slice(0, 4)}` : ""}{isNotConcerned ? " · Non concerné" : isNotDue ? " · Pas encore échu" : statusLabels[month.payment_status] ? ` · ${statusLabels[month.payment_status]}` : ""}</span></label>
          <span>{isNotConcerned ? "Non concerné · 0 ₹ dû" : isNotDue ? "Échéance pas encore arrivée · non sélectionnable" : `Dû ${month.month_due_inr.toLocaleString("en-IN")} · payé ${month.month_paid_inr.toLocaleString("en-IN")} · reste ${month.month_remaining_inr.toLocaleString("en-IN")} ₹`}</span>
          <input aria-label={`Montant affecté à ${monthNames[month.month_number - 1]}`} type="number" min="1" max={month.month_remaining_inr} step="1" disabled={!checked || isNotConcerned || isNotDue} value={checked ? selected[month.due_id!] : ""} onChange={(event) => changeAllocation(month, event.target.value)} />
          {!selectedMemberIsArchived && month.due_id && (hasPayment || ["unpaid", "overdue"].includes(month.payment_status) || isNotConcerned) && <div className="contribution-exemption-control">
            {hasPayment ? <small>Un mois avec un paiement ne peut pas être marqué non concerné.</small> : <>
              <button type="button" className="text-link contribution-status-button" disabled={isConcernPending} onClick={() => { setConcernStatusMonth(changingStatus ? null : month.month_number); setConcernReason(""); setConcernFeedback(""); setConcernFeedbackError(false); }}>
                {isNotConcerned ? "Rétablir le mois" : "Marquer non concerné"}
              </button>
              {changingStatus && <div className="contribution-status-reason"><label htmlFor={`concern-reason-${month.month_number}`}>Motif de la décision</label><input id={`concern-reason-${month.month_number}`} type="text" maxLength={500} minLength={3} required value={concernReason} onChange={(event) => setConcernReason(event.target.value)} placeholder="Ex. Le membre a rejoint ADEIO en novembre." /><button type="button" className="admin-submit admin-submit-secondary" disabled={isConcernPending || concernReason.trim().length < 3} onClick={() => changeMonthConcernStatus(month)}>{isConcernPending ? "Enregistrement…" : "Confirmer"}</button></div>}
            </>}
          </div>}
        </div>;
      })}
      {!memberId && !loading && <p>Choisissez un membre pour afficher ses soldes mensuels.</p>}
      {memberId && !loading && !visibleLoadError && months.every((month) => !month.due_id) && <p>Aucune échéance INR n’a été générée pour cette année. Générez d’abord les mois depuis le plan de cotisation.</p>}
    </fieldset>
    {concernFeedback && <p role={concernFeedbackError ? "alert" : "status"} className={concernFeedbackError ? "form-error" : "form-success"}>{concernFeedback}</p>}
    <p className="contribution-allocation-total">Solde des périodes sélectionnées : <strong>{months.reduce((total, month) => total + (month.due_id && Object.hasOwn(selected, month.due_id) ? month.month_remaining_inr : 0), 0).toLocaleString("en-IN")} ₹</strong></p>
    <p className="contribution-allocation-total">Total réparti : <strong>{allocatedTotal.toLocaleString("en-IN")} ₹</strong></p>
    <div><label htmlFor="payment-note">Commentaire (facultatif)</label><textarea id="payment-note" name="note" maxLength={500} /></div>
    {validationError && <p role="alert" className="form-error">{validationError}</p>}
    <FinanceSubmitButton pendingLabel="Enregistrement…">Enregistrer le paiement</FinanceSubmitButton>
  </form>;
}
