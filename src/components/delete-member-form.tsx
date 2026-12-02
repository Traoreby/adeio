"use client";
import { prepareMemberDeletionAction } from "@/app/admin/suppressions/actions";
export function DeleteMemberForm({ memberId, memberName, memberNumber }: { memberId: string; memberName: string; memberNumber: string }) {
  return <form action={prepareMemberDeletionAction} className="member-deletion-form">
    <input type="hidden" name="member_id" value={memberId} />
    <p>Préparer la suppression de {memberName}. Cette étape ne supprime rien et présente un récapitulatif à confirmer.</p>
    <label>Finances liées<select name="finance_mode" defaultValue="keep" required>
      <option value="keep">Conserver les finances sur une fiche anonymisée</option>
      <option value="delete">Supprimer les finances liées hors bilan publié</option>
    </select></label>
    <label>Confirmer le numéro ADEIO : {memberNumber}<input name="confirm_member_number" required pattern="ADEIO-[0-9]{4}-[A-Z0-9]{4}" autoComplete="off" /></label>
    <label>Motif (10 caractères minimum)<textarea name="reason" minLength={10} maxLength={1000} required /></label>
    <p>Les auteurs, dates, montants et liens techniques restent dans le journal. Les identités sont anonymisées dans les instantanés ciblés. Les comptes administratifs et financiers sont protégés.</p>
    <button type="submit" className="button-secondary">Préparer et vérifier la suppression</button>
  </form>;
}
