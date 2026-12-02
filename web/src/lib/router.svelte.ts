/// Hash routes: `#/guide`, `#/settings/plex`. Hash routing needs nothing from
/// the server, which serves the console from a handful of fixed paths.

export type Section = 'home' | 'guide' | 'channels' | 'tuners' | 'settings' | 'setup';

export const settingsSections = ['general', 'transmitter', 'guide', 'plex', 'users', 'backup', 'account', 'logs', 'updates', 'about'] as const;
export type SettingsSection = (typeof settingsSections)[number];

function parse(): { section: Section; sub: string } {
  const parts = window.location.hash.replace(/^#\/?/, '').split('/').filter(Boolean);
  const known: Section[] = ['home', 'guide', 'channels', 'tuners', 'settings', 'setup'];
  const section = (known as string[]).includes(parts[0] ?? '') ? (parts[0] as Section) : 'home';
  return { section, sub: parts[1] ?? '' };
}

export const route = $state(parse());

window.addEventListener('hashchange', () => {
  const next = parse();
  route.section = next.section;
  route.sub = next.sub;
  window.scrollTo({ top: 0 });
});

export function navigate(path: string) {
  const target = `#/${path.replace(/^\/+/, '')}`;
  if (window.location.hash === target) return;
  window.location.hash = target;
}

export const href = (path: string) => `#/${path.replace(/^\/+/, '')}`;
