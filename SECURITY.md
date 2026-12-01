# Security

## Reporting a vulnerability

Please [report it privately on GitHub](https://github.com/ZackaryH8/DVBZig/security/advisories/new), not in a public issue. Include the version, how to reproduce it and what an attacker could do.

DVBZig is a spare-time project, so there's no guaranteed response time.

## Supported versions

Only the newest release gets fixes.

## What to expect

DVBZig is for home networks and shouldn't be exposed to the internet. These are by design, not vulnerabilities:

- Plex and media players can't sign in, so streams, playlists, the guide export and the HDHomeRun interface are open to `DVBZIG_TRUSTED_NETWORKS` (private and loopback addresses by default).
- The first sign-in is `admin` / `admin`, and the password must be changed before anything else.
- The built-in HTTPS certificate is self-made, so browsers warn about it.

Getting around the trusted-network check, the sign-in or user roles is a vulnerability. See [Security in the README](README.md#security).
