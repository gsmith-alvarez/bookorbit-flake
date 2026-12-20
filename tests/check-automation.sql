-- Test scripts/reconcile.sql across managed, seed, and unmanaged modes plus
-- single-transaction rollback atomicity against a migrated BookOrbit database.
--
-- Invoke (from Wave 2 tests/integration.nix or locally against a freshly
-- migrated PG 17 + pgvector BookOrbit database, before seeding real manifests):
--   psql -X -v ON_ERROR_STOP=1 -U bookorbit -d bookorbit \
--     --set=reconcile=/path/to/scripts/reconcile.sql \
--     --file=/path/to/tests/check-automation.sql
--
-- Synthetic fixtures (including fake provider manifests, fake authorization_enc,
-- and the temporary admin user) are removed at the end so subsequent BookOrbit
-- startup and auth/setup tests on the same database see a clean state.

INSERT INTO libraries (id, name) VALUES (10, 'Reading'), (20, 'Listening');
INSERT INTO library_folders (id, library_id, path) VALUES
    (11, 10, '/media/My Books'), (21, 20, '/mnt/Spoken Word');

CREATE FUNCTION pg_temp.destination(medium text) RETURNS text[] LANGUAGE sql AS $$
    SELECT ARRAY[
        (SELECT value FROM app_settings WHERE key = 'book_request_default_library_' || medium),
        (SELECT value FROM app_settings WHERE key = 'book_request_default_folder_' || medium)
    ];
$$;

-- 1. Initial seed across all 5 sections (including extra search-only indexer).
\set config '{"indexers":{"mode":"seed","items":[{"name":"LibriVox","adapter_type":"librivox","base_url":"https://librivox.org","enabled":true,"settings":null},{"name":"Soulseek (slskd)","adapter_type":"soulseek","base_url":"https://github.com/slskd/slskd","enabled":true,"settings":null},{"name":"Library Genesis","adapter_type":"libgen","base_url":"https://libgen.li","enabled":true,"settings":{"ebookFormats":"epub,pdf,azw3"}},{"name":"Custom Search","adapter_type":"custom-search","base_url":"https://search.example.org","enabled":true,"settings":{"searchOnly":true}}]},"automation":{"mode":"seed","librivoxTier":false,"librivoxEnabled":true,"settings":{"book_request_release_profile_audiobook":[],"book_request_auto_grab_enabled":true}},"destinations":{"mode":"seed","books":"/media/My Books","audiobooks":"/mnt/Spoken Word"},"metadataProviders":{"mode":"seed","items":[{"url":"http://127.0.0.1:16063/audiosilo-recordings","info":{"key":"audiosilo-recordings","version":"1"}},{"url":"http://127.0.0.1:16063/openstax","info":{"key":"openstax","version":"1"}},{"url":"http://127.0.0.1:16063/crossref-books","info":{"key":"crossref-books","version":"1"}},{"url":"http://127.0.0.1:16063/unmanaged-drift","info":{"key":"unmanaged-drift","version":"1"}}]},"fieldRules":{"mode":"seed","rules":{"narrators":{"enabled":true,"mergeStrategy":"fillMissing","providers":["audiosilo-recordings","audible"]},"publisher":{"enabled":true,"mergeStrategy":"fillMissing","providers":["openstax","goodreads"]}}}}'
BEGIN;
\i :reconcile
COMMIT;

