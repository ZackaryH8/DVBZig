import type { OperationalFrontendState } from './api';
import type { TunerSignal } from './signal';

export const mhz = (hz: number) => `${(hz / 1_000_000).toFixed(3).replace(/\.?0+$/, '')} MHz`;

export function bytes(value: number): string {
  if (value < 1024) return `${value} B`;
  const units = ['KB', 'MB', 'GB', 'TB'];
  let amount = value / 1024;
  let unit = 0;
  while (amount >= 1024 && unit < units.length - 1) {
    amount /= 1024;
    unit += 1;
  }
  return `${amount.toFixed(amount < 10 ? 1 : 0)} ${units[unit]}`;
}

export function duration(seconds: number): string {
  const s = Math.max(0, Math.round(seconds));
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  if (h > 0) return `${h}h ${String(m).padStart(2, '0')}m`;
  if (m > 0) return `${m}m ${String(s % 60).padStart(2, '0')}s`;
  return `${s}s`;
}

export function bitrate(bytesSent: number, seconds: number): string {
  if (seconds <= 0) return '—';
  return `${((bytesSent * 8) / seconds / 1_000_000).toFixed(1)} Mbit/s`;
}

/// The API reports times three ways: Unix seconds, RFC 3339 UTC, and SQLite's
/// UTC "YYYY-MM-DD HH:MM:SS". All mean UTC.
export function parseTime(value: string | number | null | undefined): Date | null {
  if (value === null || value === undefined || value === '' || value === 0) return null;
  if (typeof value === 'number') return new Date(value * 1000);
  const text = /^\d{4}-\d{2}-\d{2} \d{2}:\d{2}/.test(value) ? `${value.replace(' ', 'T')}Z` : value;
  const date = new Date(text);
  return Number.isNaN(date.getTime()) ? null : date;
}

const relative = new Intl.RelativeTimeFormat(undefined, { numeric: 'auto' });

export function ago(value: string | number | null | undefined): string {
  const date = parseTime(value);
  if (!date) return 'never';
  const seconds = Math.round((date.getTime() - Date.now()) / 1000);
  const abs = Math.abs(seconds);
  if (abs < 45) return seconds <= 0 ? 'just now' : 'in a moment';
  if (abs < 3600) return relative.format(Math.round(seconds / 60), 'minute');
  if (abs < 86400) return relative.format(Math.round(seconds / 3600), 'hour');
  return relative.format(Math.round(seconds / 86400), 'day');
}

/// Hours since a timestamp, or null when there is none.
export function hoursSince(value: string | number | null | undefined): number | null {
  const date = parseTime(value);
  return date ? (Date.now() - date.getTime()) / 3_600_000 : null;
}

