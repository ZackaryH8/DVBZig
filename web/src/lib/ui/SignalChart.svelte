<script lang="ts">
  import type { SignalHistorySample } from '../api';
  import { clock } from '../format';

  let { samples, hours }: { samples: SignalHistorySample[]; hours: number } = $props();

  // CNR in dB when the driver reports it (the better quality measure),
  // otherwise relative strength.
  const useCnr = $derived(samples.some((sample) => sample.cnr_db_milli !== null));
  const points = $derived(
    samples
      .map((sample) => ({
        at: new Date(`${sample.collected_at.replace(' ', 'T')}Z`).getTime(),
        value: sample.locked ? (useCnr ? (sample.cnr_db_milli ?? 0) / 1000 : (sample.strength_percent ?? 0)) : null,
      }))
      .filter((point) => !Number.isNaN(point.at)),
  );
  let width = $state(640);
  const height = 160;
  const pad = { left: 36, right: 8, top: 10, bottom: 22 };
  const end = $derived(Date.now());
  const start = $derived(end - hours * 3600_000);
  const max = $derived(useCnr ? Math.max(35, ...points.map((point) => point.value ?? 0)) : 100);
  const x = (at: number) => pad.left + ((at - start) / (end - start)) * (width - pad.left - pad.right);
  const y = (value: number) => pad.top + (1 - value / max) * (height - pad.top - pad.bottom);

  /// Breaks the line where the tuner had no lock, rather than drawing a
  /// misleading slope across the gap.
  const path = $derived.by(() => {
    let d = '';
    let pen = false;
    for (const point of points) {
      if (point.at < start) continue;
      if (point.value === null) {
        pen = false;
        continue;
      }
      d += `${pen ? 'L' : 'M'}${x(point.at).toFixed(1)},${y(point.value).toFixed(1)}`;
      pen = true;
    }
    return d;
  });
  const gridValues = $derived(useCnr ? [10, 20, 30] : [25, 50, 75]);
  const ticks = $derived(Array.from({ length: 5 }, (_, index) => start + ((end - start) * index) / 4));
  const goodLine = $derived(useCnr ? 25 : 70);
</script>

<figure bind:clientWidth={width}>
  <svg viewBox="0 0 {Math.max(width, 320)} {height}" width={Math.max(width, 320)} {height} role="img" aria-label="Signal quality over the last {hours} hours">
    {#each gridValues as value}
      <line x1={pad.left} x2={width - pad.right} y1={y(value)} y2={y(value)} class="grid" />
      <text x={pad.left - 6} y={y(value) + 4} text-anchor="end">{value}{useCnr ? '' : '%'}</text>
    {/each}
    <line x1={pad.left} x2={width - pad.right} y1={y(goodLine)} y2={y(goodLine)} class="good" />
    {#each ticks as tick, index}
      <text x={x(tick)} y={height - 6} text-anchor={index === 0 ? 'start' : index === ticks.length - 1 ? 'end' : 'middle'}>{clock.format(tick)}</text>
    {/each}
    <path d={path} class="line" />
  </svg>
  <figcaption class="small muted">{useCnr ? 'Signal-to-noise ratio in dB' : 'Signal strength'}. Above the dashed line is a good, stable picture. Gaps mean no signal lock.</figcaption>
</figure>

<style>
  figure {
    margin: 0;
  }
  svg {
    display: block;
    max-width: 100%;
  }
  text {
    font-size: 11px;
    fill: var(--text-3);
    font-family: var(--font);
  }
  .grid {
    stroke: var(--border);
  }
  .good {
    stroke: var(--success);
    stroke-dasharray: 4 4;
    opacity: 0.7;
  }
  .line {
    fill: none;
    stroke: var(--accent);
    stroke-width: 2;
    stroke-linejoin: round;
  }
</style>