DO $$
BEGIN
    ASSERT pg_temp.destination('ebook') = ARRAY['10', '11'], 'custom books path must resolve exactly';
    ASSERT pg_temp.destination('audiobook') = ARRAY['20', '21'], 'independent audio path must resolve exactly';
    ASSERT (SELECT value::jsonb = '[]'::jsonb FROM app_settings
            WHERE key = 'book_request_release_profile_audiobook'), 'the LibriVox tier is opt-in';
    ASSERT (SELECT value = 'true' FROM app_settings
            WHERE key = 'book_request_auto_grab_enabled'), 'automation setting must be seeded';
    ASSERT (SELECT array_agg(adapter_type::text ORDER BY adapter_type)
                   = ARRAY['custom-search', 'libgen', 'librivox', 'soulseek']
                   AND bool_and(enabled AND credentials_enc IS NULL)
            FROM request_indexers), 'expected bundled plus extra indexers, once each, without credentials';
    ASSERT (SELECT 'pdf' = ANY(string_to_array(settings->>'ebookFormats', ','))
            FROM request_indexers WHERE adapter_type = 'libgen'), 'LibGen must include PDF';
    ASSERT (SELECT settings = '{"searchOnly":true}'::jsonb
            FROM request_indexers WHERE adapter_type = 'custom-search'), 'extra indexer settings must be stored';
    ASSERT (SELECT count(*) = 4 AND bool_and(enabled AND allow_private_address AND timeout_ms = 20000 AND info->>'key' = key)
            FROM metadata_http_providers), 'expected all 4 metadata providers seeded';
    ASSERT (SELECT value::jsonb #> '{fields,narrators,providers}' = '["audiosilo-recordings","audible"]'::jsonb
               AND value::jsonb #> '{fields,publisher,providers}' = '["openstax","goodreads"]'::jsonb
            FROM app_settings WHERE key = 'metadata_fetch_preferences'), 'expected seeded field rules';
END $$;

-- 2. Simulate UI edits, disabled flags, credentials, admin-owned endpoints, and empty destinations;
-- verify seed mode preserves edits, fills '' destinations, refreshes drifted unmanaged loopback
-- metadata only, adds missing field rules, and never emits an empty indexerIds array.
UPDATE request_indexers SET credentials_enc = 'enc-libgen', base_url = 'https://custom-libgen.example' WHERE adapter_type = 'libgen';
UPDATE request_indexers SET enabled = false, name = 'Disabled audio' WHERE adapter_type = 'librivox';
DELETE FROM app_settings WHERE key = 'book_request_release_profile_audiobook';
UPDATE app_settings SET value = 'false' WHERE key = 'book_request_auto_grab_enabled';
UPDATE app_settings SET value = '' WHERE key IN ('book_request_default_library_ebook', 'book_request_default_folder_ebook');
UPDATE metadata_http_providers SET enabled = false WHERE key = 'openstax';
UPDATE metadata_http_providers SET base_url = 'https://example.org/special' WHERE key = 'crossref-books';
-- Create a temporary admin user so metadata_http_providers.created_by satisfies its FK.
-- Deleted at the end of this script so subsequent auth/setup tests see an empty users table.
INSERT INTO users (id, username, name, password_hash)
VALUES (9999, 'reconcile-test-admin', 'Reconcile Test', 'unused');
UPDATE metadata_http_providers SET created_by = 9999, authorization_enc = 'secret-tok', base_url = 'http://127.0.0.1:16063/audiosilo-recordings' WHERE key = 'audiosilo-recordings';
UPDATE metadata_http_providers SET enabled = false WHERE key = 'unmanaged-drift';
UPDATE app_settings SET value = jsonb_set(
    jsonb_set(value::jsonb, '{fields,narrators,providers}', '["audible"]'::jsonb),
    '{fields,description}', '{"enabled":true,"mergeStrategy":"fillMissing","providers":["google"]}'::jsonb
)::text WHERE key = 'metadata_fetch_preferences';

