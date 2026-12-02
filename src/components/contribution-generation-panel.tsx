"use client";

import { useRef, useState } from "react";
import { generateContributionDuesAction, previewContributionDuesAction } from "@/app/gestion-financiere/actions";
import { FinanceSubmitButton } from "@/components/finance-submit-button";
import { formatInr } from "@/lib/finance";

type Preview = {
  plan_name: string;
  first_period_start: string;
  members_to_charge: number;
  dues_to_create: number;
  total_due_inr: number;
  members_with_pre_membership_periods: number;
  members_missing_membership_start: number;
  before_service_date: boolean;
};

type PeriodOption = { value: string; label: string };

type Props = {
  planId: string;
  financialYear: number;
  initialFirstPeriod: string;
  periods: PeriodOption[];
  initialPreview: Preview | null;
  historicalFirstPeriod: string | null;
};

export function ContributionGenerationPanel({ planId, financialYear, initialFirstPeriod, periods, initialPreview, historicalFirstPeriod }: Props) {
  const [firstPeriod, setFirstPeriod] = useState(initialFirstPeriod);
  const [preview, setPreview] = useState(initialPreview);
  const [previewError, setPreviewError] = useState("");
  const [loading, setLoading] = useState(false);
  const [confirmed, setConfirmed] = useState(false);
  const previewRequest = useRef(0);
  const warnings = Boolean(preview && (preview.before_service_date
    || preview.members_with_pre_membership_periods > 0
    || preview.members_missing_membership_start > 0));

  async function refreshPreview(value: string) {
    const requestId = ++previewRequest.current;
    setFirstPeriod(value);
    setPreview(null);
    setPreviewError("");
    setConfirmed(false);
    setLoading(true);
    const result = await previewContributionDuesAction(planId, value);
    if (requestId !== previewRequest.current) return;
    setPreview(result.preview as Preview | null);
    setPreviewError(result.error ?? "");
    setLoading(false);
  }

  return <section className="contribution-generation-panel">
    {historicalFirstPeriod ? <p><strong>Première période historique (verrouillée) :</strong>{" "}
      {new Intl.DateTimeFormat("fr-FR", { dateStyle: "long", timeZone: "UTC" }).format(new Date(`${historicalFirstPeriod}T00:00:00Z`))}.
      {" "}La génération complète les échéances manquantes sur le mandat sans déplacer cette date.
    </p> : <label>Première échéance à suivre<select value={firstPeriod} onChange={(event) => void refreshPreview(event.target.value)}>
      {periods.map((period) => <option key={period.value} value={period.value}>{period.label}</option>)}
    </select></label>}

    <div className="contribution-generation-summary" aria-live="polite">
      <h4>Récapitulatif avant génération</h4>
      {loading ? <p>Calcul de l’aperçu…</p> : previewError ? <p role="alert" className="form-error">{previewError}</p> : preview ? <>
        <p><strong>Plan :</strong> {preview.plan_name}</p>
        <p><strong>Première période :</strong> {new Intl.DateTimeFormat("fr-FR", { month: "long", year: "numeric", timeZone: "UTC" }).format(new Date(`${preview.first_period_start}T00:00:00Z`))}</p>
        <p><strong>Membres concernés :</strong> {preview.members_to_charge}</p>
        <p><strong>Échéances à créer :</strong> {preview.dues_to_create}</p>
        <p><strong>Total dû à créer :</strong> {formatInr(preview.total_due_inr)}</p>
        {warnings && <div className="contribution-generation-warning" role="alert">
          <strong>Vérifiez les périodes avant de continuer.</strong>
          {preview.before_service_date && <p>La première période précède aujourd’hui. La date réelle de mise en service du site n’est pas configurée ; confirmez que cette période doit être suivie.</p>}
          {preview.members_with_pre_membership_periods > 0 && <p>{preview.members_with_pre_membership_periods} membre(s) ont une adhésion qui commence après le mois sélectionné. Leurs échéances antérieures seront exclues.</p>}
          {preview.members_missing_membership_start > 0 && <p>{preview.members_missing_membership_start} membre(s) n’ont pas de date exacte de période d’adhésion. Aucune échéance ne sera créée pour eux tant que cette date manque.</p>}
        </div>}
      </> : <p>L’aperçu n’est pas disponible.</p>}
    </div>

    {warnings && preview && <label className="contribution-generation-confirm"><input type="checkbox" checked={confirmed} onChange={(event) => setConfirmed(event.target.checked)} />
      Je confirme la première période et les avertissements affichés.
    </label>}
    <form action={generateContributionDuesAction}>
      <input type="hidden" name="plan_id" value={planId} />
      <input type="hidden" name="financial_year" value={financialYear} />
      <input type="hidden" name="first_period_start" value={firstPeriod} />
      {confirmed && <input type="hidden" name="confirm_warnings" value="on" />}
      <FinanceSubmitButton pendingLabel="Génération…" disabled={loading || !preview || preview.dues_to_create <= 0 || (warnings && !confirmed)}>
        Générer les échéances affichées
      </FinanceSubmitButton>
    </form>
    {!previewError && preview?.dues_to_create === 0 && <p className="admin-form-note">Aucune nouvelle échéance à créer pour cette période. La génération ne créera pas de doublon.</p>}
  </section>;
}
