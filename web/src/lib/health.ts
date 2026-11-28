import type { AppSettings, KnownChannel, OperationalSnapshot } from './api';
import { ago, discoveryProblem } from './format';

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
  if (!operations) return list;
  for (const frontend of operations.frontends) {
    const name = `Tuner ${frontend.adapter_index + 1}`;
    if (frontend.state === 'unavailable') {
      list.push({ id: `tuner-${frontend.adapter_index}-gone`, tone: 'danger', title: `${name} is disconnected`, detail: 'Check that the USB tuner is plugged in. Its saved settings are kept.', action: { label: 'View tuners', href: 'tuners' } });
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
