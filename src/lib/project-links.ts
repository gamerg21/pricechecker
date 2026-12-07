/**
 * Public links for the open-source project, shown in the admin footer.
 * The repository URL is set here only; every other link is derived from it.
 */
export const PROJECT_REPO_URL = "https://github.com/gamerg21/pricechecker";

export const PROJECT_LICENSE = "MIT";

export const PROJECT_LINKS = {
  repo: PROJECT_REPO_URL,
  changelog: `${PROJECT_REPO_URL}/blob/main/CHANGELOG.md`,
  issues: `${PROJECT_REPO_URL}/issues`,
  license: `${PROJECT_REPO_URL}/blob/main/LICENSE`,
} as const;

/** GitHub release page for a version such as "1.3.0" (tags are `v<version>`). */
export function releaseUrl(version: string): string {
  return `${PROJECT_REPO_URL}/releases/tag/v${encodeURIComponent(version)}`;
}
