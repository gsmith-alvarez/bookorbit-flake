# Soulseek

Soulseek runs against an existing local **slskd 0.26.2** instance on loopback. Only use sources you are allowed to download. Searches share query terms—including titles and authors for automatic requests—with the Soulseek network.

## Recommended setup (native Requests)

```nix
services.bookorbit.plugins.soulseek.enable = true;
services.bookorbit.soulseek = {
  apiKeyFile = "/run/keys/slskd"; # single-line raw read/write slskd API key
  downloads = "/srv/slskd/complete";
  slskdPort = 5030; # default
};
```

No BookOrbit API key, path mapping, or extra TCP port is needed. Create `<downloads>/bookorbit` so slskd can write to it and the worker can read it (add a shared group via `systemd.services.bookorbit-soulseek-worker.serviceConfig.SupplementaryGroups` if needed).

## How the worker behaves

- **Isolated credentials and files:** `bookorbit-soulseek-worker` is packaged separately from the legacy companion UI and talks to BookOrbit over `/run/bookorbit-soulseek-worker.sock`. It sees only `<downloads>/bookorbit` read-only and checks file sizes and links before streaming imports.
- **Lighter search polling:** Searches poll slskd's status endpoint until complete, skip empty results, and fetch full peer responses once at the end.
- **Automatic grabs:** Only trigger after other indexers find no eligible untried release. Require an available peer slot, an explicit English marker, plausible size, no partial markers, and (for audio) bitrate info plus contiguous `01 of N` numbering.
- **Crash recovery:** Jobs are recorded before submitting to slskd. If the worker restarts mid-submission, it checks whether slskd already created the batch before deciding whether to adopt it or submit once—preventing duplicate downloads. Cancelling an unsubmitted job cleans up gracefully.

After confirming an import in BookOrbit, delete only `bookorbit/<batch-id>` inside slskd's completed folder.

## Deprecated browser companion

> [!WARNING]
> `services.bookorbit.soulseek.enable` is deprecated and prints a NixOS warning. Use `services.bookorbit.plugins.soulseek.enable = true` instead.

If you still run the companion (`bookorbit-soulseek` on loopback port `6062`), keep it behind a private HTTPS proxy or SSH tunnel and sign in with a scoped *Manage book requests* API key. To migrate off it, finish or cancel active jobs, enable `plugins.soulseek.enable`, turn `soulseek.enable` off, and remove the companion proxy route.
