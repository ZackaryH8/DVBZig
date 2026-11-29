# DVBZig TV Linux host bridge

`web/tv` is the receiver-style user interface. It deliberately does not use an
HTML `<video>` element: DVBZig serves raw DVB MPEG-TS and the desktop host is
responsible for playing it with the system-native media stack.

Before it loads `http://<dvbzig-host>:6565/tv/`, a Linux desktop host injects
this object into its web view:

```ts
window.dvbzigTV = {
  protocolVersion: 1,
  capabilities: {
    platform: 'linux-desktop',
    videoPlane: { present: true, positionable: true, background: true },
    pip: true,
    audioTracks: true,
    subtitles: true,
  },
  play: async ({ channelId, channelName, streamUrl }) => { /* native player */ },
  stop: async () => { /* native player */ },
  setVideoRect: async ({ x, y, width, height, visible }) => { /* video plane */ },
  subscribe: (listener) => { /* return unsubscribe function */ },
};
```

The host reports `idle`, `tuning`, `playing`, `buffering`, `paused`, `ended`,
or `error` events through `subscribe`. Errors use `{ message, code? }`.

A host that can switch subtitles may also provide `setSubtitles(enabled)` and
report `capabilities.subtitles: true`; the UI shows the setting as unavailable otherwise.
The TV UI's screens, keys and the planned Android TV host are described in
[`docs/TV_APP.md`](../../docs/TV_APP.md).

An embedded host can send its remote mapping to the UI without synthesising a
keyboard event:

```js
window.__dvbzigTVRemote({ type: 'guide' });
window.__dvbzigTVRemote({ type: 'digit', value: '1' });
```

For Linux, `dvbzig-tv-linux.py` is the first reference host. It combines a
WebKitGTK UI with GStreamer's native `gtksink` player and loads the TV UI from
the paired DVBZig origin. It must not proxy, remux, or transcode the DVBZig
stream. Install its listed GTK/WebKit/GStreamer dependencies, then run it
yourself with `python3 desktop/linux/dvbzig-tv-linux.py --url http://HOST:6565/tv/`.

To try UI changes with the real player before they are in a release, run
`desktop/linux/run-dev.sh`. It starts the TV dev server from `web/` (port
5174, proxying to `DVBZIG`, default `http://127.0.0.1:6565`) and opens this
host in a window pointed at it; add `--fullscreen` for a TV-like run.

`setVideoRect` is active in the Linux host, not just a compatibility stub.
The host puts `gtksink` in a GTK fixed layer behind WebKit and moves/resizes it
using the supplied CSS-pixel rectangle. It clips a rectangle to the current
web-view bounds; `{ visible: false }`, zero area, or an entirely off-screen
rectangle hides the native surface. The UI should send a full-window rectangle
for normal live TV and a smaller rectangle for guide PiP, then re-send it when
its layout changes.

An Enigma2/Zgemma host implements the same object, but routes `play` and
`setVideoRect` to the receiver's own navigation and hardware video-plane APIs.
