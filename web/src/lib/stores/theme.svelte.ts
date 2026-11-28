export type ThemeChoice = 'system' | 'light' | 'dark';

const stored = (localStorage.getItem('dvbzig-theme') as ThemeChoice | null) ?? 'system';
export const theme = $state<{ choice: ThemeChoice }>({ choice: stored });

const media = window.matchMedia('(prefers-color-scheme: dark)');

export function applyTheme() {
  const dark = theme.choice === 'dark' || (theme.choice === 'system' && media.matches);
  document.documentElement.dataset.theme = dark ? 'dark' : 'light';
}

export function setTheme(choice: ThemeChoice) {
  theme.choice = choice;
  localStorage.setItem('dvbzig-theme', choice);
  applyTheme();
}

media.addEventListener('change', applyTheme);
applyTheme();
