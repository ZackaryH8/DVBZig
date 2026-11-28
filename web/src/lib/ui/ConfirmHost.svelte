<script lang="ts">
  import { confirmation } from '../stores/toasts.svelte';
  import Dialog from './Dialog.svelte';

  let open = $state(false);
  $effect(() => {
    open = confirmation.request !== null;
  });

  function finish(confirmed: boolean) {
    const request = confirmation.request;
    confirmation.request = null;
    open = false;
    request?.resolve(confirmed);
  }
</script>

{#if confirmation.request}
  <Dialog bind:open title={confirmation.request.title} size="sm" onclose={() => finish(false)}>
    <p class="secondary">{confirmation.request.body}</p>
    {#snippet footer()}
      <button class="btn" onclick={() => finish(false)}>Cancel</button>
      <button class="btn {confirmation.request?.danger ? 'btn-danger solid' : 'btn-primary'}" onclick={() => finish(true)}>{confirmation.request?.confirmLabel}</button>
    {/snippet}
  </Dialog>
{/if}
