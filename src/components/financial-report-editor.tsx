"use client";

import { useState } from "react";
import { Plus, Trash2 } from "lucide-react";
import { FinanceSubmitButton } from "@/components/finance-submit-button";
import { calculateFinancialReportData, financialReportClosingRows, financialReportRubricLabel, type FinancialReportCell, type FinancialReportData, type FinancialReportSection } from "@/lib/financial-report";

type ServerAction = (formData: FormData) => void | Promise<void>;
type Props = {
  reportId: string;
  title: string;
  periodStart: string;
  periodEnd: string;
  initialData: FinancialReportData;
  saveAction: ServerAction;
  publishAction: ServerAction;
  replacementAction?: ServerAction;
  error?: string;
};

const columns: { key: keyof FinancialReportCell; title: string }[] = [
  { key: "label", title: "Libellé" },
  { key: "quantity", title: "Qté" },
  { key: "unitPrice", title: "P.U" },
  { key: "amount", title: "Montant ₹" },
  { key: "percent", title: "%" },
];

function hasNegativeEntry(data: FinancialReportData) {
  return ([data.emplois, data.ressources] as const).some((side) =>
    side.sections.some((section) => section.rows.some((row) =>
      [row.quantity, row.unitPrice, row.amount].some((value) => value.trim().startsWith("-")),
    )),
  );
}

export function FinancialReportEditor(props: Props) {
  const [data, setData] = useState(() => calculateFinancialReportData(props.initialData));
  const updateCell = (side: "emplois" | "ressources", sectionIndex: number, rowIndex: number, key: keyof FinancialReportCell, value: string) => {
    setData((current) => {
      const next = structuredClone(current);
      next[side].sections[sectionIndex].rows[rowIndex][key] = value;
      return calculateFinancialReportData(next);
    });
  };
  const addRow = (side: "emplois" | "ressources", sectionIndex: number) => setData((current) => {
    const next = structuredClone(current);
    next[side].sections[sectionIndex].rows.push({ label: "", quantity: "", unitPrice: "", amount: "", percent: "" });
    return calculateFinancialReportData(next);
  });
  const removeRow = (side: "emplois" | "ressources", sectionIndex: number, rowIndex: number) => setData((current) => {
    const next = structuredClone(current);
    next[side].sections[sectionIndex].rows.splice(rowIndex, 1);
    return calculateFinancialReportData(next);
  });
  const hasNegativeValues = hasNegativeEntry(data);

  const renderCell = (side: "emplois" | "ressources", sectionIndex: number, rowIndex: number, cell: FinancialReportCell, calculated = false) => (
    <div className={`financial-report-input-row${!calculated && [cell.quantity, cell.unitPrice, cell.amount].some((value) => value.trim().startsWith("-")) ? " has-negative-value" : ""}`} key={`${side}-${sectionIndex}-${rowIndex}`}>
      {columns.map(({ key, title }) => <label className={key === "label" ? "financial-report-label-cell" : key === "percent" ? "financial-report-percent-cell" : ""} key={key}>
        <span>{title}</span>
        <input
          aria-label={`${key === "amount" ? "Montant en roupies indiennes" : title} — ${cell.label || "ligne"}`}
          title={key === "amount" ? "Montant en roupies indiennes (INR ₹)" : title}
          inputMode={key === "label" ? undefined : "decimal"}
          type={key === "label" || key === "percent" ? "text" : "number"}
          min={key === "label" ? undefined : 0}
          step={key === "label" ? undefined : "0.01"}
          readOnly={calculated || key === "percent"}
          value={cell[key]}
          onChange={(event) => {
            const value = event.target.value;
            if (key !== "label" && value.startsWith("-")) return;
            updateCell(side, sectionIndex, rowIndex, key, value);
          }}
          placeholder={key === "label" ? "Libellé libre" : "—"}
        />
      </label>)}
      {!calculated && <button type="button" className="financial-report-icon-button" onClick={() => removeRow(side, sectionIndex, rowIndex)} aria-label="Supprimer cette ligne" title="Supprimer cette ligne"><Trash2 size={16} /></button>}
    </div>
  );

  const renderSide = (side: "emplois" | "ressources", sections: FinancialReportSection[]) => <section className="financial-report-side financial-report-edit-side"><div className="financial-report-side-inner">
    <h2 className="financial-report-side-heading">{side === "emplois" ? "EMPLOIS" : "RESSOURCES"}</h2>
    <div className="financial-report-column-head" aria-hidden="true">{columns.map((column) => <span key={column.key}>{column.title}</span>)}<span /> </div>
    {sections.map((section, sectionIndex) => <fieldset className="financial-report-section" key={section.key}>
      <legend>{financialReportRubricLabel(side, sectionIndex, section.title)}</legend>
      {section.rows.map((row, rowIndex) => renderCell(side, sectionIndex, rowIndex, row))}
      <button type="button" className="button-secondary financial-report-add-row" onClick={() => addRow(side, sectionIndex)}><Plus size={15} /> Ajouter une ligne</button>
      <div className="financial-report-subtotal-label">Sous-total calculé automatiquement · pourcentage de la partie</div>
      {renderCell(side, sectionIndex, 0, section.subtotal, true)}
    </fieldset>)}
    <div className="financial-report-grand-total"><strong>Équilibre du bilan — calcul automatique</strong>{financialReportClosingRows(data[side]).map((cell, index) => renderCell(side, -1, index, cell, true))}</div>
  </div></section>;

  return <form action={props.replacementAction ?? props.saveAction} className="financial-report-editor">
    <input type="hidden" name="report_id" value={props.reportId} />
    <input type="hidden" name="title" value={props.title} />
    <input type="hidden" name="period_start" value={props.periodStart} />
    <input type="hidden" name="period_end" value={props.periodEnd} />
    <input type="hidden" name="report_data" value={JSON.stringify(data)} />
    {props.error && <p role="alert" className="form-error finance-alert">{props.error}</p>}
    <p className="financial-report-manual-note">Saisissez les montants de chaque ligne en INR. Les sous-totaux, totaux et pourcentages de chaque partie sont calculés automatiquement; les quantités et prix unitaires restent indicatifs. Les valeurs négatives sont refusées. ADEIO ne récupère aucune opération financière depuis les autres modules.</p>
    {props.replacementAction && <label className="financial-report-reason-field">Motif de correction (10 caractères minimum)<textarea name="reason" required minLength={10} maxLength={1000} /></label>}
    {hasNegativeValues && <p role="alert" className="form-error finance-alert">Les quantités, prix unitaires et montants doivent être positifs ou égaux à zéro. Corrigez les lignes en rouge avant l’enregistrement.</p>}
    <div className="financial-report-dual">{renderSide("emplois", data.emplois.sections)}{renderSide("ressources", data.ressources.sections)}</div>
    {props.replacementAction
      ? <div className="financial-report-editor-actions"><FinanceSubmitButton pendingLabel="Remplacement…" disabled={hasNegativeValues}>Publier la nouvelle version</FinanceSubmitButton></div>
      : <div className="financial-report-editor-actions"><FinanceSubmitButton pendingLabel="Enregistrement…" secondary disabled={hasNegativeValues}>Enregistrer le brouillon</FinanceSubmitButton><FinanceSubmitButton pendingLabel="Publication…" formAction={props.publishAction} disabled={hasNegativeValues}>Publier le rapport</FinanceSubmitButton></div>}
  </form>;
}
