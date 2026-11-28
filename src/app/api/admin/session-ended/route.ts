import { signOut } from "@/auth";

export const dynamic = "force-dynamic";

/**
 * Reached when a signed-in session belongs to an admin account that no longer
 * exists (see requireAdminSession). Clears the session cookie and shows login.
 */
export async function GET() {
  await signOut({ redirectTo: "/admin/login?ended=1" });
}
