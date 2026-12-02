import { getSignedInProfile, hasRequiredMfa } from "@/lib/auth";

const headers = { "Cache-Control": "private, no-store" };
const response = (status: number) => new Response(null, { status, headers });

export async function GET(_request: Request, { params }: { params: Promise<{ id: string }> }) {
  const [{ id }, { supabase, user, roles, profile }] = await Promise.all([params, getSignedInProfile()]);
  if (!supabase || !user) return response(401);
  if (!roles.some(role => ["treasurer", "auditor", "super_admin"].includes(role)) || profile?.must_change_password || !await hasRequiredMfa(supabase, user.id)) return response(403);
  if (!/^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i.test(id)) return response(400);
  const { data } = await supabase.from("financial_attachments").select("storage_path,financial_transactions!inner(currency_code,is_published)").eq("transaction_id", id).eq("financial_transactions.currency_code", "INR").eq("financial_transactions.is_published", true).limit(1).maybeSingle();
  if (!data) return response(404);
  const { data: signed } = await supabase.storage.from("financial-attachments").createSignedUrl(data.storage_path, 600);
  if (!signed) return response(404);
  return new Response(null, { status: 302, headers: { ...headers, Location: signed.signedUrl } });
}