-- Reconcile in seed mode with librivoxTier=true while librivox is disabled in DB.
\set config '{"indexers":{"mode":"seed","items":[{"name":"LibriVox","adapter_type":"librivox","base_url":"https://librivox.org","enabled":true,"settings":null},{"name":"Library Genesis","adapter_type":"libgen","base_url":"https://libgen.li","enabled":true,"settings":{"ebookFormats":"epub,pdf,azw3"}}]},"automation":{"mode":"seed","librivoxTier":true,"librivoxEnabled":true,"settings":{"book_request_release_profile_audiobook":[],"book_request_auto_grab_enabled":true}},"destinations":{"mode":"seed","books":"/media/My Books","audiobooks":"/unregistered"},"metadataProviders":{"mode":"seed","items":[{"url":"http://127.0.0.1:17070/audiosilo-recordings","info":{"key":"audiosilo-recordings","version":"2"}},{"url":"http://127.0.0.1:17070/openstax","info":{"key":"openstax","version":"2"}},{"url":"http://127.0.0.1:17070/crossref-books","info":{"key":"crossref-books","version":"2"}},{"url":"http://127.0.0.1:17070/unmanaged-drift","info":{"key":"unmanaged-drift","version":"2"}}]},"fieldRules":{"mode":"seed","rules":{"narrators":{"enabled":true,"mergeStrategy":"fillMissing","providers":["audiosilo-recordings","audible"]},"genres":{"enabled":true,"mergeStrategy":"fillMissing","providers":["openstax","goodreads"]}}}}'
BEGIN;
\i :reconcile
COMMIT;

DO $$
BEGIN
    ASSERT (SELECT count(*) = 1 AND bool_and(NOT enabled AND name = 'Disabled audio')
            FROM request_indexers WHERE adapter_type = 'librivox'), 'seed must preserve disabled/renamed source';
    ASSERT (SELECT base_url = 'https://custom-libgen.example' AND credentials_enc = 'enc-libgen'
            FROM request_indexers WHERE adapter_type = 'libgen'), 'seed must preserve indexer edits and credentials';
    ASSERT (SELECT value::jsonb = '[]'::jsonb FROM app_settings
            WHERE key = 'book_request_release_profile_audiobook'), 'disabled LibriVox must not add a tier with empty indexerIds';
    ASSERT (SELECT value = 'false' FROM app_settings
            WHERE key = 'book_request_auto_grab_enabled'), 'seed must preserve existing automation settings';
    ASSERT pg_temp.destination('ebook') = ARRAY['10', '11'], 'seed must fill empty ebook destination';
    ASSERT pg_temp.destination('audiobook') = ARRAY['20', '21'], 'seed must preserve existing audiobook destination even when path is unregistered';
    ASSERT (SELECT NOT enabled AND base_url = 'http://127.0.0.1:17070/openstax' AND info->>'version' = '2'
            FROM metadata_http_providers WHERE key = 'openstax'), 'seed must refresh unmanaged loopback url/info while preserving disabled flag';
    ASSERT (SELECT base_url = 'https://example.org/special' AND info->>'version' = '1'
            FROM metadata_http_providers WHERE key = 'crossref-books'), 'seed must preserve non-loopback endpoint';
    ASSERT (SELECT base_url = 'http://127.0.0.1:16063/audiosilo-recordings' AND authorization_enc = 'secret-tok' AND info->>'version' = '1'
            FROM metadata_http_providers WHERE key = 'audiosilo-recordings'), 'seed must preserve admin-owned/authorized provider';
    ASSERT (SELECT NOT enabled AND base_url = 'http://127.0.0.1:17070/unmanaged-drift' AND info->>'version' = '2'
            FROM metadata_http_providers WHERE key = 'unmanaged-drift'), 'seed must refresh drifted unmanaged provider without re-enabling';
    ASSERT (SELECT value::jsonb #> '{fields,narrators,providers}' = '["audible"]'::jsonb
               AND value::jsonb #> '{fields,description,providers}' = '["google"]'::jsonb
               AND value::jsonb #> '{fields,genres,providers}' = '["openstax","goodreads"]'::jsonb
            FROM app_settings WHERE key = 'metadata_fetch_preferences'), 'seed must insert only missing field rules';
END $$;

