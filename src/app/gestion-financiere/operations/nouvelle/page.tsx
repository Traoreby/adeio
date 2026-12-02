import Link from "next/link";
import { redirect } from "next/navigation";
import { ArrowLeft, FilePlus2 } from "lucide-react";
import { getSignedInUser } from "@/lib/auth";
import { createFinancialTransactionAction } from "@/app/gestion-financiere/actions";
import { FinanceSubmitButton } from "@/components/finance-submit-button";
import { FinancialAttachmentInput } from "@/components/financial-attachment-input";

type Props = { searchParams: Promise<{ erreur?: string }> };

export default async function NewFinancialTransactionPage({ searchParams }: Props) {
  const [{ supabase, roles }, params] = await Promise.all([getSignedInUser(), searchParams]);
  if (!supabase) return null;
  if (!roles.some((role) => role === "treasurer" || role === "super_admin")) redirect("/gestion-financiere?erreur=acces-refuse");
  const [{ data: categories }, { data: receiptSetting }] = await Promise.all([
    supabase.from("transaction_categories").select("id,name,direction").eq("is_active", true).order("direction").order("name"),
    supabase.from("settings").select("value").eq("key", "financial_receipt_required_threshold_inr").maybeSingle(),
  ]);
  const thresholdValue = receiptSetting?.value && typeof receiptSetting.value === "object" ? receiptSetting.value.thresholdInr : null;
  const receiptThreshold = typeof thresholdValue === "number" && thresholdValue > 0 ? thresholdValue : null;
  const errors: Record<string, string> = {
    "formulaire-invalide": "Vérifiez la date, le libellé, le montant et le moyen de paiement.",
    "categorie-invalide": "La catégorie choisie ne correspond pas à la nature de l’opération.",
    "justificatif-invalide": "Joignez un PDF de 2 Mo maximum ou une image JPG/WebP compressée de 1 Mo maximum.",
    "justificatif-obligatoire": "Le montant dépasse le seuil configuré : joignez un justificatif pour continuer.",
    "enregistrement-impossible": "L’opération n’a pas pu être enregistrée.",
    "justificatif-impossible": "Le justificatif n’a pas pu être enregistré ; l’écriture provisoire a été annulée.",
    "publication-impossible": "La publication a échoué ; l’écriture provisoire a été annulée.",
  };
  return <>
    <div className="admin-page-heading"><div><div className="eyebrow eyebrow-green">NOUVELLE ÉCRITURE</div><h1>Saisir une opération</h1><p>Une opération est publiée dès validation et devient immuable.</p></div><Link href="/gestion-financiere/operations" className="text-link"><ArrowLeft size={15} /> Historique</Link></div>
    {params.erreur && errors[params.erreur] && <div role="alert" className="form-error finance-alert">{errors[params.erreur]}</div>}
    <div className="admin-card"><h2><FilePlus2 size={16} /> Détails de l’opération</h2><form action={createFinancialTransactionAction} className="admin-form finance-form">
      <div className="admin-form-grid"><div><label htmlFor="occurred_on">Date de l’opération</label><input id="occurred_on" name="occurred_on" type="date" required defaultValue={new Date().toISOString().slice(0, 10)} /></div><div><label htmlFor="direction">Nature</label><select id="direction" name="direction" required defaultValue="income"><option value="income">Recette</option><option value="expense">Dépense</option></select></div></div>
      <div><label htmlFor="category_id">Catégorie</label><select id="category_id" name="category_id" required defaultValue=""><option value="" disabled>Choisir une catégorie</option><optgroup label="Recettes">{categories?.filter((category) => category.direction === "income").map((category) => <option key={category.id} value={category.id}>{category.name}</option>)}</optgroup><optgroup label="Dépenses">{categories?.filter((category) => category.direction === "expense").map((category) => <option key={category.id} value={category.id}>{category.name}</option>)}</optgroup></select><small>Choisissez une catégorie du même type que l’opération.</small></div>
      <div><label htmlFor="label">Libellé</label><input id="label" name="label" required minLength={3} maxLength={180} placeholder="Ex. Frais de location de salle" /></div>
      <div className="admin-form-grid"><div><label htmlFor="quantity">Quantité (facultatif)</label><input id="quantity" name="quantity" type="number" min="0.01" step="0.01" inputMode="decimal" placeholder="Ex. 2" /></div><div><label htmlFor="unit_price">Prix unitaire (INR ₹, facultatif)</label><input id="unit_price" name="unit_price" type="number" min="0" step="0.01" inputMode="decimal" placeholder="Ex. 500" /></div></div>
      <div className="admin-form-grid"><div><label htmlFor="amount_inr">Montant saisi (INR ₹)</label><input id="amount_inr" name="amount_inr" type="number" min="1" max="1000000000000" step="1" required inputMode="numeric" placeholder="Ex. 5000" /><small>Le montant reste saisi manuellement, indépendamment de la quantité et du prix unitaire.</small></div><div><label htmlFor="payment_method">Moyen de paiement</label><select id="payment_method" name="payment_method" required defaultValue="cash"><option value="cash">Espèces</option><option value="mobile_money">Mobile money</option><option value="bank_transfer">Virement</option><option value="other">Autre</option></select></div></div>
      <div><label htmlFor="attachment">Justificatif</label><FinancialAttachmentInput requiredAboveInr={receiptThreshold} /></div>
      <div className="admin-banner">Après validation, l’écriture est publiée. Toute correction ou annulation passe par les actions tracées du journal comptable.</div>
      <FinanceSubmitButton pendingLabel="Publication…">Publier l’opération</FinanceSubmitButton>
    </form></div>
  </>;
}
