{
  pkgs,
  bookorbit,
  plugins,
  python,
  soulseek,
  metadata,
}:
let
  postgres = pkgs.postgresql_17.withPackages (ps: [ ps.pgvector ]);
  ciSrc = pkgs.lib.fileset.toSource {
    root = ../.;
    fileset = pkgs.lib.fileset.unions [
      ../.github
      ../cache-public-key
      ../scripts
      ../tests/check-ci-scripts.py
    ];
  };
  installPlugins = pkgs.lib.concatMapAttrsStringSep "\n" (slug: plugin: ''
    mkdir -p "$APP_DATA_PATH/plugins/indexers/${slug}"
    ln -s ${plugin}/index.mjs "$APP_DATA_PATH/plugins/indexers/${slug}/index.mjs"
  '') plugins;
in
pkgs.runCommand "bookorbit-integration"
  {
    nativeBuildInputs = [
      pkgs.nodejs_24
      pkgs.ffmpeg-headless
      pkgs.jq
      pkgs.yq-go
      pkgs.python3
      postgres
    ];
  }
  ''
    export PYTHONDONTWRITEBYTECODE=1
    PYTHONPATH=${../scripts} ${pkgs.python3}/bin/python3 ${./check-library.py}
    PYTHONPATH=${../metadata} ${python}/bin/python3 ${./check-metadata.py}
    node --check ${../soulseek/static/app.js}
    PYTHONPATH=${../soulseek} ${python}/bin/python3 ${./check-slskd.py}
    # Copy CI test fixture tree so stub scripts use the sandbox bash path instead of /usr/bin/env.
    cp -r ${ciSrc} "$TMPDIR/ci-check"
    chmod -R u+w "$TMPDIR/ci-check"
    sed -i "s|#!/usr/bin/env bash|#!$(command -v bash)|g" "$TMPDIR/ci-check/tests/check-ci-scripts.py"
    ${pkgs.python3}/bin/python3 "$TMPDIR/ci-check/tests/check-ci-scripts.py" -v

    # Ensure the native Soulseek worker never stages companion web assets.
    worker_script=${soulseek.worker}/bin/bookorbit-soulseek-worker
    worker_src=$(grep -oE '/nix/store/[^[:space:]]+-source' "$worker_script" | head -1)
    test -n "$worker_src"
    ! grep -qE 'app\.py|bookorbit\.py|static' "$worker_script"
    test ! -e "$worker_src/app.py"
    test ! -e "$worker_src/bookorbit.py"
    test ! -e "$worker_src/static"

    export APP_DATA_PATH="$TMPDIR/data"
    ${installPlugins}
    cd ${bookorbit}/lib/bookorbit
    PYTHONPATH=${../soulseek} ${python}/bin/python3 ${./check-worker.py} ${./check-native.mjs}
    node --input-type=module <<'JS'
    import assert from 'node:assert/strict';
    import loaderModule from './dist/modules/book-request/indexers/plugins/plugin-loader.service.js';

    const loader = new loaderModule.PluginLoaderService({ appDataPath: process.env.APP_DATA_PATH });
    const adapters = await loader.load();
    assert.deepEqual(loader.loadFailures(), []);
    assert.deepEqual(adapters.map(adapter => adapter.type).sort(), [
      'audiobookbay', 'libgen', 'librivox', 'project-gutenberg', 'soulseek', 'standard-ebooks',
    ]);
    JS
    mkdir -p "$APP_DATA_PATH/plugins/indexers/reading-list"
    ln -s ${./catalogue.mjs} "$APP_DATA_PATH/plugins/indexers/reading-list/index.mjs"

    # Keep the socket inside the private cluster directory and disable TCP.
    export PGDATA="$TMPDIR/postgres"
    export PGHOST="$PGDATA"
    initdb --username=postgres --auth-local=trust --auth-host=reject --no-locale --encoding=UTF8 --no-sync
    pg_ctl -w -o "-F -c listen_addresses= -k $PGHOST" start
    trap 'pg_ctl -w -m fast stop' EXIT

    # Provision extensions as the administrator, then migrate as the database owner.
    psql -X -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
    CREATE ROLE bookorbit LOGIN;
    CREATE DATABASE bookorbit OWNER bookorbit;
    \connect bookorbit
    CREATE EXTENSION vector;
    CREATE EXTENSION unaccent;
    CREATE EXTENSION pg_trgm;
    CREATE EXTENSION "uuid-ossp";
    SQL
    export DATABASE_URL="postgresql:///bookorbit?user=bookorbit&host=$PGHOST"
    ${bookorbit}/bin/bookorbit-migrate

    # Run unified reconciliation tests first on a freshly migrated DB (cleans up synthetic fixtures).
    psql -X -v ON_ERROR_STOP=1 -U bookorbit -d bookorbit \
      --set=reconcile=${../scripts/reconcile.sql} \
      --file=${./check-automation.sql}

    # Register real metadata manifests via reconcile.sql in seed mode and verify preservation.
    providers=$(${metadata}/bin/bookorbit-metadata --port 16063 --openalex audiosilo-recordings openstax crossref-books --manifest)
    meta_config=$(jq -cn --argjson providers "$providers" '{
      indexers: {mode: "unmanaged"},
      automation: {mode: "unmanaged"},
      destinations: {mode: "unmanaged"},
      metadataProviders: {mode: "seed", items: $providers},
      fieldRules: {mode: "unmanaged"}
    }')
    psql -X -w -1 --set=ON_ERROR_STOP=1 -U bookorbit -d bookorbit \
      --set=config="$meta_config" --file=${../scripts/reconcile.sql}
    psql -X -v ON_ERROR_STOP=1 -U bookorbit -d bookorbit <<'SQL'
    UPDATE metadata_http_providers SET enabled=false WHERE key='openstax';
    UPDATE metadata_http_providers SET base_url='https://example.org/special' WHERE key='crossref-books';
    SQL
    psql -X -w -1 --set=ON_ERROR_STOP=1 -U bookorbit -d bookorbit \
      --set=config="$meta_config" --file=${../scripts/reconcile.sql}
    psql -X -v ON_ERROR_STOP=1 -U bookorbit -d bookorbit <<'SQL'
    DO $$
    BEGIN
      ASSERT (SELECT count(*)=3 AND bool_and(allow_private_address AND info->>'key'=key) FROM metadata_http_providers);
      ASSERT (SELECT NOT enabled FROM metadata_http_providers WHERE key='openstax');
      ASSERT (SELECT base_url='https://example.org/special' FROM metadata_http_providers WHERE key='crossref-books');
    END $$;
    SQL

    # Seed libraries for catalogue/upload checks; only the offline catalogue receives searches.
    psql -X -v ON_ERROR_STOP=1 -U bookorbit -d bookorbit <<'SQL'
    INSERT INTO libraries (id, name) VALUES (10, 'Reading'), (20, 'Listening');
    INSERT INTO library_folders (id, library_id, path) VALUES
      (11, 10, '/media/My Books'), (21, 20, '/mnt/Spoken Word');
    UPDATE request_indexers SET enabled=false;
    INSERT INTO request_indexers (name, adapter_type, base_url, enabled)
      VALUES ('Local bibliography', 'reading-list', 'https://example.org', true);
    INSERT INTO app_settings (key, value) VALUES ('book_request_auto_grab_enabled', 'true')
      ON CONFLICT (key) DO UPDATE SET value=excluded.value;
    SQL

    export HOST=127.0.0.1 PORT=16061 APP_URL=http://127.0.0.1:16061
    export LIBRARY_BROWSE_ROOT="$TMPDIR/library" BOOK_DOCK_PATH="$TMPDIR/library/dock"
    export CREDENTIALS_DIRECTORY="$TMPDIR/credentials" HOME="$TMPDIR"
    mkdir -p "$BOOK_DOCK_PATH" "$CREDENTIALS_DIRECTORY"
    for key in JWT_SECRET SETUP_BOOTSTRAP_TOKEN MIGRATION_ENCRYPTION_KEY EMAIL_ENCRYPTION_KEY BOOK_REQUEST_ENCRYPTION_KEY; do
      export "$key=$(${pkgs.openssl}/bin/openssl rand -hex 32)"
    done
    ${bookorbit}/bin/bookorbit >"$TMPDIR/server.log" 2>&1 &
    pid=$!
    trap 'kill "$pid" 2>/dev/null || :; wait "$pid" || :; pg_ctl -w -m fast stop' EXIT
    ${pkgs.curl}/bin/curl -fsS --retry 25 --retry-delay 1 --retry-connrefused "$APP_URL/api/v1/health" >/dev/null 2>&1 || {
      tail -20 "$TMPDIR/server.log"; exit 1;
    }
    ${pkgs.python3}/bin/python3 ${./check-clients.py} ${../scripts/connections.py}
    PYTHONPATH=${../soulseek} ${pkgs.python3}/bin/python3 ${./check-catalogue.py}
    PYTHONPATH=${../soulseek} ${python}/bin/python3 ${./check-upload.py}
    touch "$out"
  ''