-- 3. Unmanaged mode must be a complete no-op across all 5 sections.
\set config '{"indexers":{"mode":"unmanaged","items":[{"name":"Should Not Exist","adapter_type":"ghost","base_url":"https://ghost.example","enabled":true,"settings":null}]},"automation":{"mode":"unmanaged","librivoxTier":true,"librivoxEnabled":true,"settings":{"book_request_auto_grab_enabled":true}},"destinations":{"mode":"unmanaged","books":"/unregistered","audiobooks":"/unregistered"},"metadataProviders":{"mode":"unmanaged","items":[{"url":"http://127.0.0.1:18080/ghost","info":{"key":"ghost"}}]},"fieldRules":{"mode":"unmanaged","rules":{"narrators":{"enabled":false,"mergeStrategy":"overwrite","providers":["ghost"]}}}}'
BEGIN;
\i :reconcile
COMMIT;

DO $$
BEGIN
    ASSERT NOT EXISTS (SELECT 1 FROM request_indexers WHERE adapter_type = 'ghost'), 'unmanaged indexers must not insert';
    ASSERT (SELECT value = 'false' FROM app_settings WHERE key = 'book_request_auto_grab_enabled'), 'unmanaged automation must not update';
    ASSERT pg_temp.destination('ebook') = ARRAY['10', '11'] AND pg_temp.destination('audiobook') = ARRAY['20', '21'],
           'unmanaged destinations must not update';
    ASSERT NOT EXISTS (SELECT 1 FROM metadata_http_providers WHERE key = 'ghost'), 'unmanaged metadataProviders must not insert';
    ASSERT (SELECT value::jsonb #> '{fields,narrators,providers}' = '["audible"]'::jsonb
            FROM app_settings WHERE key = 'metadata_fetch_preferences'), 'unmanaged fieldRules must not update';
END $$;

-- Protected rows must abort reconciliation, not merely skip updating the secret column.
INSERT INTO request_indexer_managers (name, type, base_url, credentials_enc)
VALUES ('Test manager', 'prowlarr', 'https://manager.example', 'manager-token');
INSERT INTO request_indexers
    (name, adapter_type, base_url, manager_id, manager_external_id, manager_metadata)
SELECT 'Managed feed', 'torznab', 'https://manager.example/1', id, '1', '{}'
FROM request_indexer_managers WHERE name = 'Test manager';

CREATE TEMP TABLE unexpected_success (scenario text);
\set ON_ERROR_STOP off
\set config '{"indexers":{"mode":"managed","items":[{"name":"library genesis","adapter_type":"libgen","base_url":"https://libgen.li"}]},"automation":{"mode":"unmanaged"},"destinations":{"mode":"unmanaged"},"metadataProviders":{"mode":"unmanaged"},"fieldRules":{"mode":"unmanaged"}}'
BEGIN;
\i :reconcile
INSERT INTO unexpected_success VALUES ('credential redirect');
COMMIT;
\set config '{"indexers":{"mode":"managed","items":[{"name":"New account","adopt_from":"Library Genesis","adapter_type":"libgen","base_url":"https://other.example"}]},"automation":{"mode":"unmanaged"},"destinations":{"mode":"unmanaged"},"metadataProviders":{"mode":"unmanaged"},"fieldRules":{"mode":"unmanaged"}}'
BEGIN;
\i :reconcile
INSERT INTO unexpected_success VALUES ('redirect via explicit rename');
COMMIT;
\set config '{"indexers":{"mode":"managed","items":[{"name":"Managed feed","adapter_type":"torznab","base_url":"https://other.example"}]},"automation":{"mode":"unmanaged"},"destinations":{"mode":"unmanaged"},"metadataProviders":{"mode":"unmanaged"},"fieldRules":{"mode":"unmanaged"}}'
BEGIN;
\i :reconcile
INSERT INTO unexpected_success VALUES ('manager-owned feed');
COMMIT;
\set config '{"indexers":{"mode":"unmanaged"},"automation":{"mode":"unmanaged"},"destinations":{"mode":"unmanaged"},"metadataProviders":{"mode":"managed","items":[{"url":"http://127.0.0.1:17070/audiosilo-recordings","info":{"key":"audiosilo-recordings"}}]},"fieldRules":{"mode":"unmanaged"}}'
BEGIN;
\i :reconcile
INSERT INTO unexpected_success VALUES ('metadata authorization redirect');
COMMIT;
\set ON_ERROR_STOP on
DO $$
BEGIN
    ASSERT NOT EXISTS (SELECT FROM unexpected_success), (SELECT string_agg(scenario, ', ') FROM unexpected_success);
    ASSERT (SELECT base_url = 'https://manager.example/1' FROM request_indexers WHERE name = 'Managed feed');
