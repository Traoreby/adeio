"use client";

import { type FormEvent } from "react";
import {
  attachUnstartedContributionPlanToTermAction,
  deleteUnstartedContributionPlanAction,
  updateUnstartedContributionPlanStartAction,
} from "@/app/gestion-financiere/actions";
import { FinanceSubmitButton } from "@/components/finance-submit-button";

export type ContributionPlanTermOption = {
  id: string;
  title: string;
  starts_on: string;
  ends_on: string;
};

type Props = {
  planId: string;
  startsOn: string;
  endsOn: string | null;
  canEditStart: boolean;
  canDelete: boolean;
  hasDues: boolean;
  hasPayments: boolean;
  hasAllocations: boolean;
  attachableTerms: ContributionPlanTermOption[];
};

const dateLabel = (date: string) => new Intl.DateTimeFormat("fr-FR", {
  dateStyle: "long",
  timeZone: "UTC",
}).format(new Date(`${date}T00:00:00Z`));

export function ContributionPlanControls({
  planId,
  startsOn,
  endsOn,
  canEditStart,
  canDelete,
  hasDues,
  hasPayments,
  hasAllocations,
  attachableTerms,
}: Props) {
  function confirmStartChange(event: FormEvent<HTMLFormElement>) {
    const form = event.currentTarget;
    const nextStart = new FormData(form).get("starts_on");
    if (typeof nextStart !== "string" || !window.confirm(`Confirmer le changement de la date de début au ${dateLabel(nextStart)} ? Aucune échéance, aucun paiement et aucune allocation ne sera modifié.`)) {
      event.preventDefault();
    }
  }

  function confirmPlanDelete(event: FormEvent<HTMLFormElement>) {
    if (!window.confirm("Confirmer la suppression définitive de ce plan sans échéance, paiement ni allocation ? Ses lignes tarifaires associées seront également supprimées et consignées dans le journal d’audit.")) {
      event.preventDefault();
    }
  }

  function confirmTermLink(event: FormEvent<HTMLFormElement>) {
    if (!window.confirm("Rattacher ce plan au mandat choisi ? Le nom, les dates et les anciennes écritures du plan ne seront pas réécrits.")) {
      event.preventDefault();
    }
  }

  return <section className="contribution-plan-controls" aria-label="Gestion du plan">
    {canEditStart ? <form action={updateUnstartedContributionPlanStartAction} onSubmit={confirmStartChange} className="contribution-plan-control-form">
      <input type="hidden" name="plan_id" value={planId} />
      <label>Date de début du plan<input name="starts_on" type="date" defaultValue={startsOn} max={endsOn ?? undefined} required /></label>
      <FinanceSubmitButton pendingLabel="Modification…">Modifier la date de début</FinanceSubmitButton>
    </form> : <p className="admin-form-note">La date de début est verrouillée dès qu’un mandat, une échéance ou un historique tarifaire existe.</p>}

    {attachableTerms.length > 0 && <form action={attachUnstartedContributionPlanToTermAction} onSubmit={confirmTermLink} className="contribution-plan-control-form">
      <input type="hidden" name="plan_id" value={planId} />
      <label>Rattacher à un mandat<select name="term_id" defaultValue="" required>
        <option value="" disabled>Choisir un mandat aux mêmes dates</option>
        {attachableTerms.map((term) => <option key={term.id} value={term.id}>{term.title} · {dateLabel(term.starts_on)} – {dateLabel(term.ends_on)}</option>)}
      </select></label>
      <FinanceSubmitButton pendingLabel="Rattachement…">Rattacher le plan</FinanceSubmitButton>
    </form>}

    <p className="contribution-plan-financial-state">Échéances : {hasDues ? "présentes" : "aucune"} · Paiements liés : {hasPayments ? "présents" : "aucun"} · Allocations : {hasAllocations ? "présentes" : "aucune"}</p>
    {canDelete ? <form action={deleteUnstartedContributionPlanAction} onSubmit={confirmPlanDelete}>
      <input type="hidden" name="plan_id" value={planId} />
      <FinanceSubmitButton pendingLabel="Suppression…">Supprimer ce plan</FinanceSubmitButton>
    </form> : <p className="admin-form-note">Suppression verrouillée dès qu’une échéance, un paiement, une allocation ou un historique tarifaire existe.</p>}
    <p className="admin-form-note">Le montant mensuel ne se modifie pas directement. Une évolution suit le circuit de demande tarifaire et d’approbation du Super Admin.</p>
  </section>;
}
