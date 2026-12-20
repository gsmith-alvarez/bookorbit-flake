# Upgrading from v1 to v2

Back up your PostgreSQL database, `secrets.env` (or external `environmentFile`), app data, and library first. Rolling back a NixOS generation does not roll back SQL migrations.

## Checklist

1. **Move off the Soulseek companion.** `services.bookorbit.soulseek.enable` now prints a deprecation warning. Finish or cancel active companion jobs, enable `services.bookorbit.plugins.soulseek.enable = true`, set `services.bookorbit.soulseek.enable = false`, and remove any proxy vhost for port `6062`. See [Soulseek](soulseek.md).
2. **Replace custom SQL hooks with module options.** Remove any local `preStart` SQL scripts for indexers or field rules and use the built-in ownership modes instead (all SQL now runs in one transaction via `scripts/reconcile.sql`):
   - `services.bookorbit.indexers.mode`
   - `services.bookorbit.automation.{mode,destinationsMode,settings,settingsFile,librivoxTier}`
   - `services.bookorbit.metadataProviders.{registrationMode,fieldRulesMode,fieldRules,fieldRulesFile}`
   - `services.bookorbit.connections.mode` (and optional per-client `mode`)
3. **Register `extraIndexers` declaratively (optional).** Bare packages still work for UI-managed sources, or switch to `{ package = ...; register = { name = ...; baseUrl = ...; }; }`. See [Indexers & metadata](indexers-and-metadata.md#extra-and-search-only-indexers).
4. **Drop local BookOrbit overrides.** Any downstream `.overrideAttrs` patches for Soulseek, edition matching, or search-only catalogues are now in this flake. Using the unmodified package keeps signed binary cache hits working.
5. **Note updated units and outputs.**
   - `metadataProviders.openStax.enable = true` now adds `bookorbit-openstax.{service,timer}` sharing `/var/cache/bookorbit-metadata/openstax.json`.
   - `bookorbit-soulseek-worker` is now its own package output, separate from the deprecated `bookorbit-soulseek` companion.
   - The binary cache now keeps recent generations via `cache-generations.json` (`CACHE_KEEP_GENERATIONS`, default `5`) and prunes unreferenced assets only after verifying new uploads.

## Verify after switching

```sh
nix flake check
nixos-rebuild dry-activate
```

Once active:

- Check `systemctl status bookorbit.service bookorbit-metadata.service`.
- Check `systemctl list-timers 'bookorbit-*'`.
- Check `journalctl -u bookorbit.service -u bookorbit-connections.service` for clean startup.
- If using Soulseek, confirm `/run/bookorbit-soulseek-worker.sock` exists and test **Soulseek (slskd)** in Requests.
