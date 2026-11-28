/// Channel-number entry: digits collect for a moment, then resolve.
export const digitEntry = $state({ digits: '' });

let timer: ReturnType<typeof setTimeout> | undefined;

export function pushDigit(digit: string, done: (value: string) => void, timeout = 1400) {
	digitEntry.digits = `${digitEntry.digits}${digit}`.slice(-4);
	if (timer) clearTimeout(timer);
	// Three digits is the longest channel number in the UK, so resolve at once.
	const wait = digitEntry.digits.length >= 3 ? 250 : timeout;
	timer = setTimeout(() => {
		const value = digitEntry.digits;
		digitEntry.digits = '';
		if (value) done(value);
	}, wait);
}
