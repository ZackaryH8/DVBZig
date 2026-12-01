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

**Standard** is DVBZig's own and imitates no receiver:
- neutral charcoal, with a near-white block for whatever has focus and blue
  for progress;
- Home sits over the full-screen picture: sections along the top and a shelf
  of channels that are on now along the bottom;
- list pages keep the picture and details in a sidebar on the right;
- the guide shows two hours, with the part already shown of each current
  programme filled in.

**Slyk** (the default) follows the classic British satellite-box guide:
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

A host must open `streamUrl` exactly as given, including its query, which lets
the UI find out that an administrator ended the stream and show their message.
Report `ended` or `error` when a stream stops; the UI does the rest.

## Android TV host

There is no Android host in the repository yet. The intended shape:

- **Layout:** one `Activity` with a `FrameLayout` holding a Media3 (ExoPlayer)
  `PlayerView` with `useController = false`, and on top of it a `WebView` with
  a transparent background that loads `http://<server>:6565/tv/`. The web UI
  is the skin, so no ExoPlayer controls are shown.
- **Bridge:** inject the `window.dvbzigTV` script with
  `WebViewCompat.addDocumentStartJavaScript` and receive calls through
  `WebViewCompat.addWebMessageListener`, or `@JavascriptInterface`. Send
  player events back with `evaluateJavascript("window.__dvbzigTVEvent(…)")`,
  as the Linux host does.
- **Video rectangle:** in `setVideoRect`, multiply CSS pixels by the
  WebView's density and apply them as the `PlayerView`'s layout params.
- **Remote:** in `dispatchKeyEvent`, map these key codes to
  `window.__dvbzigTVRemote(...)`:
  - `KEYCODE_GUIDE`, `KEYCODE_INFO`, `KEYCODE_MENU`;
  - `KEYCODE_PROG_RED`, `KEYCODE_PROG_GREEN`, `KEYCODE_PROG_YELLOW`,
    `KEYCODE_PROG_BLUE`;
  - `KEYCODE_CHANNEL_UP`, `KEYCODE_CHANNEL_DOWN`;
  - `KEYCODE_CAPTIONS`;
  - `KEYCODE_BACK`.

  Let the D-pad and digit keys reach the WebView as ordinary key events.
- **Playback:**
  - Use `ProgressiveMediaSource` with `DefaultExtractorsFactory`.
  - Set TS flags `FLAG_ALLOW_NON_IDR_KEYFRAMES` and
    `FLAG_DETECT_ACCESS_UNITS`, so playback can start on the keyframe DVBZig
    primes the stream with.
  - Use a short `DefaultLoadControl` buffer for fast channel changes.
- **Audio:** standard-definition channels use MPEG-1 Layer II audio. Not
  every Android TV device decodes it, so bundle Media3's FFmpeg decoder
  extension as a fallback.
- **Subtitles:** Media3 decodes DVB bitmap subtitles. `setSubtitles` maps to
  enabling or disabling the text track in `TrackSelectionParameters`.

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
