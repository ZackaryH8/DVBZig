export interface TunerSignal {
  adapter_index: number;
  frontend_index: number;
  locked: boolean;
  strength_percent: number | null;
  cnr_db_milli: number | null;
  cnr_percent: number | null;
  bit_error_rate_ppb: number | null;
  uncorrected_blocks: number | null;
}

export function signalStatus(signal: TunerSignal): string {
  if (!signal.locked) return 'No lock';
  if (signal.strength_percent !== null) return `Locked · ${signal.strength_percent}% strength`;
  return 'Locked · no strength reading';
}

export function cnr(signal: TunerSignal): string {
  if (signal.cnr_db_milli !== null) return `${(signal.cnr_db_milli / 1_000).toFixed(1)} dB`;
  if (signal.cnr_percent !== null) return `${signal.cnr_percent}%`;
  return '—';
}

export function ber(signal: TunerSignal): string {
  if (signal.bit_error_rate_ppb === null) return '—';
  if (signal.bit_error_rate_ppb === 0) return '0';
  return `${signal.bit_error_rate_ppb} ppb`;
}

export function blocks(signal: TunerSignal): string {
  return signal.uncorrected_blocks === null ? '—' : signal.uncorrected_blocks.toLocaleString();
}
