export type PasswordOnboarding = {
  kind: string;
  status: string;
};

export type PasswordUpdateDecision = {
  allowed: boolean;
  isFirstPasswordFlow: boolean;
  isReactivationFlow: boolean;
  requiresMemberProfileCompletion: boolean;
  reason: "recovery" | "invitation" | "reactivation" | "invalid-flow";
};

type PasswordUpdateContext = {
  roles: string[];
  mustChangePassword: boolean;
  recoverySession: boolean;
  passwordFlow: string | undefined;
  onboarding: PasswordOnboarding | null;
  memberStatus: string | null;
  memberProfileCompletedAt: string | null;
};

export function evaluatePasswordUpdate(context: PasswordUpdateContext): PasswordUpdateDecision {
  const isMember = context.roles.includes("member");
  const isPendingNewMember = context.onboarding?.kind === "new_member"
    && context.onboarding.status === "pending";
  const isPendingReactivation = context.onboarding?.kind === "reactivation"
    && context.onboarding.status === "pending";

  const isFirstPasswordFlow = context.mustChangePassword
    && (context.passwordFlow === "invitation" || context.passwordFlow === "signup")
    && (!isMember || isPendingNewMember);
  const isReactivationFlow = context.mustChangePassword
    && context.passwordFlow === "reactivation"
    && isMember
    && context.memberStatus === "former"
    && isPendingReactivation;
  const isRecoveryFlow = context.recoverySession;
  const requiresMemberProfileCompletion = isMember && (
    context.memberProfileCompletedAt === null
    || context.memberStatus !== "active"
    || isPendingNewMember
    || isReactivationFlow
  );

  return {
    allowed: isRecoveryFlow || isFirstPasswordFlow || isReactivationFlow,
    isFirstPasswordFlow,
    isReactivationFlow,
    requiresMemberProfileCompletion,
    reason: isRecoveryFlow ? "recovery"
      : isFirstPasswordFlow ? "invitation"
        : isReactivationFlow ? "reactivation"
          : "invalid-flow",
  };
}
