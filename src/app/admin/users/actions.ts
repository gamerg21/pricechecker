"use server";

import { randomUUID } from "crypto";
import bcrypt from "bcryptjs";
import { redirect } from "next/navigation";
import { getAdminContext, logAdminAction, requireAdminSession } from "@/lib/admin-audit";
import {
  countUsers,
  deleteUser,
  findUserByUsername,
  insertUser,
  MAX_PASSWORD_LENGTH,
  MIN_PASSWORD_LENGTH,
  updateUserPassword,
  USERNAME_PATTERN,
} from "@/lib/users-repository";

const ROUTE = "/admin/users";
const BCRYPT_ROUNDS = 12;

function done(status: string, user?: string): never {
  const qs = new URLSearchParams({ status });
  if (user) qs.set("user", user);
  redirect(`/admin/users?${qs.toString()}`);
}

/** Returns an error status code, or null when the password pair is acceptable. */
function checkPassword(password: string, confirm: string): string | null {
  if (password.length < MIN_PASSWORD_LENGTH || password.length > MAX_PASSWORD_LENGTH) {
    return "password_length";
  }
  if (password !== confirm) return "password_mismatch";
  return null;
}

export async function addUserAction(formData: FormData) {
  await requireAdminSession();
  const ctx = await getAdminContext();
  const username = String(formData.get("username") ?? "").trim();
  const password = String(formData.get("password") ?? "");
  const confirm = String(formData.get("confirm") ?? "");

  const reject = (status: string, reason: string): never => {
    logAdminAction(ctx, {
      route: ROUTE,
      method: "POST",
      status: 400,
      level: "error",
      outcome: "user_add_rejected",
      reason,
      message: `Add admin user rejected (${reason}): ${username.slice(0, 50)}`,
    });
    done(status, username.slice(0, 50));
  };

  if (!USERNAME_PATTERN.test(username)) reject("username_invalid", "invalid username");
  if (findUserByUsername(username)) reject("username_taken", "username exists");
  const pwError = checkPassword(password, confirm);
  if (pwError) reject(pwError, pwError.replace("_", " "));

  insertUser(randomUUID(), username, await bcrypt.hash(password, BCRYPT_ROUNDS));
  logAdminAction(ctx, {
    route: ROUTE,
    method: "POST",
    status: 200,
    level: "success",
    outcome: "user_added",
    message: `Admin user added: ${username}`,
  });
  done("added", username);
}

export async function resetPasswordAction(formData: FormData) {
  const { username: me } = await requireAdminSession();
  const ctx = await getAdminContext();
  const username = String(formData.get("username") ?? "");
  const password = String(formData.get("password") ?? "");
  const confirm = String(formData.get("confirm") ?? "");

  if (!findUserByUsername(username)) done("not_found", username.slice(0, 50));
  const pwError = checkPassword(password, confirm);
  if (pwError) {
    logAdminAction(ctx, {
      route: ROUTE,
      method: "POST",
      status: 400,
      level: "error",
      outcome: "password_reset_rejected",
      reason: pwError.replace("_", " "),
      message: `Password reset rejected for ${username}`,
    });
    done(pwError, username);
  }

  updateUserPassword(username, await bcrypt.hash(password, BCRYPT_ROUNDS));
  logAdminAction(ctx, {
    route: ROUTE,
    method: "POST",
    status: 200,
    level: "success",
    outcome: "password_reset",
    message:
      username === me ? `Admin changed own password: ${username}` : `Admin password reset: ${username}`,
  });
  done("password_reset", username);
}

export async function removeUserAction(formData: FormData) {
  const { username: me } = await requireAdminSession();
  const ctx = await getAdminContext();
  const username = String(formData.get("username") ?? "");
  const confirmName = String(formData.get("confirmName") ?? "").trim();

  const reject = (status: string, reason: string): never => {
    logAdminAction(ctx, {
      route: ROUTE,
      method: "POST",
      status: 400,
      level: "error",
      outcome: "user_remove_rejected",
      reason,
      message: `Remove admin user rejected (${reason}): ${username.slice(0, 50)}`,
    });
    done(status, username.slice(0, 50));
  };

  if (username === me) reject("cannot_remove_self", "cannot remove own account");
  if (!findUserByUsername(username)) reject("not_found", "user not found");
  if (countUsers() <= 1) reject("last_user", "last admin user");
  if (confirmName !== username) reject("confirm_mismatch", "confirmation did not match");

  deleteUser(username);
  logAdminAction(ctx, {
    route: ROUTE,
    method: "POST",
    status: 200,
    level: "success",
    outcome: "user_removed",
    message: `Admin user removed: ${username}`,
  });
  done("removed", username);
}
