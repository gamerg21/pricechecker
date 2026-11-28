"use server";

import { signIn } from "@/auth";
import { AuthError, CredentialsSignin } from "next-auth";

export async function loginAction(
  _prev: { error: string } | null,
  formData: FormData,
): Promise<{ error: string } | null> {
  // Sign-in attempts (success, failure, throttling) are audited in auth.ts authorize().
  try {
    await signIn("credentials", {
      username: formData.get("username"),
      password: formData.get("password"),
      redirectTo: "/admin",
    });
  } catch (error) {
    if (error instanceof CredentialsSignin && error.code === "throttled") {
      return { error: "Too many failed sign-in attempts. Try again in 15 minutes." };
    }
    if (error instanceof AuthError) {
      return { error: "Invalid username or password." };
    }
    // Re-throw redirect errors so Next.js can handle the navigation
    throw error;
  }
  return null;
}
