# Warm MUX control plane

DVBZig treats a tuner as a frontend that locks one multiplex (MUX), not one
channel. The control plane is the single owner of the decisions that turn a
scan, warm pin, or playback request into hardware work.

## Warm MUX pins

A warm MUX pin means **keep this exact frontend on this exact MUX**. It is not
a channel pin and it is not a soft allocation preference.

For example, a Yorkshire BBC B pin makes every service on that MUX available
from the same warm source:

```text
adapter0/frontend0 → BBC B Yorkshire MUX → BBC One HD Yorkshire
                                           BBC Two HD
                                           other services on the MUX
```

While pinned, the frontend retains RF lock and a resident MUX reader drains
PSI. A client joining a service on that MUX reuses the reader rather than
retuning a frontend. A pinned frontend is not available for a different MUX.

Removing a pin clears the desired warm state, but does not interrupt viewers.
The pin lease remains held while the reader drains and releases only after the
last client exits, so no other operation can retune that frontend mid-stream.
Once release begins, that reader accepts no new viewers; a compatible request
uses another idle frontend if one exists instead of keeping the release alive.

Warm and release transitions are maintained by the daemon, not by browser
polling. A lock that recovers starts (or restarts) the resident reader, and a
drained release returns its frontend to the pool even when nobody has the UI
open.

## Lifecycle

The operations API reports one of these frontend states:

```text
idle → warming → warm → serving
              ↘ recovering → warm
warm/serving → releasing → idle
idle → serving → lingering → idle        (on-demand MUX, no pin)
                 lingering → serving      (a viewer returns within the linger)
any state → unavailable / failed
```

`lingering` is an on-demand MUX whose last viewer left less than
`DVBZIG_TUNER_LINGER_SECONDS` ago (default 30). It stays tuned so Plex's
close-and-reopen of a tuner stream, or a viewer flicking back, needs no retune.
A lingering frontend is never a reason to refuse work: `attachService`, scans
and guide grabs reclaim it at once (`mux_stream.Manager.reclaimLingering`). The
MUX idle longest goes first, only if its tuner can receive what is wanted, and
another is tried if the freed tuner fails.

`warm` is intentionally stricter than "an open frontend": it requires RF lock,
a resident MUX reader, and observed PSI. `recovering` retains the pin intent and
lets the watchdog re-tune after lock loss. During recovery, new joins are
fenced and readiness is reset; the reader must observe a fresh PAT from the
new tune epoch before the MUX becomes warm again. `failed` preserves an
unresolved operator intent instead of silently deleting it.

## Starting a stream quickly

- **Join before tune.** A request for a MUX that already has a running reader
  joins it. A request for a MUX another request is still tuning (`starting`
  hub slot) waits for that tune instead of claiming a second frontend.
- **Tune outside the lock.** `attachService` claims a frontend lease under the
  control-plane lock, then tunes with the lock released, so a slow DVB-T2 lock
  never delays a join. A frontend that fails (busy, no lock) is skipped and
  the next one tried.
- **Fast start.** Every hub keeps about 12 MB of recent full-MUX packets. When
  a client activates, the hub finds its service's latest complete PMT and the
  newest video key frame (random_access_indicator, or an SPS/sequence header)
  in that history. It queues PAT, PMT and every packet of the service from
  that key frame before live packets. A viewer joining a running MUX gets a
  decodable picture in milliseconds instead of waiting for the next key frame.
- **Failover at tune time.** `stream_session.openById` asks
  `src/alternates.zig` for an ordered list of at most four services and tries
  each in turn until one attaches. First come identical copies of the service
  from other transmitters (same original network id, service id, broadcast
  name and type). A copy whose multiplex is already being served goes ahead of
  the requested service, because joining it costs no tuner. After the copies
  come the operator's fallbacks (`channel_alternates`) in their stored order.
  Regional variants have different service ids, so they are never copies; one
  is only tried if the operator lists it. Each multiplex is tried once. Plex
  gets 805 if any attempt failed for want of a tuner, otherwise 806. Failover
  happens only when a stream starts; a stream that loses signal afterwards is
  not moved, because the client would see the PIDs and PMT change under it.
- **Per-client routing.** Each client's queue receives only its own service's
  PIDs, so its few-megabyte queue holds seconds of that service rather than
  fractions of a second of the whole multiplex.
- **Concurrency.** Plex-facing HTTP routes, exports and streams are dispatched
  without the operations-API lock (see `App.dispatch`), and request threads
  are chosen by idleness rather than round-robin, so a Plex tune never queues
  behind a sign-in or a settings save.

## Boundaries

- `src/control/mux_manager.zig` is the control plane. It is the only code that
  acquires pin/stream/scan leases or chooses a MUX source.
- `src/control/tuner_manager.zig` owns topology and atomic physical frontend leases.
- `src/dvb.zig` owns Linux DVB ioctl, tuning, and low-level warm-pin watchdogs.
- `src/control/mux_stream.zig` is the data plane: one MUX reader and bounded client
  queues. It has generation-tagged client handles so stale stream workers
  cannot affect a reused hub slot, and releases no-longer-needed PID filters
  from long-lived warm readers.