export function dateTime(value: string | number | null | undefined): string {
  const date = parseTime(value);
  return date ? date.toLocaleString(undefined, { weekday: 'short', day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' }) : '—';
}

export const clock = new Intl.DateTimeFormat(undefined, { hour: '2-digit', minute: '2-digit' });

export type Tone = 'neutral' | 'accent' | 'success' | 'warning' | 'danger';

export interface Quality {
  level: 'good' | 'fair' | 'poor' | 'none' | 'unknown';
  label: string;
  tone: Tone;
  /// 0-100 for a meter.
  percent: number;
}

/// A viewer cares whether the picture will break up, not about raw units.
/// Carrier-to-noise is the better predictor when the driver reports it; UK
/// DVB-T 64-QAM and DVB-T2 256-QAM both want roughly 20 dB or more.
export function quality(signal: TunerSignal | null | undefined): Quality {
  if (!signal) return { level: 'unknown', label: 'Unknown', tone: 'neutral', percent: 0 };
  if (!signal.locked) return { level: 'none', label: 'No signal', tone: 'neutral', percent: 0 };
  if (signal.cnr_db_milli !== null) {
    const db = signal.cnr_db_milli / 1000;
    const percent = Math.max(5, Math.min(100, Math.round(((db - 10) / 22) * 100)));
    if (db >= 25) return { level: 'good', label: 'Good', tone: 'success', percent };
    if (db >= 20) return { level: 'fair', label: 'Fair', tone: 'warning', percent };
    return { level: 'poor', label: 'Poor', tone: 'danger', percent };
  }
  const strength = signal.strength_percent ?? signal.cnr_percent;
  if (strength === null) return { level: 'unknown', label: 'Locked', tone: 'success', percent: 60 };
  if (strength >= 70) return { level: 'good', label: 'Good', tone: 'success', percent: strength };
  if (strength >= 45) return { level: 'fair', label: 'Fair', tone: 'warning', percent: strength };
  return { level: 'poor', label: 'Poor', tone: 'danger', percent: strength };
}

export function cnrText(signal: TunerSignal | null | undefined): string {
  if (!signal) return '—';
  if (signal.cnr_db_milli !== null) return `${(signal.cnr_db_milli / 1000).toFixed(1)} dB`;
  if (signal.cnr_percent !== null) return `${signal.cnr_percent}%`;
  return '—';
}

export interface StateCopy {
  label: string;
  tone: Tone;
  description: string;
}

/// Plain-English names for the control plane's tuner states.
export function tunerState(state: OperationalFrontendState | undefined): StateCopy {
  switch (state) {
    case 'serving':
      return { label: 'Watching', tone: 'accent', description: 'Streaming to one or more viewers.' };
    case 'warm':
      return { label: 'Ready', tone: 'success', description: 'Kept tuned so its channels start instantly.' };
    case 'warming':
      return { label: 'Tuning…', tone: 'neutral', description: 'Locking on to the signal.' };
    case 'lingering':
      return { label: 'Recently used', tone: 'neutral', description: 'Still tuned after the last viewer left, so reopening a channel is instant. Free for anything else.' };
    case 'scanning':
      return { label: 'Scanning', tone: 'accent', description: 'Looking for channels or collecting the guide.' };
    case 'recovering':
      return { label: 'Reconnecting', tone: 'warning', description: 'Lost the signal and is trying to lock again.' };
    case 'releasing':
      return { label: 'Finishing', tone: 'neutral', description: 'Will be free once its last viewer stops watching.' };
    case 'disabled':
      return { label: 'Disabled', tone: 'neutral', description: 'Switched off here. DVBZig does not open it.' };
    case 'failed':
      return { label: 'Problem', tone: 'danger', description: 'Could not be made ready.' };
    case 'unavailable':
      return { label: 'Disconnected', tone: 'danger', description: 'The device is not plugged in or not detected.' };
    default:
      return { label: 'Free', tone: 'neutral', description: 'Available for viewing, scanning or guide updates.' };
  }
}

export const usedElsewhere: StateCopy = { label: 'In use elsewhere', tone: 'warning', description: 'Another program on the server has this tuner open.' };

/// Plain-English reasons HDHomeRun discovery may not be running.
export function discoveryProblem(error: string): string {
  switch (error) {
    case 'AddressInUse':
      return 'another program is already using UDP port 65001 — usually the HDHomeRun app or a second copy of DVBZig';
    case 'AccessDenied':
    case 'PermissionDenied':
      return 'DVBZig is not allowed to open UDP port 65001';
    case '':
      return 'it is not running';
    default:
      return `it stopped with “${error}”`;
  }
}

export const plural = (count: number, one: string, many = `${one}s`) => `${count} ${count === 1 ? one : many}`;

export const isHd = (serviceType: number | null) => serviceType === 0x11 || serviceType === 0x19;
export const isTelevision = (serviceType: number | null) => serviceType !== null && [0x01, 0x11, 0x16, 0x19].includes(serviceType);
export const isRadio = (serviceType: number | null) => serviceType !== null && [0x02, 0x0a].includes(serviceType);

export function copyText(text: string): Promise<void> {
  if (navigator.clipboard && window.isSecureContext) return navigator.clipboard.writeText(text);
  // Plain-HTTP LAN pages have no async clipboard; fall back to a selection.
  const area = document.createElement('textarea');
  area.value = text;
  area.setAttribute('readonly', '');
  area.style.position = 'fixed';
  area.style.opacity = '0';
  document.body.append(area);
  area.select();
  document.execCommand('copy');
  area.remove();
  return Promise.resolve();
}
