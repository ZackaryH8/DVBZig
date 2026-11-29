#!/usr/bin/env python3
"""DVBZig TV's Linux desktop reference host.

The UI is the web application served at /tv/.  Playback remains native: this
host uses GStreamer's GTK video sink for the raw MPEG-TS stream and exposes the
small window.dvbzigTV bridge consumed by web/tv/src/lib/player.ts.

It is intentionally a user-launched desktop application.  It never starts,
stops, or proxies DVBZig itself.
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from dataclasses import dataclass
from typing import Any
from urllib.parse import urlsplit


def dependencies() -> tuple[Any, Any, Any, Any]:
    """Load GI modules late so --help remains useful on a minimal system."""
    try:
        import gi

        # Pin Gdk too: on a system with GTK 4 installed, an unpinned Gdk
        # import picks 4.0 and then clashes with Gtk 3.0.
        gi.require_version("Gdk", "3.0")
        gi.require_version("Gtk", "3.0")
        gi.require_version("Gst", "1.0")
        try:
            gi.require_version("WebKit2", "4.1")
        except ValueError:
            gi.require_version("WebKit2", "4.0")
        from gi.repository import Gdk, Gst, Gtk, WebKit2

        return Gdk, Gst, Gtk, WebKit2
    except (ImportError, ValueError) as error:
        print(
            "DVBZig TV needs GTK 3, WebKitGTK and GStreamer GI bindings.\n"
            "On Ubuntu/Debian install: python3-gi gir1.2-gtk-3.0 "
            "gir1.2-webkit2-4.1 gstreamer1.0-gtk3 "
            "gstreamer1.0-plugins-base gstreamer1.0-plugins-good\n"
            f"Missing dependency: {error}",
            file=sys.stderr,
        )
        raise SystemExit(2) from error


BRIDGE_SCRIPT = r"""
(() => {
  const listeners = new Set();
  const post = (message) => window.webkit.messageHandlers.dvbzigTV.postMessage(JSON.stringify(message));
  const markNative = () => document.documentElement.classList.add('dvbzig-native-video');
  if (document.documentElement) markNative();
  else document.addEventListener('DOMContentLoaded', markNative, { once: true });

  window.__dvbzigTVEvent = (event) => {
    for (const listener of listeners) listener(event);
  };
  window.__dvbzigTVRemote = (command) => {
    window.dispatchEvent(new CustomEvent('dvbzig-tv-remote', { detail: command }));
  };
  window.dvbzigTV = {
    protocolVersion: 1,
    capabilities: {
      platform: 'linux-desktop',
      videoPlane: { present: true, positionable: true, background: true },
      pip: true,
      audioTracks: false,
      subtitles: false,
    },
    play: (request) => { post({ type: 'play', request }); return Promise.resolve(); },
    stop: () => { post({ type: 'stop' }); return Promise.resolve(); },
    setVideoRect: (rect) => { post({ type: 'video-rect', rect }); return Promise.resolve(); },
    subscribe: (listener) => { listeners.add(listener); return () => listeners.delete(listener); },
  };
})();
"""


@dataclass(frozen=True)
class HostConfig:
    ui_url: str
    fullscreen: bool

    @property
    def origin(self) -> tuple[str, str]:
        parsed = urlsplit(self.ui_url)
        return parsed.scheme, parsed.netloc


@dataclass(frozen=True)
class VideoRect:
    """A CSS-pixel rectangle requested by the web UI for the native plane."""

    x: float
    y: float
    width: float
    height: float
    visible: bool


class LinuxTVHost:
    def __init__(self, config: HostConfig) -> None:
        self.config = config
        self.Gdk, self.Gst, self.Gtk, self.WebKit2 = dependencies()
        self.Gst.init(None)
        self.current_request: dict[str, str] | None = None
        self.fullscreen = config.fullscreen
        self.requested_video_rect: VideoRect | None = None

        self.player = self.Gst.ElementFactory.make("playbin", "dvbzig-tv-player")
        self.video_sink = self.Gst.ElementFactory.make("gtksink", "dvbzig-tv-video")
        if self.player is None or self.video_sink is None:
            raise RuntimeError(
                "GStreamer gtksink is unavailable. Install gstreamer1.0-gtk3; "
                "the Linux host needs it to embed the native video plane."
            )
        self.player.set_property("video-sink", self.video_sink)
        self.video_widget = self.video_sink.get_property("widget")

        self.window = self.Gtk.Window(title="DVBZig TV")
        self.window.set_default_size(1280, 720)
        self.window.connect("destroy", self._on_destroy)
        self.window.connect("key-press-event", self._on_key_press)
        if self.fullscreen:
            self.window.fullscreen()

        overlay = self.Gtk.Overlay()
        # Keep the video surface in a fixed coordinate space beneath the web
        # UI. Gtk.Fixed lets the guide move and resize the native gtksink
        # widget, which is the desktop equivalent of an Enigma2 video plane.
        self.video_stage = self.Gtk.Fixed()
        self.video_stage.set_hexpand(True)
        self.video_stage.set_vexpand(True)
        self.video_stage.connect("size-allocate", self._on_video_stage_resize)
        self.video_stage.put(self.video_widget, 0, 0)
        # Do not reveal a full-window black surface before the UI explicitly
        # supplies its first live-TV or PiP rectangle.
        self.video_widget.set_no_show_all(True)
        self.video_widget.hide()
        overlay.add(self.video_stage)
        self.content_manager = self.WebKit2.UserContentManager()
        self.content_manager.connect("script-message-received::dvbzigTV", self._on_bridge_message)
        if not self.content_manager.register_script_message_handler("dvbzigTV"):
            raise RuntimeError("Could not register the DVBZig TV web bridge.")
        self.content_manager.add_script(
            self.WebKit2.UserScript.new(
                BRIDGE_SCRIPT,
                self.WebKit2.UserContentInjectedFrames.ALL_FRAMES,
                self.WebKit2.UserScriptInjectionTime.START,
                [],
                [],
            )
        )
        self.webview = self.WebKit2.WebView.new_with_user_content_manager(self.content_manager)
        self.webview.set_hexpand(True)
        self.webview.set_vexpand(True)
        # The native video remains behind the web UI. The bundled CSS switches
        # to transparent only when this host bridge is present.
        if hasattr(self.webview, "set_background_color"):
            transparent = self.Gdk.RGBA()
            transparent.red = transparent.green = transparent.blue = transparent.alpha = 0.0
            self.webview.set_background_color(transparent)
        overlay.add_overlay(self.webview)
        self.window.add(overlay)

        bus = self.player.get_bus()
        bus.add_signal_watch()
        bus.connect("message", self._on_bus_message)

    def _emit(self, state: str, error: str | None = None) -> None:
        payload: dict[str, Any] = {"state": state}
        if self.current_request:
            payload["request"] = self.current_request
        if error:
            payload["error"] = {"message": error}
        script = f"window.__dvbzigTVEvent?.({json.dumps(payload)});"
        # The page can reload while GStreamer reports a late state transition.
        # WebKit simply ignores a script with no current document in that case.
        self.webview.run_javascript(script, None, None, None)

    def _on_bus_message(self, _: Any, message: Any) -> None:
        if message.type == self.Gst.MessageType.ERROR:
            error, _debug = message.parse_error()
            self.player.set_state(self.Gst.State.NULL)
            self.requested_video_rect = None
            self._hide_video_plane()
            self._emit("error", error.message)
            return
        if message.type == self.Gst.MessageType.EOS:
            self.requested_video_rect = None
            self._hide_video_plane()
            self._emit("ended")
            return
        if message.type == self.Gst.MessageType.BUFFERING:
            percent = message.parse_buffering()
            self._emit("buffering" if percent < 100 else "playing")
            return
        if message.type != self.Gst.MessageType.STATE_CHANGED or message.src != self.player:
            return
        _old, new, _pending = message.parse_state_changed()
        states = {
            self.Gst.State.NULL: "idle",
            self.Gst.State.READY: "idle",
            self.Gst.State.PAUSED: "paused",
            self.Gst.State.PLAYING: "playing",
        }
        if new in states:
            self._emit(states[new])

    def _allowed_stream(self, url: object) -> bool:
        if not isinstance(url, str):
            return False
        parsed = urlsplit(url)
        return (parsed.scheme, parsed.netloc) == self.config.origin and parsed.path.startswith("/api/v1/channels/")

    @staticmethod
    def _finite_number(value: object) -> float | None:
        # bool is an int subclass, but it is never a sensible rectangle value.
        if isinstance(value, bool) or not isinstance(value, (int, float)):
            return None
        number = float(value)
        return number if math.isfinite(number) else None

    def _parse_video_rect(self, value: object) -> VideoRect | None:
        if not isinstance(value, dict):
            return None
        x = self._finite_number(value.get("x"))
        y = self._finite_number(value.get("y"))
        width = self._finite_number(value.get("width"))
        height = self._finite_number(value.get("height"))
        visible = value.get("visible")
        if any(number is None for number in (x, y, width, height)) or not isinstance(visible, bool):
            return None
        # A negative extent is invalid rather than being interpreted as a
        # direction. Zero-sized planes simply remain hidden after clamping.
        if width < 0 or height < 0:
            return None
        return VideoRect(x=x, y=y, width=width, height=height, visible=visible)

    def _hide_video_plane(self) -> None:
        self.video_widget.hide()

    def _apply_video_rect(self) -> None:
        rect = self.requested_video_rect
        if rect is None or not rect.visible:
            self._hide_video_plane()
            return

        allocation = self.video_stage.get_allocation()
        stage_width = max(0, allocation.width)
        stage_height = max(0, allocation.height)
        # The first bridge call can arrive while the window is being mapped.
        # Keep the requested rect and retry after Gtk allocates the stage.
        if stage_width == 0 or stage_height == 0:
            return

        # Clip both edges rather than merely moving negative origins to zero:
        # a partially off-screen PiP keeps its visible size correct. UI rects
        # are CSS pixels and map 1:1 to the WebKitGTK/GTK logical viewport.
        left = min(float(stage_width), max(0.0, rect.x))
        top = min(float(stage_height), max(0.0, rect.y))
        right = min(float(stage_width), max(0.0, rect.x + rect.width))
        bottom = min(float(stage_height), max(0.0, rect.y + rect.height))
        x = int(math.floor(left))
        y = int(math.floor(top))
        width = int(math.ceil(right)) - x
        height = int(math.ceil(bottom)) - y
        if width <= 0 or height <= 0:
            self._hide_video_plane()
            return

        self.video_stage.move(self.video_widget, x, y)
        self.video_widget.set_size_request(width, height)
        self.video_widget.show()

    def _on_video_stage_resize(self, _: Any, _allocation: Any) -> None:
        self._apply_video_rect()

    def _on_bridge_message(self, _: Any, result: Any) -> None:
        try:
            message = json.loads(result.get_js_value().to_string())
        except (AttributeError, TypeError, ValueError, json.JSONDecodeError):
            self._emit("error", "The TV host received an invalid web-player command.")
            return
        command = message.get("type") if isinstance(message, dict) else None
        if command == "play":
            request = message.get("request")
            if not isinstance(request, dict) or not self._allowed_stream(request.get("streamUrl")):
                self._emit("error", "The Linux host refused a stream outside its paired DVBZig receiver.")
                return
            self.current_request = {
                "channelId": str(request.get("channelId", "")),
                "channelName": str(request.get("channelName", "")),
                "streamUrl": str(request["streamUrl"]),
            }
            self._emit("tuning")
            self.player.set_state(self.Gst.State.NULL)
            self.player.set_property("uri", self.current_request["streamUrl"])
            if self.player.set_state(self.Gst.State.PLAYING) == self.Gst.StateChangeReturn.FAILURE:
                self._emit("error", "The Linux system player could not start this stream.")
            return
        if command == "stop":
            self.player.set_state(self.Gst.State.NULL)
            self.requested_video_rect = None
            self._hide_video_plane()
            return
        if command == "video-rect":
            rect = self._parse_video_rect(message.get("rect"))
            if rect is None:
                self.requested_video_rect = None
                self._hide_video_plane()
                self._emit("error", "The TV host received an invalid video rectangle.")
                return
            self.requested_video_rect = rect
            self._apply_video_rect()
            return
        self._emit("error", "The TV host received an unknown player command.")

    def _on_key_press(self, _: Any, event: Any) -> bool:
        # F11 is a desktop convenience, not part of the shared remote mapping.
        if event.keyval == self.Gdk.KEY_F11:
            self.fullscreen = not self.fullscreen
            self.window.fullscreen() if self.fullscreen else self.window.unfullscreen()
            return True
        return False

    def _on_destroy(self, _: Any) -> None:
        self.player.set_state(self.Gst.State.NULL)
        self.Gtk.main_quit()

    def run(self) -> None:
        self.window.show_all()
        self.webview.load_uri(self.config.ui_url)
        self.Gtk.main()


def parse_args() -> HostConfig:
    parser = argparse.ArgumentParser(description="Run DVBZig TV in a Linux native-player host.")
    parser.add_argument(
        "--url",
        default="http://127.0.0.1:6565/tv/",
        help="paired DVBZig TV URL (default: %(default)s)",
    )
    parser.add_argument("--windowed", action="store_true", help="start in a normal desktop window")
    args = parser.parse_args()
    parsed = urlsplit(args.url)
    if (
        parsed.scheme not in {"http", "https"}
        or not parsed.netloc
        or (parsed.path != "/tv" and not parsed.path.startswith("/tv/"))
    ):
        parser.error("--url must be an http(s) DVBZig /tv/ URL")
    return HostConfig(ui_url=args.url, fullscreen=not args.windowed)


if __name__ == "__main__":
    try:
        LinuxTVHost(parse_args()).run()
    except RuntimeError as error:
        print(f"DVBZig TV host: {error}", file=sys.stderr)
        raise SystemExit(2) from error