- HTTP routes, HDHomeRun, scan workers, and the browser request actions or
  observe state; they do not allocate tuners themselves.

## UI contract

`GET /api/v1/operations` is the dynamic control-plane projection. It joins
frontend state, MUX identity, warm intent, PSI readiness, service membership,
viewer counts, and real scan eligibility in one response. The UI uses it for
Dashboard, Tuner, Scan, and Multiplex views; `/adapters` remains the source for
static driver and USB capability details.

New control calls name a full frontend identity:

```text
PUT    /api/v1/tuners/:adapter_index/:frontend_index/warm-pin
DELETE /api/v1/tuners/:adapter_index/:frontend_index/warm-pin
```

The older adapter-only `/tuners/:tuner_index/pin` calls remain as frontend-0
compatibility endpoints. Durable `tuner_pins` rows are keyed by physical tuner;
their indexes record where it was last seen.

`GET /api/v1/tuner-pins` always returns that explicit pair. It includes the
legacy `tuner_index` field only when `frontend_index` is `0`, because an
adapter-only value cannot safely identify another frontend. Frontend-aware
clients must use `adapter_index` and `frontend_index`; a missing
`tuner_index` is expected for nonzero frontends.

A warm-pin `PUT` requires a present terrestrial frontend with both demux and
DVR nodes, because keeping a MUX warm includes a resident transport-stream
reader. A warm-pin `DELETE` is idempotent and removes the durable intent even
if the frontend has been unplugged, then lets the controller clean up any
still-live reader or watchdog safely.

## Tuner identity and modes

Pins and modes belong to a physical tuner, not to an adapter number. Its key is
the USB vendor, product and serial number; the USB port if the serial is
missing, a placeholder or already owned by another stick (the first port seen
with a serial owns it, remembered in `tuner_ports`); the PCI slot for a card; and the adapter
number only when sysfs gives nothing else (`src/dvb/frontend.zig`). Pins move
with their tuner when Linux renumbers it. If another tuner has taken the number
of a missing one, the missing tuner's pin waits for it to return.

`PUT /api/v1/tuners/:adapter_index/:frontend_index/mode` takes one of:

| Mode | Meaning |
|---|---|
| `shared` | The default. Other programs can use the tuner while it is idle. |
| `reserved` | The DVR node is held open while the tuner is idle (`src/dvb/dvr.zig`). Programs that read the DVR node cannot stream from it (one reading through the demux node may), and the demodulator stays asleep because the frontend is not open. They can still open the frontend, so this discourages rather than prevents. |
| `disabled` | Never opened, not even by discovery, and not counted for Plex. Current viewers finish, nobody new joins, and a warm pin is remembered but paused. |

Linux has no way to reserve a tuner outright. The only complete protection is
not giving other programs access to `/dev/dvb`.

`PUT /api/v1/tuner-linger` with `{"seconds": 0-3600}`, or `null` to follow
`DVBZIG_TUNER_LINGER_SECONDS`, sets the linger without a restart.

`PUT /api/v1/tuners/:adapter_index/:frontend_index/systems` with
`{"systems": "all" | "DVB-T" | "DVB-T2"}` limits a tuner to one delivery system
(stored in `tuner_systems`, held in `tuner_policy`). `frontendSupports` honours
it, so a restricted tuner is never chosen for, or tuned to, a mux of the other
system: viewing, scanning and guide collection alike. Viewers already on such
a mux keep watching.

## Scan plan

`scan.selectedPlan` is the one answer to "which muxes exist": scans, guide
collection, the stream route and every lineup (`lineup.available` via
`planRank`) go through it. It is the selected transmitters' targets, then muxes
added by hand (`manual_multiplexes`, tuned with auto FEC/QAM/guard and labelled
by UHF channel), minus targets switched off (`disabled_scan_targets`, keyed by
frequency and delivery system). Switching a mux off therefore removes its
services everywhere at once; for a regional variant the lineup falls back to the
other transmitter's copy. At most `max_scan_targets` (32) targets.

| Route | Purpose |
|---|---|
| `GET /api/v1/scan-targets` | Every configured target, with `enabled`, `manual_id`, `plp_id` |
| `PUT /api/v1/scan-targets/enabled` | `{frequency_hz, delivery_system, enabled}` |
| `POST /api/v1/manual-multiplexes` | `{frequency_hz, delivery_system, bandwidth_hz?, plp_id?}` (174-862 MHz; 6/7/8 MHz) |
| `DELETE /api/v1/manual-multiplexes/:id` | Remove a hand-added mux |
| `POST /api/v1/scans` | `{frequency_hz, delivery_system}` scans that one enabled target only |

None of these are in the JSON backup yet, like tuner modes and pins.

## Current follow-up work

- A cold tune (no reader on the MUX yet) still waits for the broadcaster's
  next key frame after lock; only joins benefit from the history buffer.
- Verify full frontend tune properties, not only RF lock, if another local
  process is allowed to access the same DVB devices.
- Replace operations polling with revisioned SSE/WebSocket notifications after
  the control-plane contract has settled.
