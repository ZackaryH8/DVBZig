<script lang="ts">
  import type { Tone } from '../format';
  let { tone = 'neutral', dot = false, title = '', children }: { tone?: Tone; dot?: boolean; title?: string; children: import('svelte').Snippet } = $props();
</script>

<span class="badge {tone === 'neutral' ? '' : tone}" title={title || undefined}>{#if dot}<span class="dot"></span>{/if}{@render children()}</span>