END $$;
DELETE FROM request_indexer_managers WHERE name = 'Test manager';

-- A single existing source of this adapter is not consent to rename it.
\set config '{"indexers":{"mode":"managed","items":[{"name":"Second account","adapter_type":"libgen","base_url":"https://other.example"}]},"automation":{"mode":"unmanaged"},"destinations":{"mode":"unmanaged"},"metadataProviders":{"mode":"unmanaged"},"fieldRules":{"mode":"unmanaged"}}'
BEGIN;
\i :reconcile
COMMIT;
DO $$
BEGIN
    ASSERT EXISTS (SELECT FROM request_indexers WHERE name = 'Library Genesis'
                   AND base_url = 'https://custom-libgen.example' AND credentials_enc = 'enc-libgen');
    ASSERT EXISTS (SELECT FROM request_indexers WHERE name = 'Second account'
                   AND base_url = 'https://other.example' AND credentials_enc IS NULL);
END $$;
DELETE FROM request_indexers WHERE name = 'Second account';

-- 4. Managed mode across all 5 sections (re-enabling LibriVox feeds the tier in the same txn).
-- Add a duplicate mapping for /media/My Books to test destination ambiguity safeguard.
INSERT INTO library_folders (library_id, path) VALUES (20, '/media/My Books');
UPDATE app_settings SET value = jsonb_set(value::jsonb, '{customTopLevel}', '42'::jsonb)::text
WHERE key = 'metadata_fetch_preferences';

CREATE TEMP TABLE previous_audio AS SELECT id FROM request_indexers WHERE name = 'Disabled audio';
\set config '{"indexers":{"mode":"managed","items":[{"name":"LibriVox","adopt_from":"Disabled audio","adapter_type":"librivox","base_url":"https://librivox.org","enabled":true,"settings":null},{"name":"Library Genesis","adapter_type":"libgen","base_url":"https://custom-libgen.example","enabled":true,"settings":{"ebookFormats":"epub,pdf"}},{"name":"Managed Extra","adapter_type":"managed-extra","base_url":"https://extra.example.org","enabled":true,"settings":{"searchOnly":true}}]},"automation":{"mode":"managed","librivoxTier":true,"librivoxEnabled":true,"settings":{"book_request_release_profile_audiobook":[],"book_request_auto_grab_enabled":true}},"destinations":{"mode":"managed","books":"/media/My Books","audiobooks":"/unregistered"},"metadataProviders":{"mode":"managed","items":[{"url":"http://127.0.0.1:16063/audiosilo-recordings","info":{"key":"audiosilo-recordings","version":"3"}},{"url":"http://127.0.0.1:17070/openstax","info":{"key":"openstax","version":"3"}},{"url":"http://127.0.0.1:17070/crossref-books","info":{"key":"crossref-books","version":"3"}}]},"fieldRules":{"mode":"managed","rules":{"narrators":{"enabled":true,"mergeStrategy":"fillMissing","providers":["librofm","audible"]}}}}'
BEGIN;
\i :reconcile
COMMIT;
-- A retained adoption mapping must be safe on the next restart.
BEGIN;
\i :reconcile
COMMIT;

