export type AuthEmailFlow = "invitation" | "signup" | "recovery" | "reactivation";

export function buildAuthEmailRedirect(siteUrl: string, flow: AuthEmailFlow) {
  const url = new URL("/auth/callback", siteUrl);
  url.searchParams.set("flow", flow);
  url.searchParams.set("next", "/mot-de-passe");
  return url.toString();
}
