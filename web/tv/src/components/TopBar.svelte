<script lang="ts">
	import { clock, rx } from '../lib/receiver.svelte';
	import { tvDate } from '../lib/time';

	let { title }: { title: string } = $props();
</script>

<header class="rx-top">
	<span class="rx-top-title">{title}</span>
	<span class="rx-mark" aria-label="DVBZig TV">DVBZig<span>TV</span></span>
	<time class="rx-clock">{clock(rx.now)} {tvDate(rx.now)}</time>
</header>
