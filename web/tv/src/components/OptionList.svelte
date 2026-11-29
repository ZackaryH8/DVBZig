<script lang="ts" module>
	export interface Option {
		label: string;
		side?: string;
		/// Extra cells after the label, each its own box (like the Planner's
		/// rating, status and channel columns). Widths come from `columns`.
		cells?: string[];
		dim?: boolean;
		run: () => void;
	}
</script>

<script lang="ts">
	/// A vertical list of choices with the yellow highlight. The owner keeps
	/// `index` and moves it; clicking also works.
	let {
		options,
		index = $bindable(0),
		active = true,
		visible = 8,
		columns = [],
	}: { options: Option[]; index?: number; active?: boolean; visible?: number; columns?: string[] } = $props();

	let top = $state(0);
	$effect(() => {
		if (index > options.length - 1) index = Math.max(options.length - 1, 0);
		const next = Math.min(Math.max(top, index - visible + 1), Math.max(Math.min(index, options.length - visible), 0));
		if (next !== top) top = next;
	});
</script>

<div class="list">
	{#each options.slice(top, top + visible) as option, offset (top + offset)}
		<button
			class="rx-row"
			class:chosen={active && top + offset === index}
			class:dim={option.dim}
			onclick={() => {
				if (top + offset === index) option.run();
				else index = top + offset;
			}}
		>
			<span class="grow">{option.label}</span>
			{#each option.cells ?? [] as cell, c (c)}<span class="cell" style:flex="0 0 {columns[c] ?? 'auto'}">{cell}</span>{/each}
			{#if option.side}<span class="side">{option.side}</span>{/if}
		</button>
	{/each}
	{#if options.length > visible}
		<div class="more">{top > 0 ? '▲' : ''} {index + 1} of {options.length} {top + visible < options.length ? '▼' : ''}</div>
	{/if}
</div>

<style>
	.list { margin-top: 4.6cqh; }
	.more { padding: 0.6cqh 1.2cqw; color: var(--rx-soft); font-size: 1.9cqh; text-align: right; }
</style>
