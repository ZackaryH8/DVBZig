<script lang="ts">
  import { dismiss, toasts } from '../stores/toasts.svelte';
  import Icon from './Icon.svelte';
</script>

<div class="toasts" role="status" aria-live="polite">
  {#each toasts as item (item.id)}
    <div class="toast {item.tone}">
      <Icon name={item.tone === 'danger' ? 'alert' : item.tone === 'warning' ? 'alert' : item.tone === 'success' ? 'check-circle' : 'info'} />
      <span>{item.message}</span>
      <button class="btn btn-ghost btn-icon btn-sm" aria-label="Dismiss" onclick={() => dismiss(item.id)}><Icon name="x" size={16} /></button>
    </div>
  {/each}
</div>

<style>
  .toasts {
    position: fixed;
    right: 20px;
    bottom: 20px;
    z-index: 100;
    display: flex;
    flex-direction: column;
    gap: var(--space-2);
    max-width: min(420px, calc(100vw - 40px));
  }
  .toast {
    display: flex;
    align-items: center;
    gap: var(--space-3);
    padding: var(--space-2) var(--space-2) var(--space-2) var(--space-4);
    border-radius: var(--radius);
    background: var(--surface);
    border: 1px solid var(--border);
    box-shadow: var(--shadow-lg);
    font-size: 0.92rem;
    animation: rise 160ms ease-out;
  }
  .toast span { flex: 1; }
  .toast.success :global(.icon) { color: var(--success); }
  .toast.danger :global(.icon:first-child) { color: var(--danger); }
  .toast.warning :global(.icon:first-child) { color: var(--warning); }
  .toast.accent :global(.icon:first-child), .toast.neutral :global(.icon:first-child) { color: var(--accent-text); }
  @keyframes rise {
    from { transform: translateY(8px); opacity: 0; }
  }
</style>
