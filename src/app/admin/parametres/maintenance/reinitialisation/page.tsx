import type { Metadata } from "next";
import { redirect } from "next/navigation";
import { getSignedInUser } from "@/lib/auth";
import { getResetRuntimeStatus } from "@/lib/admin/system-reset";
import { SystemResetPanel } from "@/components/system-reset-panel";

export const metadata: Metadata = { title: "Réinitialisation complète | Maintenance ADEIO" };
export const dynamic = "force-dynamic";

export default async function SystemResetPage() {
  const { user, roles } = await getSignedInUser();
  if (!user) redirect("/connexion?next=%2Fadmin%2Fparametres%2Fmaintenance%2Freinitialisation");
  if (!roles.includes("super_admin")) redirect("/admin?erreur=acces-refuse");

  return <SystemResetPanel runtime={getResetRuntimeStatus()} superAdmin={{ id: user.id, email: user.email ?? null }} />;
}
