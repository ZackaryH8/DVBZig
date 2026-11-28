import type { EpgProgramme } from './api';

/// The pieces a time-grid guide needs, independent of how it is drawn. Shared so
/// that a second presentation of the same schedule cannot drift from the first.

export const MINUTE = 60_000;
export const HOUR = 60 * MINUTE;
export const DAY = 24 * HOUR;

/// Guide requests are cut into chunks of this size. `listGuide` answers at most
/// `ROW_LIMIT` rows and orders them by channel number, so one over-wide request
/// silently drops the highest numbers instead of thinning the grid evenly. Three
/// hours stays far below the limit on a full Freeview lineup.
export const CHUNK_MS = 3 * HOUR;
export const ROW_LIMIT = 2000;

/// Kept in step with `isTelevision` in src/lineup.zig. Radio and data services
/// are received and hold EIT too, so a guide can offer them rather than drop
/// them.
export const television = new Set([0x01, 0x11, 0x16, 0x19]);
export const radio = new Set([0x02, 0x0a]);

/// DVB content descriptor, level 1 nibble. The backend passes the broadcast
/// value through as a hex string, so the mapping to something readable — and to
/// a colour on the grid — belongs here.
export const genres: Record<string, { label: string; tone: string }> = {
  '0x1': { label: 'Film & drama', tone: 'drama' },
  '0x2': { label: 'News & factual', tone: 'news' },
  '0x3': { label: 'Entertainment', tone: 'show' },
  '0x4': { label: 'Sport', tone: 'sport' },
  '0x5': { label: "Children's", tone: 'kids' },
  '0x6': { label: 'Music', tone: 'music' },
  '0x7': { label: 'Arts & culture', tone: 'arts' },
  '0x8': { label: 'Society & politics', tone: 'society' },
  '0x9': { label: 'Education', tone: 'learning' },
  '0xa': { label: 'Leisure', tone: 'leisure' },
  '0xb': { label: 'Special', tone: 'special' },
};

export interface Entry {
  programme: EpgProgramme;
  from: number;
  to: number;
}

/// `from`/`to` are the window coordinates a cell is drawn at; `starts_at`/
/// `ends_at` are when the programme is actually broadcast. They differ for
/// anything running across the edge of the window, and the times shown to a
/// viewer have to be the broadcast ones.
export interface Slot {
  key: string;
  programme: EpgProgramme | null;
  from: number;
  to: number;
  starts_at: number;
  ends_at: number;
  left: number;
  width: number;
  clipped_start: boolean;
  clipped_end: boolean;
}

export const startOfDay = (value: number) => {
  const date = new Date(value);
  date.setHours(0, 0, 0, 0);
  return date.getTime();
};

export const snapHalfHour = (value: number) => Math.floor(value / (30 * MINUTE)) * (30 * MINUTE);

export const chunkIndex = (at: number) => Math.floor(at / CHUNK_MS);

export function genreOf(programme: EpgProgramme) {
  for (const raw of programme.categories ?? []) {
    const found = genres[raw.toLowerCase()];
    if (found) return found;
  }
  return null;
}

export function durationLabel(from: number, to: number) {
  const minutes = Math.round((to - from) / MINUTE);
  if (minutes < 60) return `${minutes} min`;
  const hours = Math.floor(minutes / 60);
  const rest = minutes % 60;
  return rest ? `${hours}h ${rest}m` : `${hours}h`;
}

/// Programmes folded into one channel's list, ordered by start time. Kept out of
/// component state so both guides parse each timestamp exactly once.
export function mergeInto(store: Map<string, Entry[]>, known: Set<string>, list: EpgProgramme[]) {
  const touched = new Set<string>();
  for (const programme of list) {
    if (known.has(programme.id)) continue;
    const from = new Date(programme.start_at).getTime();
    const to = new Date(programme.end_at).getTime();
    if (Number.isNaN(from) || Number.isNaN(to) || to <= from) continue;
    known.add(programme.id);
    const entries = store.get(programme.channel_id);
    if (entries) entries.push({ programme, from, to });
    else store.set(programme.channel_id, [{ programme, from, to }]);
    touched.add(programme.channel_id);
  }
  for (const channel_id of touched) store.get(channel_id)?.sort((a, b) => a.from - b.from);
  return touched.size > 0;
}

/// One cell per programme, with the gaps between them filled: a set-top box
/// shows an unbroken strip of time per channel, and a hole in it is itself
/// information — the EIT for that period has not been collected yet.
export function buildSlots(entries: Entry[], from: number, to: number): Slot[] {
  const span = to - from;
  const slots: Slot[] = [];
  const place = (start: number, end: number, entry: Entry | null) => {
    slots.push({
      key: entry ? entry.programme.id : `gap-${start}`,
      programme: entry?.programme ?? null,
      from: start,
      to: end,
      starts_at: entry ? entry.from : start,
      ends_at: entry ? entry.to : end,
      left: ((start - from) / span) * 100,
      width: ((end - start) / span) * 100,
      clipped_start: entry ? entry.from < from : false,
      clipped_end: entry ? entry.to > to : false,
    });
  };
  let cursor = from;
  for (const entry of entries) {
    if (entry.to <= from) continue;
    if (entry.from >= to) break;
    if (entry.to <= cursor) continue;
    const start = Math.max(entry.from, cursor);
    const end = Math.min(entry.to, to);
    if (end - start < MINUTE) continue;
    if (start - cursor >= MINUTE) place(cursor, start, null);
    place(start, end, entry);
    cursor = end;
  }
  if (to - cursor >= MINUTE) place(cursor, to, null);
  return slots;
}
