# DVBZig TV

DVBZig TV is the living-room client. It is a web application served by DVBZig
at `/tv/`. A small native "host" app can wrap it and play the video; without
one, an ordinary desktop browser plays live TV itself. The server always
sends the untouched transport stream: it never transcodes or remuxes.

- **SD channels** (MPEG-2 video, MPEG-1 Layer II sound) and radio are decoded
  by DVBZig's own WebAssembly decoder, on `http://` or `https://`.
- **HD channels** (H.264 video, HE-AAC/AAC sound in LATM or ADTS) are framed
  by the same WebAssembly code and decoded by the browser's own hardware
  decoders (WebCodecs), which browsers only offer to secure pages. Open the
  TV app at `https://<server>:6443/tv/` (see INSTALL.md, "HD channels in a
  browser"); on plain `http://` an HD channel offers to switch.
- Pictures are deinterlaced field by field (50 per second) in WebGL, and
  kept in step with the sound.
- **DVB subtitles** are decoded by the WebAssembly code and drawn over the
  picture where the broadcaster placed them, SD or HD (Settings, or C).
- **Audio description** (Settings, or A) mixes the described track over the
  main sound at its own timing, lowering the main sound by the
  broadcaster's fade level while the describer speaks, as a set-top box
  does. A track sent as a complete mix is played instead of the main sound.
- **Dolby (AC-3/E-AC-3)** sound is framed by the WebAssembly code and played
  where the browser has a Dolby decoder (Edge, Safari); Chrome and Firefox
  don't, so a channel whose only sound is Dolby plays without sound there.
  Freeview channels carry MP2 or AAC main sound.

There are three looks, chosen in Settings → Look and remembered on each TV.

**Standard** (the default) is DVBZig's own and imitates no receiver:
- neutral charcoal, with a near-white block for whatever has focus and blue
  for progress;
- Home sits over the full-screen picture: sections along the top and a shelf
  of channels that are on now along the bottom;
- list pages keep the picture and details in a sidebar on the right;
- the guide shows two hours, with the part already shown of each current
  programme filled in.

**Slyk** follows the classic British satellite-box guide:
- deep blue glass with white type;
- a yellow highlight that you move with the arrow keys;
- the live picture in a mini TV at the top right;
- genre tabs above a three-column, eight-row grid;
- red, green, yellow and blue keys along the bottom.

**Slyk Q** is a newer glass style with the mini TV on the left. Its artwork comes
from a community skin (see `web/tv/public/themes/q/LICENSE.md`).

All three use the DVBZig name and wordmark, and no broadcaster's or platform's
logos or fonts. Standard also ignores any font put in `fonts/local`.

## Screens

| Screen | How you get there | What it does |
| --- | --- | --- |
| Live TV | start-up, BACK | Full-screen picture with the channel banner (now, next and a progress bar). The arrows browse a mini guide without changing channel. |
| TV Guide | GUIDE (`G`) | Genre tabs (All Channels, HD, Favourites, Entertainment, Movies, Lifestyle, News, Sports, Kids, Radio) over a 90-minute grid. The mini TV keeps playing. |
| Programme Info | SELECT on a future programme, `i` | The synopsis, plus options to watch, set a reminder or add a favourite. |
| Home | HOME / MENU (`H`) | TV Guide, Planner, Search, Favourites, Radio and Settings. Standard and Slyk Q also list what is on now. |
| Planner | Home → Planner | Reminders, and choosing favourite channels. |
| Search | Home → Search | An on-screen A–Z keypad (or a real keyboard) searches titles over the next seven days. |
| Settings | Home → Settings | Look, banner time, 12/24-hour clock, subtitles, player and server details, sign out. |

Favourites, reminders and preferences are kept on the TV itself, in local
storage. A reminder pops up a minute before its programme and offers to switch
to it.

### Remote keys

| Command | Keyboard | Live TV | Guide |
| --- | --- | --- | --- |
| up / down | arrows | browse channels in the banner | move between rows (up from the top row reaches the genre tabs) |
| left / right | arrows | browse later programmes | move through time |
| select | Enter, Space | watch the browsed channel; options for a future programme | watch now, or open Programme Info |
| back | Esc, Backspace | hide the banner, then go to the previous channel | back to live TV |
| channel-up / channel-down | PgUp, PgDn | change channel | page up or down |
| digits | 0–9 | tune by channel number | jump to that channel |
| guide, info, home | G, I, H | | |
| red, green, yellow, blue | R, E, Y, B | green: favourite | red: watch or reminder · green: favourite · yellow / blue: ±24 hours |
| subtitles | C | toggle subtitles (only when the player supports them) | |
| audio-description | A | toggle audio description (only when the player supports it) | |

Host apps send these commands directly with
`window.__dvbzigTVRemote({ type: 'guide' })` or
`window.__dvbzigTVRemote({ type: 'digit', value: '7' })`. The full list is in
`web/tv/src/lib/remote.ts`.

## Why a host app

DVBZig serves raw broadcast MPEG-TS: MPEG-2 or H.264 video, with MPEG-1
Layer II, AAC or AC-3 audio. Browsers cannot play that in a `<video>` element.
So the web UI never decodes anything. A host app injects `window.dvbzigTV`
before the page loads, plays the stream with the platform's own player and
draws the video behind a transparent web view.

The bridge (protocol version 1) is described in
[`desktop/linux/README.md`](../desktop/linux/README.md). In short:

- `play`, `stop` and `subscribe` are required.
- `setVideoRect({ x, y, width, height, visible })` takes CSS pixels. The UI
  sends the full window for live TV and the mini TV's box on every other
  page. Behind the mini TV the page's backdrop is cut away, so the picture
  shows through.
- `setSubtitles(enabled)` is optional. Report `capabilities.subtitles: true`
  if it is implemented.
- `setAudioDescription(enabled)` is optional. Report
  `capabilities.audioTracks: true` if it is implemented.
- Without a host, an ordinary browser plays live TV itself (see the top of
  this page).

- `appUpdates` (`check`, `install`, `setAutomatic`, `subscribe`) is optional,
  for a host that can update itself. The types are in
  `web/tv/src/lib/player.ts`.
- `openHostSettings()` and `signedIn()` are optional, for a host with its own
  server screen: the UI calls `signedIn()` once a viewer is signed in and can
  watch. `capabilities.remote.keyboard` (for example `'Press OK to type'`)
  tells the sign-in form how the on-screen keyboard opens.

A host must open `streamUrl` exactly as given, including its query, which lets
the UI find out that an administrator ended the stream and show their message.
Report `ended` or `error` when a stream stops; the UI does the rest.

## Android TV host

`android/` is the Android TV host (Java, Media3 ExoPlayer under a WebView).
Build it with `npm run build:tv` in `web/`, then `./gradlew assembleDebug` in
`android/` (see DEVELOPMENT.md).

- **Layout:** one `Activity` holding a `PlayerView` with no controls, and over
  it a transparent `WebView` showing `<server>/tv/`. The UI's files come from
  a copy bundled in the APK, so the app always matches its own bridge; the
  page keeps the server's origin, so `/api`, the session cookie and stream
  URLs work unchanged.
- **Bridge:** `window.dvbzigTV` is injected at document start, scoped to the
  paired server's origin. Only that origin's page can drive the player, and
  only streams from that origin under `/api/v1/channels/` are played.
- **Video rectangle:** `setVideoRect` converts CSS pixels to device pixels
  and moves the `PlayerView`.
- **Remote:** GUIDE, INFO, MENU, the colour keys, CH+/CH−, CAPTIONS and the
  media keys become remote commands; the D-pad, OK and digits stay ordinary
  key events. The Shield remote has no GUIDE or HOME key, so holding OK opens
  the guide and holding BACK opens Home. OK in a text box opens Android's
  on-screen keyboard (the page focusing a box never does), and the sign-in
  form says so.
- **Playback:** raw MPEG-TS through `ProgressiveMediaSource`, with
  `FLAG_ALLOW_NON_IDR_KEYFRAMES` and `FLAG_DETECT_ACCESS_UNITS` and a short
  buffer for quick channel changes. Platform decoders come first, with
  Media3's FFmpeg extension for MPEG-1 Layer II and anything else missing.
- **Refresh rate:** the app measures each channel's frame rate from its
  picture timestamps and asks Android for a display mode at the same
  resolution whose refresh rate is a whole multiple of it, at least 47 Hz:
  50 Hz for Freeview on a TV left at 59.94 Hz. The resolution never changes,
  so the UI stays sharp. The rate is remembered, so later the switch happens
  while the app opens, not after the first channel starts; Android puts the
  display back when the app leaves the screen.
- **Audio description:** the extractor marks described tracks (ISO 639
  audio_type 3, or a supplementary_audio_descriptor) and notes the fade
  level in each description packet. While description is on, an extra
  renderer decodes that track into a mixer, and the main sound's sink mixes
  it in by timestamp, dipping the main sound by the fade level (`AdMixer`,
  `AudioDescription`). A complete-mix track is mixed the same way with the
  main sound fully down. The description renderer is never the clock and
  never holds up playback; if it fails, the programme plays on without it.
- **Choosing the server** is two steps. Step 1 is the app's own screen: the
  DVBZig servers SSDP finds, as cards, or a typed address, checked with
  `/api/v1/me` before going on. Step 2 is the TV UI's sign-in, loaded as
  `/tv/?pairing=1`, where BACK returns to step 1. The server becomes the
  default only when the page calls `signedIn()` on the bridge; from then on
  the app opens straight to TV. Step 1 also opens from Settings → DVBZig
  server, from the sign-in form, and from the "Cannot connect" screen;
  backing out of it keeps the old default.

### When DVBZig is not answering

The TV UI tells a server that is down apart from one that wants a sign-in:

- At start-up it shows **Cannot connect to DVBZig** with the address, rather
  than the sign-in form, and tries again by itself (after 3, 5, 10, 20, then
  every 30 seconds), at once when the network comes back or the app returns
  to the screen, or when **Try again now** is chosen. In the app,
  **Change server** opens the server screen.
- If the connection drops while watching, live TV shows **No connection**
  instead of **No picture**, keeps trying, and tunes the same channel again
  when DVBZig is back. Other pages show a message.
- A proxy in front of DVBZig answering 502–504 counts as DVBZig being down.
- The app's own messages name the cause where they can: nothing listening
  on the port, an address the TV cannot reach, an unknown name, a name
  missing from `DVBZIG_ALLOWED_HOSTS`, or a TV outside
  `DVBZIG_TRUSTED_NETWORKS` (streams only). For a refused stream they use
  DVBZig's own reason: every tuner busy, no signal lock, or a channel that
  needs a rescan.
- If Android stops the WebView's renderer to free memory, the app loads the
  UI again instead of closing.

### Updates

The Android app in `android/` updates itself from this project's GitHub
releases, not from the DVBZig server:

- About 20 seconds after it starts, and daily while it runs, it fetches
  `dvbzig-tv.json` from the newest release. Nothing about the viewer is sent.
- A newer APK is downloaded and checked: SHA-256, package name, version, and
  the same signing key as the installed app. Android checks the signature again.
- On Android 11 and older, the TV UI offers the update and Android asks to
  confirm it. The first time, Android also asks to allow DVBZig TV to install
  apps, and may close the app when you do; open it again and choose the update
  in Settings → App version.
- On Android 12 and newer, once the app has updated itself the first time,
  later updates install without asking shortly after you leave the app.
- Settings → Automatic updates turns this off; Settings → App version checks by
  hand.

Only an APK signed with the release key updates itself. A debug build, or one
built without the key, says so under App version. To move from one of those to
a release, remove the app and install the release's `dvbzig-tv.apk` once.

To try updates with a debug build, build two versions with
`./gradlew assembleDebug -PupdateManifest=http://<address>/dvbzig-tv.json`,
install the older and serve the newer with a matching manifest:

```json
{"versionCode": 49999, "versionName": "0.4.99", "minSdk": 24, "apk": "app-debug.apk", "sha256": "…", "size": 12345}
```

## Developing

- `cd web && npm run dev:tv` serves the UI on port 5174 and proxies the API
  to `VITE_API_TARGET` (default `http://127.0.0.1:6565`).
- `npm run build:tv` writes `web/dist/tv`, which DVBZig serves at `/tv/`. It
  needs `zig build wasm` to have been run first (see DEVELOPMENT.md).
- To try the host-only screens in a desktop browser, define a fake
  `window.dvbzigTV` before the page loads, for example with a browser
  extension or Playwright's `addInitScript`. Its `setVideoRect` can move an
  `<img>` behind the page to stand in for the picture.