DO $$
DECLARE
    librivox_id integer;
    profile jsonb;
BEGIN
    ASSERT (SELECT name = 'LibriVox' AND enabled AND id = (SELECT id FROM previous_audio)
            FROM request_indexers WHERE adapter_type = 'librivox'),
           'explicit adoption must rename the original row and keep its ID';
    ASSERT (SELECT base_url = 'https://custom-libgen.example' AND settings = '{"ebookFormats":"epub,pdf"}'::jsonb
                   AND credentials_enc = 'enc-libgen'
            FROM request_indexers WHERE adapter_type = 'libgen'),
           'managed must update indexer fields without touching credentials_enc';
    ASSERT (SELECT settings = '{"searchOnly":true}'::jsonb AND enabled
            FROM request_indexers WHERE adapter_type = 'managed-extra'),
           'managed must insert extra indexer';

    SELECT id INTO STRICT librivox_id FROM request_indexers WHERE adapter_type = 'librivox';
    SELECT value::jsonb INTO STRICT profile FROM app_settings
    WHERE key = 'book_request_release_profile_audiobook';
    ASSERT jsonb_array_length(profile) = 1
           AND profile #> '{0,conditions,minBitrateKbps}' = '64'::jsonb
           AND profile #> '{0,conditions,indexerIds}' = jsonb_build_array(librivox_id),
           'managed automation must see re-enabled LibriVox from the same transaction and add the 64 kbps tier';
    ASSERT (SELECT value = 'true' FROM app_settings WHERE key = 'book_request_auto_grab_enabled'),
           'managed automation must update declared keys';

    ASSERT pg_temp.destination('ebook') = ARRAY['', ''], 'ambiguous book folder must clear both IDs in managed mode';
    ASSERT pg_temp.destination('audiobook') = ARRAY['', ''], 'missing audio folder must clear both IDs in managed mode';

    ASSERT (SELECT enabled AND allow_private_address AND timeout_ms = 20000
                   AND base_url = 'http://127.0.0.1:17070/openstax' AND info->>'version' = '3'
            FROM metadata_http_providers WHERE key = 'openstax'),
           'managed metadataProviders must re-enable and update provider';
    ASSERT (SELECT base_url = 'http://127.0.0.1:17070/crossref-books' AND info->>'version' = '3'
            FROM metadata_http_providers WHERE key = 'crossref-books'),
           'managed metadataProviders must reconcile drifted base_url';
    ASSERT (SELECT base_url = 'http://127.0.0.1:16063/audiosilo-recordings'
                   AND authorization_enc = 'secret-tok' AND info->>'version' = '3'
            FROM metadata_http_providers WHERE key = 'audiosilo-recordings'),
           'managed metadataProviders must never touch authorization_enc';

    ASSERT (SELECT value::jsonb #> '{fields,narrators,providers}' = '["librofm","audible"]'::jsonb
               AND value::jsonb #> '{fields,description,providers}' = '["google"]'::jsonb
               AND value::jsonb #> '{customTopLevel}' = '42'::jsonb
            FROM app_settings WHERE key = 'metadata_fetch_preferences'),
           'managed fieldRules must update declared fields and preserve undeclared fields and top-level keys';
END $$;

-- Verify order-sensitive JSONB comparison in fieldRules, empty destination preservation,
-- and librivoxEnabled=false suppression even when librivox is enabled in DB.
\set config '{"indexers":{"mode":"unmanaged"},"automation":{"mode":"managed","librivoxTier":true,"librivoxEnabled":false,"settings":{"book_request_release_profile_audiobook":[]}},"destinations":{"mode":"managed","books":"","audiobooks":"/mnt/Spoken Word"},"metadataProviders":{"mode":"unmanaged"},"fieldRules":{"mode":"managed","rules":{"narrators":{"enabled":true,"mergeStrategy":"fillMissing","providers":["audible","librofm"]}}}}'
BEGIN;
\i :reconcile
COMMIT;

