<script lang="ts">
	/// A full-screen message for when there is nothing to watch yet: no
	/// connection, no channels, an account still to finish. Its choices are
	/// driven by remote commands, like every other page.
	import type { AlertAction } from '../lib/receiver.svelte';
	import type { RemoteCommand } from '../lib/remote';
	import TopBar from './TopBar.svelte';

	interface Props {
		title: string;
		heading?: string;
		body: string;
		/// A quieter line under the message, such as a retry countdown.
		status?: string;
		actions?: AlertAction[];
	}

	let { title, heading = '', body, status = '', actions = [] }: Props = $props();
	let index = $state(0);

	// A different notice starts on its first choice. Keyed on the heading's
	// value, not the prop: the parent hands over a fresh object every second
	// while a retry counts down, and reading `heading` directly would re-run
	// this on each tick and snap the choice back to the first button.
	const shown = $derived(heading);
	$effect(() => {
		void shown;
		index = 0;
	});

	export function handle(command: RemoteCommand) {
		if (!actions.length) return;
		if (command.type === 'up' || command.type === 'left') index = Math.max(0, index - 1);
		else if (command.type === 'down' || command.type === 'right') index = Math.min(actions.length - 1, index + 1);
		else if (command.type === 'select') actions[Math.min(index, actions.length - 1)]?.run();
	}
</script>

<div class="rx-backdrop"></div>
<TopBar {title} />
<div class="notice" role="status">
	{#if heading}<h1>{heading}</h1>{/if}
	<p>{body}</p>
	{#if status}<p class="status">{status}</p>{/if}
	{#each actions as action, i (action.label)}
		<button class="rx-row" class:chosen={i === Math.min(index, actions.length - 1)} onclick={() => action.run()}><span class="grow">{action.label}</span></button>
	{/each}
</div>

<style>
	.notice { position: absolute; left: 22cqw; right: 22cqw; top: 26cqh; padding: 3.5cqh 3cqw; border: 1px solid var(--rx-line); background: linear-gradient(180deg, #1564b8f2, #0a3f87f2); box-shadow: 0 2cqh 6cqh #0008; }
	h1 { margin: 0 0 1.5cqh; font-size: 3.4cqh; font-weight: 600; }
	p { margin: 0 0 2.5cqh; font-size: 2.5cqh; line-height: 1.45; }
	.status { margin-top: -1cqh; color: var(--rx-soft); font-size: 2.2cqh; }
</style>
