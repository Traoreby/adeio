"use client";

import type { ReactNode } from "react";
import { useFormStatus } from "react-dom";

export function FinanceSubmitButton({ children, pendingLabel, secondary = false, disabled = false, formAction }: { children: ReactNode; pendingLabel: string; secondary?: boolean; disabled?: boolean; formAction?: (formData: FormData) => void | Promise<void> }) {
  const { pending } = useFormStatus();
  return <button type="submit" formAction={formAction} className={`admin-submit${secondary ? " admin-submit-secondary" : ""}`} disabled={pending || disabled} aria-live="polite">
    {pending ? pendingLabel : children}
  </button>;
}
