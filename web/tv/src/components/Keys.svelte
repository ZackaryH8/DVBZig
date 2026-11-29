<script lang="ts" module>
	export interface Key {
		colour: 'red' | 'green' | 'yellow' | 'blue';
		label: string;
		run: () => void;
	}
</script>

<script lang="ts">
	let { keys, hint = '' }: { keys: Key[]; hint?: string } = $props();
</script>

<footer class="keys">
	{#if hint}<span class="hint" class:below={keys.length >= 3}>{hint}</span>{/if}
	{#each keys as key (key.colour)}
		<button onclick={key.run}><i class="rx-dot {key.colour}"></i>{key.label}</button>
	{/each}
</footer>

<style>
	.keys {
		position: absolute;
		left: var(--rx-margin);
		right: var(--rx-right);
		bottom: 5.4cqh;
		display: flex;
		align-items: center;
		gap: 3.4cqw;
		height: 4.4cqh;
	}
	button {
		display: flex;
		align-items: center;
		gap: 0.6cqw;
		padding: 0;
		border: 0;
		background: none;
		color: var(--rx-title);
		font-size: 3cqh;
		white-space: nowrap;
	}
	button:hover { color: #fff; }
	.hint { color: var(--rx-title); font-size: 3cqh; white-space: nowrap; margin-right: auto; }
	/* With a full set of keys the hint drops to its own line underneath. */
	.hint.below { position: absolute; left: 0; top: 4.6cqh; color: #fff; }
</style>
