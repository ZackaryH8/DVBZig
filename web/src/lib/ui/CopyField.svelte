<script lang="ts">
  import { copyText } from '../format';
  import Icon from './Icon.svelte';

  let { value, label = '' }: { value: string; label?: string } = $props();
  let copied = $state(false);

  async function copy() {
    await copyText(value);
    copied = true;
    setTimeout(() => (copied = false), 1600);
  }
</script>

<div class="copy">
  <code title={value}>{value}</code>
  <button class="btn btn-sm" onclick={copy} aria-label={label ? `Copy ${label}` : 'Copy'}>
    <Icon name={copied ? 'check' : 'copy'} size={15} />{copied ? 'Copied' : 'Copy'}
  </button>
</div>

<style>
  .copy {
    display: flex;
    align-items: center;
    gap: var(--space-2);
    min-width: 0;
  }
  code {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    padding: 6px 10px;
  }
</style>
