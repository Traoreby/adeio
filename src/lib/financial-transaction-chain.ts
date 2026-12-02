import { z } from "zod";

// The RPC deliberately returns transaction_id, not the table's id column.
const chainRow = z.object({
  root_id: z.string().uuid(), transaction_id: z.string().uuid(), depth: z.number().int().min(0),
  occurred_on: z.string(), direction: z.enum(["income", "expense"]), label: z.string(),
  amount_fcfa: z.number().nullable(), amount_inr: z.number().nullable(),
  currency_code: z.string(), correction_of: z.string().uuid().nullable(),
  correction_kind: z.string().nullable(), is_published: z.boolean(),
  corrected_at: z.string().nullable(), corrected_by: z.string().uuid().nullable(),
  corrected_by_name: z.string().nullable(), correction_reason: z.string().nullable(),
}).transform(({ transaction_id, ...row }) => ({ ...row, id: transaction_id }));

export type OperationChainItem = z.output<typeof chainRow>;

export function parseOperationChains(payload: unknown): OperationChainItem[] {
  const rows = z.array(chainRow).parse(payload);
  const keys = rows.map((row) => `${row.root_id}:${row.id}`);
  if (new Set(keys).size !== keys.length) throw new Error("Chaîne financière dupliquée");
  return rows;
}
