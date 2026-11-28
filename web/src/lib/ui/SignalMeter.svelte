<script lang="ts">
  import { cnrText, quality } from '../format';
  import type { TunerSignal } from '../signal';

  let { signal, compact = false }: { signal: TunerSignal | null | undefined; compact?: boolean } = $props();
  const q = $derived(quality(signal));
  const bars = $derived(q.level === 'good' ? 4 : q.level === 'fair' ? 3 : q.level === 'poor' ? 1 : q.level === 'unknown' && signal?.locked ? 3 : 0);
  const detail = $derived(
    signal?.locked
      ? [signal.strength_percent !== null ? `${signal.strength_percent}% strength` : '', signal.cnr_db_milli !== null || signal.cnr_percent !== null ? `${cnrText(signal)} signal-to-noise` : ''].filter(Boolean).join(' · ')
      : 'Not locked to a signal',
  );
</script>

<span class="meter {q.tone}" title={detail}>
  <span class="bars" aria-hidden="true">
    {#each [1, 2, 3, 4] as level}<i class:on={level <= bars} style="height: {4 + level * 3}px"></i>{/each}
  </span>
  <span class="label">{q.label}</span>
  {#if !compact && signal?.locked && detail}<span class="detail">{detail}</span>{/if}
</span>

<style>
  .meter {
    display: inline-flex;
    align-items: center;
    gap: var(--space-2);
    font-size: 0.88rem;
  }
  .bars {
    display: inline-flex;
    align-items: flex-end;
    gap: 2px;
    height: 16px;
  }
  .bars i {
    width: 4px;
    border-radius: 1px;
    background: var(--surface-3);
  }
  .success .bars i.on { background: var(--success); }
  .warning .bars i.on { background: var(--warning); }
  .danger .bars i.on { background: var(--danger); }
  .neutral .bars i.on { background: var(--text-3); }
  .label { font-weight: 600; }
  .detail { color: var(--text-3); }
</style>