DO $$
BEGIN
    ASSERT (SELECT value::jsonb = '[]'::jsonb FROM app_settings
            WHERE key = 'book_request_release_profile_audiobook'),
           'librivoxEnabled=false must suppress tier even when librivox indexer is enabled';
    ASSERT pg_temp.destination('ebook') = ARRAY['', ''], 'empty books path must leave ebook destination untouched';
    ASSERT pg_temp.destination('audiobook') = ARRAY['20', '21'], 'managed audiobooks path must resolve cleanly';
    ASSERT (SELECT value::jsonb #> '{fields,narrators,providers}' = '["audible","librofm"]'::jsonb
            FROM app_settings WHERE key = 'metadata_fetch_preferences'),
           'fieldRules must apply array priority order changes';
END $$;

-- 5. Multi-instance managed indexers (same adapter_type) must update only matching name.
-- Also check seed/managed fieldRules when existing preferences->'fields' is JSON null.
INSERT INTO request_indexers (name, adapter_type, base_url, enabled) VALUES
    ('Alpha Torznab', 'torznab', 'https://alpha.example/old', true),
    ('Beta Torznab', 'torznab', 'https://beta.example', false);
UPDATE app_settings SET value = '{"fields":null,"keep":true}' WHERE key = 'metadata_fetch_preferences';

\set config '{"indexers":{"mode":"managed","items":[{"name":"Alpha Torznab","adapter_type":"torznab","base_url":"https://alpha.example/new","enabled":true,"settings":null}]},"automation":{"mode":"unmanaged"},"destinations":{"mode":"unmanaged"},"metadataProviders":{"mode":"unmanaged"},"fieldRules":{"mode":"seed","rules":{"narrators":{"enabled":true,"mergeStrategy":"fillMissing","providers":["audible"]}}}}'
BEGIN;
\i :reconcile
COMMIT;

DO $$
BEGIN
    ASSERT (SELECT base_url = 'https://alpha.example/new' FROM request_indexers WHERE name = 'Alpha Torznab'),
           'multi-instance managed indexer must update matching name';
    ASSERT (SELECT base_url = 'https://beta.example' AND NOT enabled FROM request_indexers WHERE name = 'Beta Torznab'),
           'multi-instance managed indexer must leave sibling untouched';
    ASSERT (SELECT value::jsonb #> '{fields,narrators,providers}' = '["audible"]'::jsonb
               AND value::jsonb #> '{keep}' = 'true'::jsonb
            FROM app_settings WHERE key = 'metadata_fetch_preferences'),
           'seed fieldRules must handle existing JSON null fields cleanly';
END $$;

-- Verify idempotency: running the same managed state twice must not bump updated_at.
CREATE TEMP TABLE prev_timestamps AS
SELECT
    (SELECT updated_at FROM request_indexers WHERE name = 'Alpha Torznab') AS idx_ts,
    (SELECT updated_at FROM metadata_http_providers WHERE key = 'openstax') AS meta_ts,
    (SELECT updated_at FROM app_settings WHERE key = 'metadata_fetch_preferences') AS rules_ts;

\set config '{"indexers":{"mode":"managed","items":[{"name":"Alpha Torznab","adapter_type":"torznab","base_url":"https://alpha.example/new","enabled":true,"settings":null}]},"automation":{"mode":"unmanaged"},"destinations":{"mode":"managed","books":"","audiobooks":"/mnt/Spoken Word"},"metadataProviders":{"mode":"managed","items":[{"url":"http://127.0.0.1:17070/openstax","info":{"key":"openstax","version":"3"}}]},"fieldRules":{"mode":"managed","rules":{"narrators":{"enabled":true,"mergeStrategy":"fillMissing","providers":["audible"]}}}}'
BEGIN;
\i :reconcile
COMMIT;

