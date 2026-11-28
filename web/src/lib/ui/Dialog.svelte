<script lang="ts">
  import type { Snippet } from 'svelte';
  import Icon from './Icon.svelte';

  let {
    open = $bindable(false),
    title,
    description = '',
    size = 'md',
    children,
    footer,
    onclose,
  }: {
    open?: boolean;
    title: string;
    description?: string;
    size?: 'sm' | 'md' | 'lg';
    children: Snippet;
    footer?: Snippet;
    onclose?: () => void;
  } = $props();

  let element: HTMLDialogElement | undefined = $state();

  // The native dialog traps focus, restores it on close and closes on
  // Escape, which is most of what an accessible modal needs.
  $effect(() => {
    if (!element) return;
    if (open && !element.open) element.showModal();
    if (!open && element.open) element.close();
  });

  function closed() {
    open = false;
    onclose?.();
  }
</script>

<dialog
  bind:this={element}
  class="dialog {size}"
  aria-labelledby="dialog-title"
  onclose={closed}
  onclick={(event) => {
    if (event.target === element) open = false;
  }}
>
  {#if open}
    <div class="panel">
      <header>
        <div>
          <h2 id="dialog-title">{title}</h2>
          {#if description}<p>{description}</p>{/if}
        </div>
        <button class="btn btn-ghost btn-icon btn-sm" aria-label="Close" onclick={() => (open = false)}><Icon name="x" /></button>
      </header>
      <div class="content">{@render children()}</div>
      {#if footer}<footer>{@render footer()}</footer>{/if}
    </div>
  {/if}
</dialog>

<style>
  .dialog {
    padding: 0;
    border: 0;
    background: transparent;
    width: min(560px, calc(100vw - 32px));
    max-height: calc(100vh - 48px);
    color: var(--text);
  }
  .dialog.sm { width: min(420px, calc(100vw - 32px)); }
  .dialog.lg { width: min(760px, calc(100vw - 32px)); }
  .dialog::backdrop {
    background: var(--overlay);
  }
  .panel {
    background: var(--surface);
    border: 1px solid var(--border);
    border-radius: var(--radius-lg);
    box-shadow: var(--shadow-lg);
    display: flex;
    flex-direction: column;
    max-height: calc(100vh - 48px);
  }
  header {
    display: flex;
    justify-content: space-between;
    align-items: flex-start;
    gap: var(--space-3);
    padding: var(--space-5) var(--space-5) var(--space-3);
  }
  header p {
    color: var(--text-3);
    font-size: 0.9rem;
    margin-top: 4px;
  }
  .content {
    padding: var(--space-2) var(--space-5) var(--space-5);
    overflow-y: auto;
  }
  footer {
    display: flex;
    justify-content: flex-end;
    gap: var(--space-2);
    padding: var(--space-3) var(--space-5);
    border-top: 1px solid var(--border);
    background: var(--surface-2);
    border-radius: 0 0 var(--radius-lg) var(--radius-lg);
    flex-wrap: wrap;
  }
</style>
