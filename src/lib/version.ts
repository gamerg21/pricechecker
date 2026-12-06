import packageJson from "../../package.json";

/**
 * Release version, shown in the admin footer and reported by /api/health.
 * package.json is the only place the version is set; scripts/auto-update.sh refuses a
 * tag whose package.json does not match it and checks /api/health reports it.
 */
export const APP_VERSION: string = packageJson.version;
