import type { KnownChannel } from '../api';

/// Bumped after a logo upload or removal so every table refetches the image.
export const logos = $state({ version: Date.now() });

export const logoSrc = (channel: KnownChannel) => (channel.logo_url ? `${channel.logo_url}?v=${logos.version}` : null);
