import { api, SESSION_EXPIRED_EVENT, type CurrentUser } from '../api';

export const session = $state<{
  user: CurrentUser | null;
  /// The first /me answer has arrived, so the UI knows which screen to show.
  checked: boolean;
  bootstrapPending: boolean;
  /// Shown on the sign-in screen after the server ended the session.
  notice: string;
}>({ user: null, checked: false, bootstrapPending: false, notice: '' });

export const isAdmin = () => session.user?.role === 'admin';

export async function loadSession() {
  try {
    session.user = await api.me();
  } catch {
    session.user = null;
    await loadBootstrapStatus();
  } finally {
    session.checked = true;
  }
}

async function loadBootstrapStatus() {
  try {
    session.bootstrapPending = (await api.bootstrapStatus()).bootstrap_pending;
  } catch {
    session.bootstrapPending = false;
  }
}

export async function signIn(username: string, password: string) {
  await api.login(username, password);
  session.notice = '';
  await loadSession();
}

export async function setFirstPassword(password: string) {
  await api.changeBootstrapPassword(password);
  await loadSession();
}

export async function signOut() {
  await api.logout().catch(() => undefined);
  session.user = null;
  session.notice = '';
  await loadBootstrapStatus();
}

window.addEventListener(SESSION_EXPIRED_EVENT, () => {
  if (!session.user) return;
  session.user = null;
  session.notice = 'Your session has ended. Please sign in again.';
  void loadBootstrapStatus();
});