DO $$
BEGIN
    ASSERT (SELECT updated_at FROM request_indexers WHERE name = 'Alpha Torznab') = (SELECT idx_ts FROM prev_timestamps),
           'idempotent managed indexer reconcile must not bump updated_at';
    ASSERT (SELECT updated_at FROM metadata_http_providers WHERE key = 'openstax') = (SELECT meta_ts FROM prev_timestamps),
           'idempotent managed metadataProvider reconcile must not bump updated_at';
    ASSERT (SELECT updated_at FROM app_settings WHERE key = 'metadata_fetch_preferences') = (SELECT rules_ts FROM prev_timestamps),
           'idempotent managed fieldRules reconcile must not bump updated_at';
END $$;

-- 6. Single-transaction atomicity: invalid mode in the last section (fieldRules)
-- must roll back mutations performed by earlier sections in the same reconcile.sql run.
UPDATE app_settings SET value = '' WHERE key IN ('book_request_default_library_audiobook', 'book_request_default_folder_audiobook');
CREATE TEMP TABLE rollback_probe (applied boolean NOT NULL);
INSERT INTO rollback_probe VALUES (false);

\set config '{"indexers":{"mode":"managed","items":[{"name":"Atomic Test","adapter_type":"atomic-test","base_url":"https://atomic.example","enabled":true,"settings":null}]},"automation":{"mode":"managed","librivoxTier":false,"librivoxEnabled":false,"settings":{"book_request_auto_grab_enabled":false}},"destinations":{"mode":"managed","books":"","audiobooks":"/mnt/Spoken Word"},"metadataProviders":{"mode":"managed","items":[{"url":"http://127.0.0.1:19090/atomic-provider","info":{"key":"atomic-provider"}}]},"fieldRules":{"mode":"invalid-mode","rules":{}}}'
\set ON_ERROR_STOP off
BEGIN;
\i :reconcile
INSERT INTO rollback_probe VALUES (true);
COMMIT;
\set ON_ERROR_STOP on

DO $$
BEGIN
    ASSERT (SELECT count(*) = 1 AND bool_and(NOT applied) FROM rollback_probe),
           'invalid fieldRules.mode must abort the transaction before subsequent statements execute';
    ASSERT NOT EXISTS (SELECT 1 FROM request_indexers WHERE adapter_type = 'atomic-test'),
           'indexer insert must roll back when fieldRules fails';
    ASSERT (SELECT value = 'true' FROM app_settings WHERE key = 'book_request_auto_grab_enabled'),
           'automation update must roll back when fieldRules fails';
    ASSERT pg_temp.destination('audiobook') = ARRAY['', ''],
           'destination update must roll back when fieldRules fails';
    ASSERT NOT EXISTS (SELECT 1 FROM metadata_http_providers WHERE key = 'atomic-provider'),
           'metadata provider insert must roll back when fieldRules fails';
END $$;

-- Clean up synthetic fixtures so subsequent BookOrbit startup and auth/setup tests
-- on the same database remain unaffected.
DELETE FROM metadata_http_providers
WHERE key IN ('audiosilo-recordings', 'openstax', 'crossref-books', 'unmanaged-drift');
DELETE FROM users WHERE id = 9999;
DELETE FROM app_settings WHERE key IN (
    'metadata_fetch_preferences',
    'book_request_release_profile_audiobook',
    'book_request_auto_grab_enabled',
    'book_request_default_library_ebook',
    'book_request_default_folder_ebook',
    'book_request_default_library_audiobook',
    'book_request_default_folder_audiobook'
);
DELETE FROM request_indexers
WHERE adapter_type IN ('librivox', 'soulseek', 'libgen', 'custom-search', 'managed-extra', 'torznab');
DELETE FROM library_folders WHERE library_id IN (10, 20);
DELETE FROM libraries WHERE id IN (10, 20);
