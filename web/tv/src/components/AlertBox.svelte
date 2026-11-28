<script lang="ts">
	import type { RemoteCommand } from '../lib/remote';
	import { rx } from '../lib/receiver.svelte';

	let index = $state(0);

	// Each new pop-up starts on its own default choice.
	$effect(() => {
		index = rx.alert?.initial ?? 0;
	});

	function choose(i: number) {
		const alert = rx.alert;
		rx.alert = null;
		alert?.actions[i]?.run();
	}

	export function handle(command: RemoteCommand) {
		const alert = rx.alert;
		if (!alert) return;
		if (command.type === 'up') index = Math.max(0, index - 1);
		else if (command.type === 'down') index = Math.min(alert.actions.length - 1, index + 1);
		else if (command.type === 'select') choose(index);
		else if (command.type === 'back') choose(alert.actions.length - 1);
	}
</script>

{#if rx.alert}
	<div class="scrim">
		<div class="alert" role="alertdialog" aria-labelledby="rx-alert-title">
			<h2 id="rx-alert-title">{rx.alert.title}</h2>
			<p>{rx.alert.body}</p>
			<div class="actions">
				{#each rx.alert.actions as action, i (action.label)}
					<button class="rx-row" class:chosen={i === index} onclick={() => choose(i)}><span class="grow">{action.label}</span></button>
				{/each}
			</div>
		</div>
	</div>
{/if}

<style>
	.scrim { position: absolute; inset: 0; z-index: 20; display: grid; place-items: center; background: #00102a66; }
	.alert { width: 52cqw; border: 1px solid var(--rx-line); background: linear-gradient(180deg, #1564b8, #0a3f87); box-shadow: 0 2cqh 6cqh #000c; }
	h2 { margin: 0; padding: 1.6cqh 2cqw; font-size: 3cqh; font-weight: 700; background: linear-gradient(180deg, #2a78c8, #155fae); border-bottom: 1px solid var(--rx-line); }
	p { margin: 0; padding: 2.4cqh 2cqw; font-size: 2.6cqh; line-height: 1.45; }
	.actions { padding: 0 2cqw 2.4cqh; }
</style>
