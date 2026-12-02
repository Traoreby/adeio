import Link from "next/link";
import { redirect } from "next/navigation";
import { ArrowDownRight, ArrowUpRight, Download, Plus, ReceiptText } from "lucide-react";
import { getSignedInUser } from "@/lib/auth";
import { financeDirectionLabel, financeMethodLabel, formatFinancialDate, formatInr } from "@/lib/finance";
import { PaginationLinks } from "@/components/pagination-links";
import { FinancialTransactionActions, type OperationCategoryOption } from "@/components/financial-transaction-actions";

import { parseOperationChains, type OperationChainItem } from "@/lib/financial-transaction-chain";

type Props = { searchParams: Promise<{ page?: string; type?: string; de?: string; a?: string; statut?: string; erreur?: string; detail?: string }> };
const FINANCE_ROLES = ["treasurer", "auditor", "super_admin"] as const;

export default async function FinanceOperationsPage({ searchParams }: Props) {
  const [{ supabase, user, roles }, params] = await Promise.all([getSignedInUser(), searchParams]);
  if (!supabase || !user) return null;
  if (!roles.some((role) => FINANCE_ROLES.includes(role as (typeof FINANCE_ROLES)[number]))) redirect("/gestion-financiere?erreur=acces-refuse");
  const canCreate = roles.some((role) => role === "treasurer" || role === "super_admin");
  const page = Math.max(1, Math.min(10000, Number.parseInt(params.page ?? "1", 10) || 1));
  const type = params.type === "income" || params.type === "expense" ? params.type : "";
  const from = /^\d{4}-\d{2}-\d{2}$/.test(params.de ?? "") ? params.de! : "";
  const to = /^\d{4}-\d{2}-\d{2}$/.test(params.a ?? "") ? params.a! : "";
  const pageSize = 30;
  let query = supabase.from("financial_transactions").select("id,occurred_on,direction,label,amount_inr,payment_method,correction_of,correction_kind,correction_action,corrected_at,corrected_by,correction_reason,created_by,category_id,quantity,unit_price,transaction_categories(name),financial_attachments(storage_path,file_name)", { count: "exact" }).eq("currency_code", "INR").eq("is_published", true).order("occurred_on", { ascending: false }).order("id", { ascending: false }).range((page - 1) * pageSize, (page - 1) * pageSize + pageSize);
  if (type) query = query.eq("direction", type);
  if (from) query = query.gte("occurred_on", from);
  if (to) query = query.lte("occurred_on", to);
  const [{ data: rows }, { data: categories }] = await Promise.all([
    query,
    supabase.from("transaction_categories").select("id,name,direction").eq("is_active", true).order("name"),
  ]);
  const pageRows = (rows ?? []).slice(0, pageSize);
  const ids = pageRows.map((row) => row.id);
  const [chainsResult, paymentLinksResult, childrenResult] = await Promise.all([
    ids.length ? supabase.rpc("get_financial_transaction_correction_chains", { p_transaction_ids: ids }) : Promise.resolve({ data: [], error: null }),
    ids.length ? supabase.from("contribution_payments").select("financial_transaction_id").in("financial_transaction_id", ids) : Promise.resolve({ data: [], error: null }),
    ids.length ? supabase.from("financial_transactions").select("id,correction_of").in("correction_of", ids) : Promise.resolve({ data: [], error: null }),
  ]);
  let chainData: OperationChainItem[] = [];
  try {
    if (chainsResult.error) throw chainsResult.error;
    chainData = parseOperationChains(chainsResult.data ?? []);
  } catch (error) {
    console.error("financial-transaction-chain: aperçu indisponible", error);
  }
  const chainById = new Map<string, OperationChainItem[]>();
  for (const item of chainData) chainById.set(item.root_id, [...(chainById.get(item.root_id) ?? []), item]);
  const paymentLinked = new Set((paymentLinksResult.data ?? []).map((item) => item.financial_transaction_id));
  const hasChildren = new Set((childrenResult.data ?? []).map((item) => item.correction_of));
  const correctionById = new Map(chainData.map((item) => [item.id, item]));
  const attachmentByTransaction = new Map(pageRows.flatMap((row) => {
    const attachment = row.financial_attachments?.[0];
    return attachment ? [[row.id, attachment] as const] : [];
  }));
  const attachmentPaths = [...attachmentByTransaction.values()].map((attachment) => attachment.storage_path);
  const { data: signedAttachments } = attachmentPaths.length
    ? await supabase.storage.from("financial-attachments").createSignedUrls(attachmentPaths, 600)
    : { data: [] };
  const signedUrlByPath = new Map((signedAttachments ?? []).map((attachment) => [attachment.path, attachment.signedUrl]));
  const alertText: Record<string, string> = {
    "operation-annulee": "L’écriture opposée a été créée et la trace est enregistrée.",
    "operation-publiee": "Opération publiée.",
    "operation-corrigee": "L’opération a été compensée puis recréée avec les nouvelles valeurs.",
    "operation-supprimee": "La chaîne d’écritures a été supprimée. Les fichiers Storage orphelins restent au nettoyage existant.",
    "operation-motif-invalide": "Le motif est obligatoire et doit contenir au moins 10 caractères.",
    "operation-apercu-invalide": "L’aperçu est manquant ou invalide. Rechargez la page avant de supprimer.",
    "operation-apercu-perime": "La chaîne a changé depuis l’aperçu. Rien n’a été supprimé; rechargez la page pour vérifier les écritures actuelles.",
    "operation-bilan-publie": params.detail ?? "Cette opération appartient à la période d’un bilan publié. Retirez ou remplacez ce bilan, puis réessayez.",
    "operation-paiement": "Cette opération est liée à une cotisation. Corrigez ou supprimez le paiement depuis Cotisations.",
    "operation-deja-corrigee": "Cette opération possède déjà une écriture rectificative. Corrigez l’écriture recréée.",
    "operation-chaine-liee": "Une écriture rectificative ne peut pas être supprimée seule. Utilisez l’opération d’origine.",
    "operation-acces-refuse": "Votre rôle ne permet pas cette action.",
    "operation-etat-incompatible": "Cette opération ne peut pas être traitée dans son état actuel.",
    "operation-valeurs-invalides": "Vérifiez les valeurs de l’opération et le motif.",
    "operation-correction-impossible": "La correction n’a pas pu être enregistrée. Consultez le journal technique.",
  };
  const alert = params.statut ? alertText[params.statut] : params.erreur ? alertText[params.erreur] : undefined;

  return <>
    <div className="admin-page-heading"><div><div className="eyebrow eyebrow-green">JOURNAL COMPTABLE</div><h1>Opérations financières</h1><p>Consultez les écritures et tracez chaque correction avec son motif.</p></div>{canCreate && <Link href="/gestion-financiere/operations/nouvelle" className="admin-submit"><Plus size={18} /> Saisir une opération</Link>}</div>
    {alert && <div role={params.statut ? "status" : "alert"} className={params.statut ? "form-success finance-alert" : "form-error finance-alert"}>{alert}</div>}
    <div className="admin-card"><div className="admin-card-heading"><div><h2><ReceiptText size={16} /> Filtrer l’historique</h2><p>Page {page} · {pageRows.length} opération(s) affichée(s), pagination côté serveur.</p></div><div className="finance-export-links"><a href={`/api/finances/export?format=csv&type=${type}&de=${from}&a=${to}`} className="text-link"><Download size={14} /> CSV Excel</a><a href={`/api/finances/export?format=pdf&type=${type}&de=${from}&a=${to}`} className="text-link"><Download size={14} /> PDF</a></div></div>
      <form className="admin-filter-form finance-filter-form"><label>Nature<select name="type" defaultValue={type}><option value="">Toutes</option><option value="income">Recettes</option><option value="expense">Dépenses</option></select></label><label>Du<input type="date" name="de" defaultValue={from} /></label><label>Au<input type="date" name="a" defaultValue={to} /></label><button className="admin-submit" type="submit">Filtrer</button><Link href="/gestion-financiere/operations" className="text-link">Effacer</Link></form>
      <div className="member-table-scroll"><table className="member-table finance-operations-table"><thead><tr><th>Date</th><th>Nature</th><th>Libellé</th><th>Catégorie</th><th>Moyen</th><th>Écriture liée</th><th>Justificatif</th><th>Montant</th><th>Actions</th></tr></thead><tbody>{pageRows.map((item) => {
        const attachment = attachmentByTransaction.get(item.id);
        const chain = chainById.get(item.id) ?? [];
        const amount = Number(item.amount_inr ?? 0);
        const category = item.transaction_categories?.[0]?.name;
        return <tr key={item.id} className={item.correction_of ? "finance-correction-child" : undefined}>
          <td>{formatFinancialDate(item.occurred_on)}</td>
          <td className="finance-operation-cell"><span className={`status-chip finance-operation-nature ${item.direction === "expense" ? "draft" : ""}`}>{item.direction === "income" ? <ArrowUpRight size={12} /> : <ArrowDownRight size={12} />}{financeDirectionLabel(item.direction)}</span>
            {item.correction_action === "cancelled" && <span className="financial-correction-badge">Annulée</span>}
            {item.correction_action === "corrected" && <span className="financial-correction-badge">Corrigée</span>}
            {item.correction_kind === "reversal" && <span className="financial-correction-badge">Rectificative</span>}
            {item.correction_kind === "replacement" && <span className="financial-correction-badge">Remplacement</span>}
          </td>
          <td><strong>{item.label}</strong>{item.corrected_at && <small className="financial-corrected-by">Corrigé le {formatFinancialDate(item.corrected_at)} par {correctionById.get(item.id)?.corrected_by_name ?? "utilisateur autorisé"} · {item.correction_reason}</small>}</td>
          <td>{category ?? "—"}</td><td>{financeMethodLabel(item.payment_method)}</td><td>{item.correction_of ? <code>{item.correction_of.slice(0, 8)}</code> : hasChildren.has(item.id) ? <span>Chaîne ({chain.length || 1})</span> : "—"}</td>
          <td>{attachment && signedUrlByPath.get(attachment.storage_path) ? <a href={signedUrlByPath.get(attachment.storage_path)!} target="_blank" rel="noreferrer" className="text-link">Ouvrir</a> : "—"}</td>
          <td className="finance-amount">{formatInr(item.amount_inr)}</td>
          <td><FinancialTransactionActions transactionId={item.id} date={item.occurred_on} direction={item.direction} label={item.label}
            amount={amount} currency="INR" paymentMethod={item.payment_method} categoryId={item.category_id} quantity={item.quantity}
            unitPrice={item.unit_price} correctionOf={item.correction_of} correctionKind={item.correction_kind} correctionAction={item.correction_action}
            hasChildren={hasChildren.has(item.id)} linkedToContributionPayment={paymentLinked.has(item.id)}
            categories={(categories ?? []) as OperationCategoryOption[]} chain={chain} /></td>
        </tr>;
      })}</tbody></table></div>
      {!pageRows.length && <div className="admin-empty">Aucune opération ne correspond à ces filtres.</div>}
      <PaginationLinks pathname="/gestion-financiere/operations" page={page} hasNext={(rows?.length ?? 0) > pageSize} query={{ type, de: from, a: to }} />
    </div>
    <p className="finance-dashboard-footnote">Chaque correction conserve les écritures liées et son motif dans le journal d’audit.</p>
  </>;
}
