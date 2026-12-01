import type { AppSettings, EpgRefreshStatus, EpgSource, KnownChannel, OperationalSnapshot } from './api';
import { ago, discoveryProblem, hoursSince } from './format';

export interface Issue {
  id: string;
  tone: 'warning' | 'danger' | 'info';
  title: string;
  detail: string;
  action?: { label: string; href: string };
}

/// Everything an operator should act on, worded for someone who does not
/// know DVB. Ordered most important first.
export function issues(input: {
  operations: OperationalSnapshot | null;
  settings: AppSettings | null;
  channels: KnownChannel[];
  epgSources: EpgSource[];
  epg: EpgRefreshStatus | null;
  catalogueLoaded: boolean;
  isAdmin: boolean;
}): Issue[] {
  const list: Issue[] = [];
  const { operations, settings, channels, isAdmin } = input;
  if (settings && !settings.transmitter_site_one_key) {
    list.push({
      id: 'no-transmitter',
      tone: 'warning',
      title: 'No transmitter chosen yet',
      detail: 'DVBZig needs to know which transmitter your aerial points at before it can find channels.',
      action: isAdmin ? { label: 'Set up now', href: 'setup' } : undefined,
    });
  } else if (input.catalogueLoaded && channels.length === 0 && operations?.scan.status !== 'running') {
    list.push({
      id: 'no-channels',
      tone: 'warning',
      title: 'No channels yet',
      detail: 'Run a channel scan to find what your aerial receives.',
      action: isAdmin ? { label: 'Find channels', href: 'setup' } : undefined,
    });
  }
  const guide = guideIssue(input.epgSources, input.epg, isAdmin);
  if (guide && input.catalogueLoaded && channels.length > 0) list.push(guide);
  if (!operations) return list;
  for (const frontend of operations.frontends) {
    const name = `Tuner ${frontend.adapter_index + 1}`;
    if (frontend.state === 'unavailable') {
      list.push({ id: `tuner-${frontend.adapter_index}-gone`, tone: 'danger', title: `${name} is disconnected`, detail: 'Check that the USB tuner is plugged in. Its saved settings are kept.', action: { label: 'View tuners', href: 'tuners' } });
    } else if (frontend.in_use_elsewhere) {
      list.push({ id: `tuner-${frontend.adapter_index}-elsewhere`, tone: 'warning', title: `${name} is in use by another program`, detail: 'Something else on the server, such as tvheadend, has this tuner open, so DVBZig cannot use it. Stop that program or keep it off this tuner.', action: { label: 'View tuners', href: 'tuners' } });
    } else if (frontend.hold === 'blocked' && frontend.state === 'idle') {
      list.push({ id: `tuner-${frontend.adapter_index}-hold`, tone: 'warning', title: `${name} could not be reserved`, detail: 'Another program on the server has its stream output. DVBZig keeps trying.', action: { label: 'View tuners', href: 'tuners' } });
    } else if (frontend.state === 'failed') {
      list.push({ id: `tuner-${frontend.adapter_index}-failed`, tone: 'danger', title: `${name} has a problem`, detail: frontend.error || 'It could not be made ready.', action: { label: 'View tuners', href: 'tuners' } });
    } else if (frontend.state === 'recovering') {
      list.push({ id: `tuner-${frontend.adapter_index}-recovering`, tone: 'warning', title: `${name} lost its signal`, detail: 'It is trying to lock on again. Persistent loss usually means an aerial or cable problem.', action: { label: 'View tuners', href: 'tuners' } });
    }
  }
  const hd = operations.hdhomerun;
  if (hd && !hd.discovery_listening) {
    list.push({
      id: 'discovery',
      tone: 'info',
      title: 'Plex cannot find DVBZig automatically',
      detail: `Automatic discovery is off: ${discoveryProblem(hd.discovery_error)}. You can still add DVBZig in Plex by typing its address.`,
      action: { label: 'Plex setup', href: 'settings/plex' },
    });
  }
  if (hd && hd.rejected_total > 0 && Date.now() / 1000 - hd.last_rejected_at < 86400) {
    list.push({
      id: 'rejected',
      tone: 'warning',
      title: 'A device was refused access',
      detail: `${hd.last_rejected_client} tried to use DVBZig ${ago(hd.last_rejected_at)} but is outside the allowed networks. If that is your Plex server, allow its network.`,
      action: { label: 'Plex setup', href: 'settings/plex' },
    });
  }
  const scan = operations.scan;
  if (scan.status === 'complete' && (scan.services_without_lcn > 0 || scan.incomplete_multiplexes > 0)) {
    list.push({
      id: 'scan-thin',
      tone: 'info',
      title: 'The last scan was incomplete',
      detail: `${scan.services_without_lcn > 0 ? `${scan.services_without_lcn} channels arrived without a channel number. ` : ''}${scan.incomplete_multiplexes > 0 ? 'Some frequencies had a weak signal. ' : ''}Scanning again often fills the gaps.`,
      action: isAdmin ? { label: 'Scan again', href: 'settings/transmitter' } : undefined,
    });
  }
  if (scan.status === 'failed') {
    list.push({ id: 'scan-failed', tone: 'danger', title: 'The last scan failed', detail: scan.error || 'No details were reported.', action: isAdmin ? { label: 'Try again', href: 'settings/transmitter' } : undefined });
  }
  if (hd && hd.busy_rejections > 0) {
    list.push({
      id: 'busy',
      tone: 'info',
      title: 'Some streams were refused because every tuner was busy',
      detail: `${hd.busy_rejections} time${hd.busy_rejections === 1 ? '' : 's'} since DVBZig started. Each tuner receives one multiplex at a time; channels on the same multiplex share a tuner.`,
    });
  }
  return list;
}

/// The broadcast guide reaches eight days ahead, so an old one still looks
/// fine for days while it quietly runs out. Warn well before that: once it
/// has missed a day and a half, or one and a half of a longer interval.
function guideIssue(sources: EpgSource[], epg: EpgRefreshStatus | null, isAdmin: boolean): Issue | null {
  const source = sources.find((item) => item.kind === 'broadcast_eit');
  if (!source?.last_success_at || epg?.status === 'running') return null;
  const interval = epg?.schedule.mode === 'interval' ? epg.schedule.interval_hours : 24;
  const age = hoursSince(source.last_success_at);
  if (age === null || age < Math.max(36, interval * 1.5)) return null;
  const why = source.last_error === 'DeviceBusy' ? ' The last try failed because another program was using the tuner.' : source.last_error ? ` The last try failed: ${source.last_error}.` : '';
  return {
    id: 'guide-old',
    tone: age > 144 ? 'danger' : 'warning',
    title: 'The programme guide is out of date',
    detail: `It was last updated ${ago(source.last_success_at)}.${why}${epg?.schedule.mode === 'off' ? ' Automatic updates are off.' : ''}`,
    action: isAdmin ? { label: 'Update guide', href: 'settings/guide' } : undefined,
  };
}
