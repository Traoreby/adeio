"use client";

import { useRef } from "react";
import { correctContributionPaymentAction, deleteContributionPaymentAction } from "@/app/gestion-financiere/actions";

type Props = {
  paymentId: string;
  memberId: string;
  year: number;
  reference: string;
  paidOn: string;
  amountInr: number;
  method: "cash" | "online";
  note: string | null;
};

export function ContributionPaymentCorrection({ paymentId, memberId, year, reference, paidOn, amountInr, method, note }: Props) {
  const correctDialog = useRef<HTMLDialogElement>(null);
  const deleteDialog = useRef<HTMLDialogElement>(null);

  return <div className="contribution-payment-correction-actions">
    <button className="button-secondary correction-action-button" type="button" onClick={() => correctDialog.current?.showModal()}>Corriger</button>
    <button className="text-action danger-action correction-action-button" type="button" onClick={() => deleteDialog.current?.showModal()}>Supprimer</button>

    <dialog className="contribution-payment-correction-dialog" ref={correctDialog} aria-labelledby={`correct-payment-title-${paymentId}`}>
      <form action={correctContributionPaymentAction} className="admin-form">
        <input type="hidden" name="payment_id" value={paymentId} />
        <input type="hidden" name="member_id" value={memberId} />
        <input type="hidden" name="financial_year" value={year} />
        <h2 id={`correct-payment-title-${paymentId}`}>Corriger le paiement</h2>
        <p>Le système annulera l’écriture actuelle par une écriture comptable liée, puis enregistrera le paiement corrigé. Les allocations seront refaites sur les échéances échues les plus anciennes ; les soldes et arriérés seront recalculés.</p>
        <label>Date réelle du paiement<input name="paid_on" type="date" defaultValue={paidOn} required /></label>
        <label>Montant reçu (INR ₹)<input name="amount_inr" type="number" min="1" max="1000000000000" step="1" defaultValue={amountInr} required /></label>
        <label>Mode<select name="payment_method" defaultValue={method}><option value="cash">Espèces</option><option value="online">Online</option></select></label>
        <label>Commentaire<input name="note" maxLength={500} defaultValue={note ?? ""} /></label>
        <label>Motif de la correction (10 caractères minimum)<textarea name="reason" minLength={10} maxLength={1000} required /></label>
        <div className="contribution-payment-dialog-actions">
          <button className="button-secondary correction-action-button" type="button" onClick={() => correctDialog.current?.close()}>Retour</button>
          <button className="admin-submit correction-action-button" type="submit">Confirmer la correction</button>
        </div>
      </form>
    </dialog>

    <dialog className="contribution-payment-correction-dialog" ref={deleteDialog} aria-labelledby={`delete-payment-title-${paymentId}`}>
      <form action={deleteContributionPaymentAction} className="admin-form">
        <input type="hidden" name="payment_id" value={paymentId} />
        <input type="hidden" name="member_id" value={memberId} />
        <input type="hidden" name="financial_year" value={year} />
        <h2 id={`delete-payment-title-${paymentId}`}>Supprimer le paiement</h2>
        <p>Cette action retirera le paiement et ses allocations, puis créera une écriture de contrepassation liée à l’encaissement d’origine. Les échéances et arriérés seront recalculés. Le journal conservera l’instantané du paiement et le motif.</p>
        <p><strong>Référence : {reference} · ₹{amountInr.toLocaleString("en-IN")}</strong></p>
        <label>Motif de la suppression (10 caractères minimum)<textarea name="reason" minLength={10} maxLength={1000} required /></label>
        <div className="contribution-payment-dialog-actions">
          <button className="button-secondary correction-action-button" type="button" onClick={() => deleteDialog.current?.close()}>Retour</button>
          <button className="admin-submit danger-submit correction-action-button" type="submit">Confirmer la suppression</button>
        </div>
      </form>
    </dialog>
  </div>;
}
