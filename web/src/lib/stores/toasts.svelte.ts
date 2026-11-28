import type { Tone } from '../format';

export interface Toast {
  id: number;
  message: string;
  tone: Tone;
}

export const toasts = $state<Toast[]>([]);
let nextId = 1;

export function toast(message: string, tone: Tone = 'success', timeout = 4000) {
  const id = nextId++;
  toasts.push({ id, message, tone });
  if (timeout > 0) window.setTimeout(() => dismiss(id), timeout);
}

export function toastError(error: unknown, fallback = 'Something went wrong.') {
  toast(error instanceof Error && error.message ? error.message : fallback, 'danger', 7000);
}

export function dismiss(id: number) {
  const index = toasts.findIndex((item) => item.id === id);
  if (index >= 0) toasts.splice(index, 1);
}

export interface ConfirmRequest {
  title: string;
  body: string;
  confirmLabel: string;
  danger?: boolean;
  resolve: (confirmed: boolean) => void;
}

/// The one pending confirmation, rendered by `ConfirmHost`.
export const confirmation = $state<{ request: ConfirmRequest | null }>({ request: null });

export function confirmAction(options: Omit<ConfirmRequest, 'resolve'>): Promise<boolean> {
  return new Promise((resolve) => {
    confirmation.request?.resolve(false);
    confirmation.request = { ...options, resolve };
  });
}
