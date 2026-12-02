/// New DVBZig releases and their notes, read by the administrator's browser
/// straight from GitHub, as the Android app does. The server itself never
/// contacts GitHub. Results are kept for a few hours in this browser, and
/// checking can be turned off here.

const repository = 'ZackaryH8/DVBZig';
export const releasesPage = `https://github.com/${repository}/releases`;
const releasesApi = `https://api.github.com/repos/${repository}/releases?per_page=30`;

const cacheKey = 'dvbzig.updates.cache';
const enabledKey = 'dvbzig.updates.enabled';
const maxAgeMs = 6 * 60 * 60 * 1000;

export interface Release {
  version: string;
  name: string;
  url: string;
  publishedAt: string;
  notes: string;
}

interface GitHubRelease {
  tag_name: string;
  name: string | null;
  html_url: string;
  published_at: string | null;
  body: string | null;
  draft: boolean;
  prerelease: boolean;
}

function readCache(): { checkedAt: number; releases: Release[] } | null {
  try {
    const value = JSON.parse(localStorage.getItem(cacheKey) ?? 'null');
    if (value && typeof value.checkedAt === 'number' && Array.isArray(value.releases)) return value;
  } catch {
    // A damaged entry is simply checked again.
  }
  return null;
}

const cached = readCache();

export const updates = $state<{
  enabled: boolean;
  releases: Release[];
  checkedAt: number | null;
  checking: boolean;
  error: string | null;
}>({
  enabled: localStorage.getItem(enabledKey) !== 'false',
  releases: cached?.releases ?? [],
  checkedAt: cached?.checkedAt ?? null,
  checking: false,
  error: null,
});

/// Numeric dotted versions ("v0.4.0", "0.10.1"); anything after a "-" is
/// ignored. Negative when `a` is older than `b`.
export function compareVersions(a: string, b: string): number {
  const parts = (v: string) => v.replace(/^v/i, '').split('-')[0].split('.').map((n) => Number.parseInt(n, 10) || 0);
  const x = parts(a);
  const y = parts(b);
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    const d = (x[i] ?? 0) - (y[i] ?? 0);
    if (d !== 0) return d;
  }
  return 0;
}

/// Releases newer than `current`, newest first.
export function newerReleases(current: string | undefined): Release[] {
  if (!current) return [];
  return updates.releases.filter((release) => compareVersions(release.version, current) > 0);
}

export function releaseFor(version: string | undefined): Release | undefined {
  return version ? updates.releases.find((release) => compareVersions(release.version, version) === 0) : undefined;
}

export async function checkForUpdates(force = false): Promise<void> {
  if (!updates.enabled || updates.checking) return;
  if (!force && updates.checkedAt && Date.now() - updates.checkedAt < maxAgeMs) return;
  updates.checking = true;
  updates.error = null;
  try {
    const response = await fetch(releasesApi, { headers: { Accept: 'application/vnd.github+json' }, credentials: 'omit', referrerPolicy: 'no-referrer' });
    if (response.status === 403 || response.status === 429) throw new Error('GitHub is limiting requests from this network; try again later.');
    if (!response.ok) throw new Error(`GitHub answered ${response.status}.`);
    const list = (await response.json()) as GitHubRelease[];
    const releases = list
      .filter((item) => !item.draft && !item.prerelease)
      .map((item) => ({
        version: item.tag_name.replace(/^v/i, ''),
        name: item.name || item.tag_name,
        url: item.html_url,
        publishedAt: item.published_at ?? '',
        notes: (item.body ?? '').slice(0, 20000),
      }))
      .sort((a, b) => compareVersions(b.version, a.version));
    updates.releases = releases;
    updates.checkedAt = Date.now();
    localStorage.setItem(cacheKey, JSON.stringify({ checkedAt: updates.checkedAt, releases }));
  } catch (err) {
    updates.error = err instanceof TypeError ? 'This browser could not reach GitHub.' : (err as Error).message;
  } finally {
    updates.checking = false;
  }
}

export function setUpdateChecks(enabled: boolean) {
  updates.enabled = enabled;
  localStorage.setItem(enabledKey, String(enabled));
  if (enabled) void checkForUpdates(true);
}

let timer: ReturnType<typeof setInterval> | undefined;

/// Check now if the last check is stale, then every few hours while open.
export function startUpdateChecks() {
  stopUpdateChecks();
  void checkForUpdates();
  timer = setInterval(() => void checkForUpdates(), 60 * 60 * 1000);
}

export function stopUpdateChecks() {
  if (timer) clearInterval(timer);
  timer = undefined;
}
