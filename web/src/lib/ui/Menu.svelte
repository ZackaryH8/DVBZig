<script lang="ts">
  import type { Snippet } from 'svelte';
  import Icon from './Icon.svelte';

  /// A small action menu for table rows. Items are ordinary buttons rendered
  /// by the caller; any click inside closes the menu.
  let { label = 'Actions', children }: { label?: string; children: Snippet } = $props();
  let open = $state(false);
  let root: HTMLElement | undefined = $state();

  $effect(() => {
    if (!open) return;
    const outside = (event: MouseEvent) => {
      if (root && !root.contains(event.target as Node)) open = false;
    };
    const escape = (event: KeyboardEvent) => {
      if (event.key === 'Escape') open = false;
    };
    document.addEventListener('mousedown', outside);
    document.addEventListener('keydown', escape);
    return () => {
      document.removeEventListener('mousedown', outside);
      document.removeEventListener('keydown', escape);
    };
  });
</script>

<div class="menu" bind:this={root}>
  <button class="btn btn-ghost btn-icon btn-sm" aria-label={label} aria-haspopup="menu" aria-expanded={open} onclick={() => (open = !open)}>
    <Icon name="more" />
  </button>
  {#if open}
    <div class="items" role="menu" tabindex="-1" onclick={() => (open = false)} onkeydown={() => undefined}>
      {@render children()}
    </div>
  {/if}
</div>

<style>
  .menu {
    position: relative;
    display: inline-block;
  }
  .items {
    position: absolute;
    right: 0;
    top: calc(100% + 4px);
    z-index: 30;
    min-width: 220px;
    padding: var(--space-1);
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: var(--radius);
    box-shadow: var(--shadow-lg);
    display: flex;
    flex-direction: column;
    text-align: left;
  }
  .items :global(button),
  .items :global(a) {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    width: 100%;
    padding: 8px 10px;
    border: 0;
    border-radius: var(--radius-sm);
    background: transparent;
    color: var(--text);
    font: inherit;
    font-size: 0.9rem;
    text-align: left;
    cursor: pointer;
    text-decoration: none;
  }
  .items :global(button:hover),
  .items :global(a:hover) {
    background: var(--surface-2);
  }
  .items :global(.danger) {
    color: var(--danger);
  }
  .items :global(hr) {
    border: 0;
    border-top: 1px solid var(--border);
    margin: 4px 0;
  }
</style>
