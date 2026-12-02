import Link from "next/link";
import { redirect } from "next/navigation";
import { getSignedInUser, hasRequiredMfa } from "@/lib/auth";

export default async function MemberDeletionsPage({ searchParams }: { searchParams: Promise<{ erreur?: string }> }) {
  const { supabase, user, roles } = await getSignedInUser();
  if (!supabase || !user || !roles.includes("super_admin")) redirect("/admin");
  if (!await hasRequiredMfa(supabase, user.id)) redirect("/auth/mfa?next=/admin/suppressions");
  const { erreur } = await searchParams;
  const { data, error } = await supabase.from("member_deletion_operations")
    .select("id,member_id,status,database_done,created_at").eq("owner_id", user.id).order("created_at", { ascending: false }).limit(100);
  return <div className="admin-card member-deletion-form">
    <Link href="/admin/membres">Retour aux membres</Link><h1>Suivi des suppressions de membres</h1>
    {erreur && <p className="form-error" role="alert">{erreur}</p>}
    {error ? <p className="form-error">Le suivi est indisponible : {error.message}</p> : <ul>{data?.map((operation) => <li key={operation.id}>
      <Link href={`/admin/suppressions/${operation.id}`}>Membre {operation.member_id} · {operation.status} · {operation.created_at}</Link>
    </li>)}</ul>}
    {!error && !data?.length && <p>Aucune préparation enregistrée.</p>}
  </div>;
}
