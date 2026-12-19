{
  pkgs,
  bookorbit,
  plugins,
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
      postgres
    ];
  }
  ''
    export APP_DATA_PATH="$TMPDIR/data"
    ${installPlugins}
    cd ${bookorbit}/lib/bookorbit
    node --input-type=module <<'JS'
    import assert from 'node:assert/strict';
    import loaderModule from './dist/modules/book-request/indexers/plugins/plugin-loader.service.js';

    const loader = new loaderModule.PluginLoaderService({ appDataPath: process.env.APP_DATA_PATH });
    const adapters = await loader.load();
    assert.deepEqual(loader.loadFailures(), []);
    assert.deepEqual(adapters.map(adapter => adapter.type).sort(), [
      'audiobookbay', 'libgen', 'librivox', 'project-gutenberg', 'standard-ebooks',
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
    psql -X -v ON_ERROR_STOP=1 -U bookorbit -d bookorbit \
      --set=library=/example \
      --set=settings='{"book_request_release_profile_audiobook":[]}' \
      --set=sources='["librivox","libgen"]' \
      --set=automation=${../scripts/automation.sql} \
      --file=${./check-automation.sql}
    touch "$out"
  ''
