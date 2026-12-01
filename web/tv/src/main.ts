import { mount } from 'svelte';
import '@fontsource/source-sans-3/400.css';
import '@fontsource/source-sans-3/500.css';
import '@fontsource/source-sans-3/700.css';
import './app.css';
import './theme-q.css';
import './theme-standard.css';
import TVApp from './TVApp.svelte';

const target = document.querySelector('#app');
if (!target) throw new Error('DVBZig TV could not find its application mount point.');

mount(TVApp, { target });

// The app shell can be installed on a desktop or TV launcher, but API and
// media requests deliberately remain network-only.  A stale cached guide or
// stream would be worse than no offline mode at all.
if (import.meta.env.PROD && 'serviceWorker' in navigator) {
	window.addEventListener('load', () => {
		void navigator.serviceWorker.register('/tv/sw.js', { scope: '/tv/' });
	});
}
