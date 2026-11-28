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
	{#each keys as key (key.colour)}
		<button onclick={key.run}><i class="rx-dot {key.colour}"></i>{key.label}</button>
	{/each}
	{#if hint}<span class="hint">{hint}</span>{/if}
</footer>

<style>
	.keys {
		position: absolute;
		inset: auto 0 0;
		display: flex;
		align-items: center;
		gap: 3.6cqw;
		height: 7.2cqh;
		padding: 0 var(--rx-right) 0 var(--rx-margin);
		border-top: 1px solid #6fa8e855;
		background: linear-gradient(180deg, #0b4f9d55, #052d6d55);
	}
	button {
		display: flex;
		align-items: center;
		gap: 0.9cqw;
		padding: 0;
		border: 0;
		background: none;
		font-size: 2.6cqh;
		white-space: nowrap;
	}
	button:hover { color: var(--rx-yellow); }
	.hint { margin-left: auto; color: var(--rx-soft); font-size: 1.8cqh; white-space: nowrap; }
</style>
