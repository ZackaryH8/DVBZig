/**
 * One vocabulary for keyboards today and hardware remotes tomorrow. Platform
 * hosts (Linux, Android TV, a receiver plugin) dispatch the same commands via
 * `window.__dvbzigTVRemote(command)` without pretending their remote keys are
 * browser keyboard keys.
 */
export type RemoteCommand =
	| { type: 'digit'; value: string }
	| { type: 'up' | 'down' | 'left' | 'right' | 'select' | 'back' }
	| { type: 'guide' | 'info' | 'home' | 'channel-up' | 'channel-down' | 'subtitles' | 'audio-description' }
	| { type: 'favourite' | 'red' | 'green' | 'yellow' | 'blue' };

export const COMMAND_TYPES = [
	'up', 'down', 'left', 'right', 'select', 'back', 'guide', 'info', 'home',
	'channel-up', 'channel-down', 'subtitles', 'audio-description', 'favourite', 'red', 'green', 'yellow', 'blue',
] as const;

export function isRemoteCommand(value: unknown): value is RemoteCommand {
	if (!value || typeof value !== 'object' || !('type' in value) || typeof value.type !== 'string') return false;
	const command = value as { type: string; value?: unknown };
	if (command.type === 'digit') return typeof command.value === 'string' && /^[0-9]$/.test(command.value);
	return (COMMAND_TYPES as readonly string[]).includes(command.type);
}

export function commandFromKeyboard(event: KeyboardEvent): RemoteCommand | null {
	if (event.ctrlKey || event.altKey || event.metaKey) return null;
	if (/^[0-9]$/.test(event.key)) return { type: 'digit', value: event.key };

	switch (event.key) {
		case 'ArrowUp':
			return { type: 'up' };
		case 'ArrowDown':
			return { type: 'down' };
		case 'ArrowLeft':
			return { type: 'left' };
		case 'ArrowRight':
			return { type: 'right' };
		case 'Enter':
		case ' ':
			return { type: 'select' };
		case 'Escape':
		case 'Backspace':
		case 'BrowserBack':
		case 'GoBack':
			return { type: 'back' };
		case 'PageUp':
		case 'ChannelUp':
			return { type: 'channel-up' };
		case 'PageDown':
		case 'ChannelDown':
			return { type: 'channel-down' };
		// W3C/HbbTV key names, used by TV browsers and some WebView remotes.
		case 'Guide':
			return { type: 'guide' };
		case 'Info':
			return { type: 'info' };
		case 'ContextMenu':
		case 'Home':
			return { type: 'home' };
		case 'ClosedCaptionToggle':
		case 'Subtitle':
			return { type: 'subtitles' };
		case 'ColorF0Red':
			return { type: 'red' };
		case 'ColorF1Green':
			return { type: 'green' };
		case 'ColorF2Yellow':
			return { type: 'yellow' };
		case 'ColorF3Blue':
			return { type: 'blue' };
	}

	switch (event.key.toLowerCase()) {
		case 'g':
			return { type: 'guide' };
		case 'i':
			return { type: 'info' };
		case 'h':
		case 'm':
			return { type: 'home' };
		case 'f':
			return { type: 'favourite' };
		case 'c':
			return { type: 'subtitles' };
		case 'a':
			return { type: 'audio-description' };
		case 'r':
			return { type: 'red' };
		case 'e':
			return { type: 'green' };
		case 'y':
			return { type: 'yellow' };
		case 'b':
			return { type: 'blue' };
		default:
			return null;
	}
}
