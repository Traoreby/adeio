"use client";

import { useRef, useState, type FormEvent } from "react";
import { Ban, Pencil, Trash2, X } from "lucide-react";
import {
  cancelFinancialTransactionAction,
  correctFinancialTransactionAction,
  deleteFinancialTransactionAction,
} from "@/app/gestion-financiere/actions";

export type OperationCategoryOption = { id: string; name: string; direction: "income" | "expense" };
import type { OperationChainItem } from "@/lib/financial-transaction-chain";

type Props = {
  transactionId: string;
  date: string;
  direction: "income" | "expense";
  label: string;
  amount: number;
  currency: "INR";
  paymentMethod: string;
  categoryId: string | null;
  quantity: number | null;
  unitPrice: number | null;
  correctionOf: string | null;
  correctionKind: string | null;
  correctionAction: string | null;
  hasChildren: boolean;
  linkedToContributionPayment: boolean;
  categories: OperationCategoryOption[];
};

const methodOptions = [
  ["cash", "Espèces"], ["mobile_money", "Mobile money"], ["bank_transfer", "Virement"], ["other", "Autre"],
] as const;

export function FinancialTransactionActions(props: Props) {
  const dialogRef = useRef<HTMLDialogElement>(null);
  const [action, setAction] = useState<"cancel" | "correct" | "delete" | null>(null);
  const [chain, setChain] = useState<OperationChainItem[]>([]);
  const [chainError, setChainError] = useState(false);
  const request = useRef(0);
  const chainReady = chain.length <= 500 && chain.some(entry => entry.id === props.transactionId);
  const [reason, setReason] = useState("");
  const [date, setDate] = useState(props.date);
  const [categoryId, setCategoryId] = useState(props.categoryId ?? "");
  const [label, setLabel] = useState(props.label);
  const [quantity, setQuantity] = useState(props.quantity?.toString() ?? "");
  const [unitPrice, setUnitPrice] = useState(props.unitPrice?.toString() ?? "");
  const [amount, setAmount] = useState(String(props.amount));
  const [paymentMethod, setPaymentMethod] = useState(props.paymentMethod);

  const canCancelOrCorrect = !props.linkedToContributionPayment && !props.hasChildren && props.correctionKind !== "reversal";
  const canDeleteChain = !props.linkedToContributionPayment && !props.correctionOf;

  function open(actionName: "cancel" | "correct" | "delete") {
    const currentRequest = ++request.current;
    setAction(actionName);
    setChain([]);
    setChainError(false);
    if (actionName === "delete") {
      void fetch(`/api/finances/operation-chain/${props.transactionId}`)
        .then(async response => {
          if (!response.ok) throw new Error("Aperçu indisponible");
          return await response.json() as OperationChainItem[];
        })
        .then(entries => { if (request.current === currentRequest) setChain(entries); })
        .catch(() => { if (request.current === currentRequest) setChainError(true); });
    }
    setReason("");
    setDate(props.date);
    setCategoryId(props.categoryId ?? "");
    setLabel(props.label);
    setQuantity(props.quantity?.toString() ?? "");
    setUnitPrice(props.unitPrice?.toString() ?? "");
    setAmount(String(props.amount));
    setPaymentMethod(props.paymentMethod);
    dialogRef.current?.showModal();
  }

  function confirmSubmit(event: FormEvent<HTMLFormElement>) {
    if ((action === "delete" && !chainReady) || !window.confirm("Cette action sera enregistrée dans le journal d’audit avec son motif. Confirmer ?")) event.preventDefault();
  }

  const serverAction = action === "cancel" ? cancelFinancialTransactionAction
    : action === "correct" ? correctFinancialTransactionAction
      : deleteFinancialTransactionAction;

  return <div className="financial-transaction-action-wrap">
    {!props.linkedToContributionPayment && canCancelOrCorrect && <>
      <button type="button" className="button-secondary financial-transaction-action-button" onClick={() => open("correct")}><Pencil size={15} /> Corriger</button>
      <button type="button" className="button-secondary financial-transaction-action-button" onClick={() => open("cancel")}><Ban size={15} /> Annuler</button>
    </>}
    {canDeleteChain && <button type="button" className="button-danger financial-transaction-action-button" onClick={() => open("delete")}><Trash2 size={15} /> Supprimer</button>}
    {props.linkedToContributionPayment && <small className="financial-transaction-action-note">Paiement de cotisation : corrigez-le depuis Cotisations.</small>}
    {!props.linkedToContributionPayment && props.correctionOf && props.correctionKind === "reversal" && <small className="financial-transaction-action-note">Écriture rectificative : elle ne peut pas être traitée isolément.</small>}
    {!props.linkedToContributionPayment && props.hasChildren && <small className="financial-transaction-action-note">Une écriture liée existe. Corrigez la dernière opération recréée.</small>}
    {!props.linkedToContributionPayment && props.correctionOf && props.correctionKind !== "reversal" && <small className="financial-transaction-action-note">La suppression de cette écriture se fait depuis l’opération d’origine.</small>}

    <dialog className="financial-transaction-dialog" ref={dialogRef} onClose={() => setAction(null)}>
      <div className="financial-transaction-dialog-heading"><h2>{action === "cancel" ? "Annuler l’opération" : action === "correct" ? "Corriger l’opération" : "Supprimer l’opération et sa chaîne"}</h2>
        <button type="button" className="financial-transaction-close" aria-label="Fermer" onClick={() => dialogRef.current?.close()}><X size={18} /></button></div>
      <p className="financial-transaction-dialog-consequence">
        {action === "cancel" && "Une écriture de sens opposé sera créée et liée à cette opération. Les soldes seront recalculés par compensation."}
        {action === "correct" && "L’écriture d’origine sera compensée, puis une nouvelle opération la remplacera. Le montant reste saisi manuellement; les soldes seront recalculés."}
        {action === "delete" && "L’opération et toutes ses écritures liées seront supprimées en base. Les justificatifs Storage deviendront orphelins et seront traités par le nettoyage existant."}
      </p>
      {action === "delete" && <div className="financial-transaction-chain-preview"><strong>Aperçu des écritures liées qui seront supprimées</strong>
        {!chainReady && <p role="status">{chainError || chain.length ? "Aperçu indisponible. Fermez puis réessayez." : "Chargement des écritures…"}</p>}
        <ul>{chain.map((entry) => <li key={`${entry.root_id ?? "chain"}-${entry.id}`} style={{ marginInlineStart: `${Math.min(entry.depth, 5) * 14}px` }}>
          {entry.occurred_on} · {entry.direction === "income" ? "Recette" : "Dépense"} · {entry.label} · ₹{Number(entry.amount_inr ?? 0).toLocaleString("en-IN")}
        </li>)}</ul>
      </div>}
      <form action={serverAction} onSubmit={confirmSubmit} className="financial-transaction-dialog-form">
        <input type="hidden" name="transaction_id" value={props.transactionId} />
        {action === "delete" && <input type="hidden" name="expected_transaction_ids" value={JSON.stringify(chain.map((entry) => entry.id))} />}
        {action === "correct" && <>
          <label>Date<input name="occurred_on" type="date" required value={date} onChange={(event) => setDate(event.target.value)} /></label>
          <label>Catégorie<select name="category_id" required value={categoryId} onChange={(event) => setCategoryId(event.target.value)}>
            <option value="" disabled>Choisir une catégorie</option>{props.categories.filter((category) => category.direction === props.direction).map((category) => <option key={category.id} value={category.id}>{category.name}</option>)}
          </select></label>
          <label>Libellé<input name="label" required minLength={3} maxLength={180} value={label} onChange={(event) => setLabel(event.target.value)} /></label>
          <div className="financial-transaction-dialog-grid"><label>Quantité<input name="quantity" type="number" min="0.01" step="0.01" value={quantity} onChange={(event) => setQuantity(event.target.value)} /></label>
            <label>Prix unitaire<input name="unit_price" type="number" min="0" step="0.01" value={unitPrice} onChange={(event) => setUnitPrice(event.target.value)} /></label></div>
          <div className="financial-transaction-dialog-grid"><label>Montant (INR ₹)<input name="amount" type="number" required min="1" step="1" value={amount} onChange={(event) => setAmount(event.target.value)} /></label>
            <label>Moyen de paiement<select name="payment_method" required value={paymentMethod} onChange={(event) => setPaymentMethod(event.target.value)}>{methodOptions.map(([value, title]) => <option key={value} value={value}>{title}</option>)}</select></label></div>
          <small>Le montant est enregistré tel que saisi; il n’est pas remplacé par quantité × prix unitaire.</small>
        </>}
        <label>Motif (10 caractères minimum)<textarea name="reason" required minLength={10} maxLength={1000} value={reason} onChange={(event) => setReason(event.target.value)} /></label>
        <div className="financial-transaction-dialog-actions">
          <button type="button" className="button-secondary financial-transaction-action-button" onClick={() => dialogRef.current?.close()}>Retour</button>
          <button type="submit" className={action === "delete" ? "button-danger financial-transaction-action-button" : "button-primary financial-transaction-action-button"} disabled={reason.trim().length < 10 || (action === "delete" && !chainReady)}>
            {action === "cancel" ? "Créer l’écriture opposée" : action === "correct" ? "Publier l’opération corrigée" : "Supprimer toute la chaîne"}
          </button>
        </div>
      </form>
    </dialog>
  </div>;
}
