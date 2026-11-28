# EPG plan

## Outcome

DVBZig will maintain a programme guide that remains attached to a stable DVB
service identity across rescans. It will use on-air DVB EIT as its first-party,
no-credential source and optionally merge a locally configured XMLTV feed for
longer or richer listings. No third-party guide provider is selected or
contacted by DVBZig by default.

## Data model already planted

Migration 2 introduces two durable tables:

- `epg_sources` records each independently refreshed schedule feed, its
  priority and operational status. Every install seeds `broadcast-eit`.
- `epg_programmes` belongs to both an EPG source and a stable `channels` row.
  It stores an event ID/version, UTC start/end time, title, synopsis, episode
  information, categories, rating, artwork URL, and accessibility flags.

`(source_id, channel_id, event_id, start_at)` is unique. This makes repeated
EIT sections and XMLTV refreshes idempotent, while the channel-time index is
suited to the guide grid and now/next queries. Times are RFC 3339 UTC strings
so SQLite range queries remain portable.

## Ingestion sequence

1. Implemented: the PSI parser collects EIT present/following and schedule
   tables (`0x4e`–`0x6f`) from PID `0x12`, decodes DVB UTC, short-event,
   extended-event, component, content, and subtitle descriptors, and stores
   events beside the service catalogue. It converts standard ISO/IEC 6937 DVB
   text (used by ITV and other services) to UTF-8, and decodes UK Freeview's
   BBC/DTG Huffman EIT form (`0x1f` followed by selector `1` or `2`) before
   programme text is persisted. The latter is compression, not
   conditional-access encryption.
2. Implemented: while a received MUX is held during scan service discovery,
   DVBZig listens for an initial EIT schedule batch and upserts matching events
   under `broadcast-eit`.
3. Next: track complete section-version sets before retiring older observed
   windows. Repeated sections are idempotent today, but failed or partial
   ingest must continue to preserve the prior guide.
4. Add a bounded background refresher which prioritises the currently tuned
   MUXes and records source success/error timestamps. It must never retune a
   viewed or manually pinned MUX merely to refresh guide data.
5. Add an administrator-configured XMLTV importer. It will map XMLTV channel
   IDs explicitly to DVBZig channels, validate size/content type, import into
   a separate `xmltv` source, and never fetch arbitrary URLs from the browser.
6. Resolve overlapping events at read time by source priority, then most
   recently seen version; preserve source provenance in the API for diagnosis.

## API and UI sequence

- Available now: authenticated `GET /api/epg/sources`, shown on the Guide
  page. It reports configuration and programme counts.
- Available now: `GET /api/guide?from=<UTC>&to=<UTC>` and
  `GET /api/channels/{id}/guide?from=<UTC>&to=<UTC>`. Both are bounded to
  2,000 programme rows and return source provenance, channel identity, UTC
  times, descriptions, categories, and accessibility flags.
- Later: an admin-only source configuration/import API, manual channel mapping
  review, and refresh/status events over the operations WebSocket.

## Retention and safety

- Retain upcoming events and the preceding 24 hours for seven days by default;
  make that policy configurable before the XMLTV importer lands.
- Purge only rows for a successfully refreshed source that have fallen outside
  its observed schedule window. A failed or partial ingest never empties the
  existing guide.
- Keep EPG traffic and XMLTV fetches off the streaming path. A guide refresh
  may use an idle tuner only and must yield to a viewing request.
- Store no guide-provider credentials in the database. If a future importer
  needs them, use a file-mounted secret with restrictive permissions.
