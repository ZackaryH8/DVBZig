import { MINUTE } from '../../../src/lib/guide-grid';

const weekdays = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];
const longWeekdays = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'];

/// "7.00pm" in the receiver's own clock style, or "19:00" when 24-hour is on.
export function tvTime(at: number, clock24 = false) {
	const date = new Date(at);
	const hours = date.getHours();
	const minutes = String(date.getMinutes()).padStart(2, '0');
	if (clock24) return `${String(hours).padStart(2, '0')}:${minutes}`;
	return `${hours % 12 || 12}.${minutes}${hours < 12 ? 'am' : 'pm'}`;
}

/// "Fri 28/11"
export function tvDate(at: number) {
	const date = new Date(at);
	return `${weekdays[date.getDay()]} ${String(date.getDate()).padStart(2, '0')}/${String(date.getMonth() + 1).padStart(2, '0')}`;
}

const dayStart = (at: number) => {
	const date = new Date(at);
	date.setHours(0, 0, 0, 0);
	return date.getTime();
};

/// "Today", "Tomorrow", "Wednesday" for this week, else "Fri 28/11".
export function dayName(at: number, now: number) {
	const days = Math.round((dayStart(at) - dayStart(now)) / (24 * 60 * MINUTE));
	if (days === 0) return 'Today';
	if (days === 1) return 'Tomorrow';
	if (days === -1) return 'Yesterday';
	if (days > 1 && days < 7) return longWeekdays[new Date(at).getDay()];
	return tvDate(at);
}

export function minutesLabel(ms: number) {
	const minutes = Math.max(0, Math.round(ms / MINUTE));
	if (minutes < 60) return `${minutes} min${minutes === 1 ? '' : 's'}`;
	const hours = Math.floor(minutes / 60);
	const rest = minutes % 60;
	return rest ? `${hours} hr ${rest} min${rest === 1 ? '' : 's'}` : `${hours} hr${hours === 1 ? '' : 's'}`;
}
