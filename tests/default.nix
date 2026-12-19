{
  pkgs,
  bookorbit,
  plugins,
  python,
  metadata,
  ...
}:
let
  postgres = pkgs.postgresql_17.withPackages (ps: [ ps.pgvector ]);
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
      postgres
    ];
  }
  ''
    PYTHONPATH=${../scripts} ${pkgs.python3}/bin/python3 ${./check-library.py}
    PYTHONPATH=${../metadata} ${python}/bin/python3 ${./check-metadata.py}
    node --check ${../soulseek/static/app.js}
    export PYTHONPATH=${../soulseek}
    ${python}/bin/python3 ${./check-slskd.py}

    export APP_DATA_PATH="$TMPDIR/data"
    ${installPlugins}
    cd ${bookorbit}/lib/bookorbit
    ${python}/bin/python3 ${./check-worker.py} ${./check-native.mjs}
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
    providers=$(${metadata}/bin/bookorbit-metadata --port 16063 --openalex audiosilo-recordings openstax crossref-books --manifest)
    psql -X -v ON_ERROR_STOP=1 -U bookorbit -d bookorbit \
      --set=providers="$providers" --set=register=${../scripts/metadata.sql} <<'SQL'
    \i :register
    UPDATE metadata_http_providers SET enabled=false WHERE key='openstax';
    UPDATE metadata_http_providers SET base_url='https://example.org/special' WHERE key='crossref-books';
    \i :register
    DO $$
    BEGIN
      ASSERT (SELECT count(*)=3 AND bool_and(allow_private_address AND info->>'key'=key) FROM metadata_http_providers);
      ASSERT (SELECT NOT enabled FROM metadata_http_providers WHERE key='openstax');
      ASSERT (SELECT base_url='https://example.org/special' FROM metadata_http_providers WHERE key='crossref-books');
    END $$;
    SQL
    psql -X -v ON_ERROR_STOP=1 -U bookorbit -d bookorbit \
      --set=books="/media/My Books" --set=audiobooks="/mnt/Spoken Word" \
      --set=librivoxTier=false \
      --set=settings='{"book_request_release_profile_audiobook":[]}' \
      --set=sources='["librivox","libgen","soulseek"]' \
      --set=automation=${../scripts/automation.sql} \
      --file=${./check-automation.sql}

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
    ${python}/bin/python3 ${./check-upload.py}
    touch "$out"
  ''
