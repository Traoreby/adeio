"use server";
import { redirect } from "next/navigation";
import { revalidatePath } from "next/cache";
import { z } from "zod";
import { getSignedInUser, hasRequiredMfa } from "@/lib/auth";
import { createSupabaseServiceClient } from "@/lib/supabase/service";
import { runMemberDeletionBatch } from "@/lib/member-deletion-runner";

async function context() {
  const { supabase, user, roles } = await getSignedInUser();
  if (!supabase || !user) redirect("/connexion?next=/admin/suppressions");
  if (!roles.includes("super_admin")) redirect("/espace-membre?erreur=acces-refuse");
  if (!await hasRequiredMfa(supabase, user.id)) redirect("/auth/mfa?next=/admin/suppressions");
  return { supabase, user };
}
export async function prepareMemberDeletionAction(form: FormData) {
  const { supabase } = await context();
  const parsed = z.object({ member: z.string().uuid(), number: z.string().regex(/^ADEIO-\d{4}-[A-Z0-9]{4}$/),
    mode: z.enum(["keep", "delete"]), reason: z.string().trim().min(10).max(1000) }).safeParse({
    member: form.get("member_id"), number: form.get("confirm_member_number"), mode: form.get("finance_mode"), reason: form.get("reason"),
  });
  if (!parsed.success) redirect("/admin/suppressions?erreur=Vérifiez le numéro ADEIO, le choix financier et le motif.");
  const { data, error } = await supabase.rpc("prepare_member_deletion", {
    p_member_id: parsed.data.member, p_expected_member_number: parsed.data.number, p_mode: parsed.data.mode, p_reason: parsed.data.reason,
  });
  if (error) redirect(`/admin/suppressions?erreur=${encodeURIComponent(error.message)}`);
  redirect(`/admin/suppressions/${z.string().uuid().parse(data)}`);
}
export async function cancelMemberDeletionPreparationAction(form: FormData) {
  const { supabase } = await context();
  const id = z.string().uuid().parse(form.get("operation_id"));
  const { error } = await supabase.rpc("cancel_member_deletion_preparation", { p_operation_id: id });
  if (error) redirect(`/admin/suppressions/${id}?erreur=${encodeURIComponent(error.message)}`);
  redirect("/admin/suppressions");
}
const targetSchema = z.object({ id: z.string().uuid(), kind: z.enum(["storage", "auth"]), bucket: z.string(), target: z.string().min(1) });
export async function resumeMemberDeletionAction(form: FormData) {
  const { supabase, user } = await context();
  const id = z.string().uuid().parse(form.get("operation_id"));
  const path = `/admin/suppressions/${id}`;
  if (form.get("confirmation") !== "SUPPRIMER CE MEMBRE" || form.get("confirmed") !== "on") redirect(`${path}?erreur=${encodeURIComponent("Saisissez SUPPRIMER CE MEMBRE et confirmez les conséquences.")}`);
  const service = createSupabaseServiceClient({ timeoutMs: 25_000 });
  if (!service) redirect(`${path}?erreur=Client serveur non configuré.`);
  const { data: token, error: claimError } = await supabase.rpc("claim_member_deletion", { p_operation_id: id, p_confirm: true });
  if (claimError) redirect(`${path}?erreur=${encodeURIComponent(claimError.message)}`);
  z.string().uuid().parse(token);
  const parameters = { p_operation_id: id, p_token: token };
  const startedAt = Date.now();
  async function call(name: string, extra: Record<string, unknown> = {}) {
    const { error } = await supabase.rpc(name, { ...parameters, ...extra });
    if (error) throw error;
  }
  let heartbeatError: unknown;
  let heartbeat: Promise<void> | undefined;
  const timer = setInterval(() => {
    if (!heartbeat) heartbeat = call("assert_member_deletion_lease").catch((error: unknown) => { heartbeatError = error; }).finally(() => { heartbeat = undefined; });
  }, 30_000);
  try {
    await runMemberDeletionBatch({
      renew: async () => { if (heartbeatError) throw heartbeatError; await call("assert_member_deletion_lease"); },
      database: () => call("execute_member_deletion_database"),
      targets: async () => {
        const { data, error } = await supabase.from("member_deletion_targets").select("id,kind,bucket,target")
          .eq("operation_id", id).eq("done", false).order("kind", { ascending: false }).order("id").limit(21);
        if (error) throw error;
        return z.array(targetSchema).parse(data);
      },
      remove: async (target) => {
        if (target.kind === "auth") {
          const targetId = z.string().uuid().parse(target.target);
          if (targetId === user.id || targetId === "2390db40-e9a5-4574-a90e-cdfca7c61455") throw new Error("Compte protégé : suppression refusée.");
          const lookup = await service.auth.admin.getUserById(targetId);
          if (lookup.error && lookup.error.status !== 404 && lookup.error.code !== "user_not_found") throw lookup.error;
          if (lookup.data.user) {
            const { error } = await service.auth.admin.deleteUser(targetId);
            if (error && error.status !== 404 && error.code !== "user_not_found") throw error;
          }
        } else {
          if (!["member-photos", "financial-attachments"].includes(target.bucket) || target.target.startsWith("/") || target.target.split("/").some((part) => part === ".." || part === ".")) throw new Error("Cible Storage hors du périmètre autorisé.");
          const { error } = await service.storage.from(target.bucket).remove([target.target]);
          if (error) throw error;
        }
      },
      acknowledge: (target) => call("complete_member_deletion_target", { p_target_id: target.id }),
      finish: () => call("finish_member_deletion"),
      pause: (error) => call("fail_member_deletion", { p_error: error }),
    }, 20, () => Date.now() - startedAt >= 20_000);
  } catch (error) {
    console.error("member-deletion: suivi à vérifier", { operationId: id, error });
  } finally { clearInterval(timer); await heartbeat; }
  for (const url of [path, "/admin/suppressions", "/admin/membres", "/admin/archives", "/membres", "/bureau", "/gestion-financiere"]) revalidatePath(url);
  redirect(path);
}
