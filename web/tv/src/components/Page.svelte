<script lang="ts">
	/// The frame shared by every menu page: blue glass, top bar, an intro on the
	/// left, the mini TV on the right, a panel below and the coloured keys.
	import type { Snippet } from 'svelte';
	import Keys, { type Key } from './Keys.svelte';
	import MiniTV from './MiniTV.svelte';
	import TopBar from './TopBar.svelte';
	import { pipVideo } from '../lib/receiver.svelte';

	let {
		title,
		intro,
		children,
		keys = [],
		hint = '',
	}: { title: string; intro: Snippet; children: Snippet; keys?: Key[]; hint?: string } = $props();
</script>

<div class="rx-backdrop" class:has-hole={pipVideo}></div>
<TopBar {title} />
<section class="rx-intro" aria-live="polite">{@render intro()}</section>
<MiniTV />
<div class="rx-panel">{@render children()}</div>
<Keys {keys} {hint} />
