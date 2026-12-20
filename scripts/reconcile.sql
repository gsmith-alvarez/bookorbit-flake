-- Unified single-transaction reconciliation for BookOrbit state.
--
-- Invoke inside ONE transaction:
--   psql -X -w -1 --set=ON_ERROR_STOP=1 --set=config="$json" --file=scripts/reconcile.sql
--
-- JSON schema for :'config':
-- {
--   "indexers": {
--     "mode": "managed" | "seed" | "unmanaged",
--     "items": [
--       {
--         "name": "Library Genesis",
--         "adapter_type": "libgen",
--         "adopt_from": "My source",                       // optional previous name, managed only
--         "base_url": "https://libgen.li",
--         "enabled": true,
--         "settings": { "ebookFormats": "epub,pdf,azw3" }   // optional object or null
--       }
--     ]
--   },
--   "automation": {
--     "mode": "managed" | "seed" | "unmanaged",
--     "librivoxTier": false,                                // optional boolean (default false)
--     "librivoxEnabled": false,                             // optional boolean (default false)
--     "settings": {                                         // non-destination book_request_* keys
--       "book_request_release_profile_audiobook": []
--     }
--   },
--   "destinations": {
--     "mode": "managed" | "seed" | "unmanaged",
--     "books": "/media/My Books",                           // optional string; "" leaves untouched
--     "audiobooks": "/mnt/Spoken Word"                      // optional string; "" leaves untouched
--   },
--   "metadataProviders": {
--     "mode": "managed" | "seed" | "unmanaged",
--     "items": [
--       {
--         "url": "http://127.0.0.1:6063/openstax",
--         "info": { "key": "openstax", ... }
--       }
--     ]
--   },
--   "fieldRules": {
--     "mode": "managed" | "seed" | "unmanaged",
--     "rules": {
--       "<field>": {
--         "enabled": true,
--         "mergeStrategy": "fillMissing",
--         "providers": ["provider-a", "provider-b"]
--       }
--     }
--   }
-- }
--
-- All 5 section keys are required; use {"mode": "unmanaged"} to skip a section.
-- Each section validates its own mode and payload before mutating rows so a
-- failure in any section rolls back the entire transaction cleanly.

SET LOCAL bookorbit.reconcile_config = :'config';

-- 1. Request indexers (bundled and declarative extraIndexers).
DO $$
DECLARE
    v_cfg jsonb;
    v_section jsonb;
    v_mode text;
    v_items jsonb;
    v_dup text;
    desired record;
    existing request_indexers%ROWTYPE;
    v_bad text;
BEGIN
    v_cfg := current_setting('bookorbit.reconcile_config')::jsonb;
    IF jsonb_typeof(v_cfg) <> 'object' THEN
        RAISE EXCEPTION 'reconcile config must be a JSON object';
    END IF;
    IF NOT (v_cfg ? 'indexers') OR jsonb_typeof(v_cfg->'indexers') <> 'object' THEN
        RAISE EXCEPTION 'reconcile section "indexers" must be a JSON object';
    END IF;
    v_section := v_cfg->'indexers';
    IF jsonb_typeof(v_section->'mode') IS DISTINCT FROM 'string'
       OR (v_section->>'mode') NOT IN ('managed', 'seed', 'unmanaged') THEN
        RAISE EXCEPTION 'invalid mode % for section "indexers"; expected managed, seed, or unmanaged',
            coalesce(v_section->'mode', 'null'::jsonb);
    END IF;
    v_mode := v_section->>'mode';
    IF v_mode = 'unmanaged' THEN
        RETURN;
    END IF;

    v_items := coalesce(v_section->'items', '[]'::jsonb);
    IF jsonb_typeof(v_items) = 'null' THEN
        v_items := '[]'::jsonb;
    END IF;
    IF jsonb_typeof(v_items) <> 'array' THEN
        RAISE EXCEPTION 'indexers.items must be a JSON array';
    END IF;

    SELECT item::text INTO v_bad
    FROM jsonb_array_elements(v_items) AS item
    WHERE jsonb_typeof(item) <> 'object'
       OR jsonb_typeof(item->'name') IS DISTINCT FROM 'string'
       OR btrim(item->>'name') = ''
       OR jsonb_typeof(item->'adapter_type') IS DISTINCT FROM 'string'
       OR btrim(item->>'adapter_type') = ''
       OR jsonb_typeof(item->'base_url') IS DISTINCT FROM 'string'
       OR btrim(item->>'base_url') = ''
       OR (item ? 'adopt_from' AND (v_mode <> 'managed'
           OR jsonb_typeof(item->'adopt_from') <> 'string' OR btrim(item->>'adopt_from') = ''))
       OR ((item ? 'enabled') AND jsonb_typeof(item->'enabled') NOT IN ('boolean', 'null'))
       OR ((item ? 'settings') AND jsonb_typeof(item->'settings') NOT IN ('object', 'null'))
    LIMIT 1;
    IF v_bad IS NOT NULL THEN
        RAISE EXCEPTION 'invalid indexer entry: %', v_bad;
    END IF;

    -- A row must not be claimed by two declarations, including through a rename.
    SELECT lower(source.name) INTO v_dup
    FROM jsonb_array_elements(v_items) AS item
    CROSS JOIN LATERAL (VALUES (item->>'name'), (item->>'adopt_from')) AS source(name)
    WHERE source.name IS NOT NULL
    GROUP BY lower(source.name)
    HAVING count(*) > 1
    LIMIT 1;
    IF v_dup IS NOT NULL THEN
        RAISE EXCEPTION 'duplicate indexer name in indexers.items: %', v_dup;
    END IF;

    IF v_mode = 'seed' THEN
        -- Insert missing adapter_type once; preserve UI edits, credentials_enc and disabled flags.
        INSERT INTO request_indexers (name, adapter_type, base_url, enabled, settings)
        SELECT item.name, item.adapter_type, item.base_url, coalesce(item.enabled, true), item.settings
        FROM jsonb_to_recordset(v_items) AS item(
            name text,
            adapter_type text,
            base_url text,
            enabled boolean,
            settings jsonb
        )
        WHERE NOT EXISTS (
            SELECT 1 FROM request_indexers i WHERE i.adapter_type = item.adapter_type
        )
        ON CONFLICT (lower(name)) DO NOTHING;
    ELSE
        -- An adapter can have multiple independent accounts. Only names identify rows.
        FOR desired IN
            SELECT name, adopt_from, adapter_type, base_url, coalesce(enabled, true) AS enabled, settings
            FROM jsonb_to_recordset(v_items) AS item(
                name text, adopt_from text, adapter_type text, base_url text, enabled boolean, settings jsonb
            )
        LOOP
            BEGIN
                SELECT * INTO STRICT existing FROM request_indexers
                WHERE lower(name) IN (lower(desired.name), lower(desired.adopt_from))
                FOR UPDATE;
            EXCEPTION
                WHEN no_data_found THEN
                    INSERT INTO request_indexers (name, adapter_type, base_url, enabled, settings)
                    VALUES (desired.name, desired.adapter_type, desired.base_url, desired.enabled, desired.settings);
                    CONTINUE;
                WHEN too_many_rows THEN
                    RAISE EXCEPTION 'cannot adopt indexer %: target % already exists', desired.adopt_from, desired.name;
            END;

            IF existing.manager_id IS NOT NULL THEN
                RAISE EXCEPTION 'refusing to manage manager-owned indexer %', existing.name;
            ELSIF existing.adapter_type <> desired.adapter_type THEN
                RAISE EXCEPTION 'refusing to change adapter_type for indexer %', existing.name;
            ELSIF existing.credentials_enc IS NOT NULL AND existing.base_url <> desired.base_url THEN
                RAISE EXCEPTION 'remove saved credentials before changing the URL of indexer %', existing.name;
            END IF;

            UPDATE request_indexers
            SET name = desired.name, base_url = desired.base_url, enabled = desired.enabled,
                settings = desired.settings, updated_at = now()
            WHERE id = existing.id
              AND (name, base_url, enabled, settings) IS DISTINCT FROM
                  (desired.name, desired.base_url, desired.enabled, desired.settings);
        END LOOP;
    END IF;
END $$;

-- 2. Request automation settings (book_request_* keys and optional LibriVox tier).
DO $$
DECLARE
    v_cfg jsonb;
    v_section jsonb;
    v_mode text;
    v_librivox_tier boolean;
    v_librivox_enabled boolean;
    v_settings jsonb;
    v_bad_key text;
    v_profile_type text;
BEGIN
    v_cfg := current_setting('bookorbit.reconcile_config')::jsonb;
    IF NOT (v_cfg ? 'automation') OR jsonb_typeof(v_cfg->'automation') <> 'object' THEN
        RAISE EXCEPTION 'reconcile section "automation" must be a JSON object';
    END IF;
    v_section := v_cfg->'automation';
    IF jsonb_typeof(v_section->'mode') IS DISTINCT FROM 'string'
       OR (v_section->>'mode') NOT IN ('managed', 'seed', 'unmanaged') THEN
        RAISE EXCEPTION 'invalid mode % for section "automation"; expected managed, seed, or unmanaged',
            coalesce(v_section->'mode', 'null'::jsonb);
    END IF;
    v_mode := v_section->>'mode';
    IF v_mode = 'unmanaged' THEN
        RETURN;
    END IF;

    IF (v_section ? 'librivoxTier') AND jsonb_typeof(v_section->'librivoxTier') NOT IN ('boolean', 'null') THEN
        RAISE EXCEPTION 'automation.librivoxTier must be a boolean';
    END IF;
    IF (v_section ? 'librivoxEnabled') AND jsonb_typeof(v_section->'librivoxEnabled') NOT IN ('boolean', 'null') THEN
        RAISE EXCEPTION 'automation.librivoxEnabled must be a boolean';
    END IF;
    v_librivox_tier := coalesce((v_section->>'librivoxTier')::boolean, false);
    v_librivox_enabled := coalesce((v_section->>'librivoxEnabled')::boolean, false);

    v_settings := coalesce(v_section->'settings', '{}'::jsonb);
    IF jsonb_typeof(v_settings) = 'null' THEN
        v_settings := '{}'::jsonb;
    END IF;
    IF jsonb_typeof(v_settings) <> 'object' THEN
        RAISE EXCEPTION 'automation.settings must be a JSON object';
    END IF;

    SELECT key INTO v_bad_key
    FROM jsonb_object_keys(v_settings) AS key
    WHERE key NOT LIKE 'book_request_%'
       OR key LIKE 'book_request_default_library_%'
       OR key LIKE 'book_request_default_folder_%'
    LIMIT 1;
    IF v_bad_key IS NOT NULL THEN
        RAISE EXCEPTION 'invalid automation setting key %: expected non-destination book_request_* key', v_bad_key;
    END IF;

    IF v_settings ? 'book_request_release_profile_audiobook' THEN
        v_profile_type := jsonb_typeof(v_settings->'book_request_release_profile_audiobook');
        IF v_profile_type <> 'array' THEN
            RAISE EXCEPTION 'automation.settings.book_request_release_profile_audiobook must be a JSON array';
        END IF;
    END IF;

    IF v_mode = 'seed' THEN
        WITH librivox AS (
            -- An empty indexerIds array means *all* sources. Omit the tier instead.
            SELECT jsonb_agg(id ORDER BY id) AS ids
            FROM request_indexers
            WHERE adapter_type = 'librivox' AND enabled
              AND v_librivox_tier AND v_librivox_enabled
        ), desired AS (
            SELECT key, CASE
                WHEN key = 'book_request_release_profile_audiobook' AND ids IS NOT NULL THEN
                    (value::jsonb || jsonb_build_object(
                        'id', 'bea6f7b4-2152-4bea-b52a-3a09c47c88bc',
                        'name', 'LibriVox',
                        'conditions', jsonb_build_object(
                            'formats', jsonb_build_array('mp3'),
                            'languages', jsonb_build_array('en'),
                            'minBitrateKbps', 64,
                            'indexerIds', ids
                        )
                    ))::text
                ELSE value
            END AS value
            FROM jsonb_each_text(v_settings) CROSS JOIN librivox
        )
        INSERT INTO app_settings (key, value)
        SELECT key, value FROM desired
        ON CONFLICT (key) DO NOTHING;
    ELSE
        WITH librivox AS (
            -- An empty indexerIds array means *all* sources. Omit the tier instead.
            SELECT jsonb_agg(id ORDER BY id) AS ids
            FROM request_indexers
            WHERE adapter_type = 'librivox' AND enabled
              AND v_librivox_tier AND v_librivox_enabled
        ), desired AS (
            SELECT key, CASE
                WHEN key = 'book_request_release_profile_audiobook' AND ids IS NOT NULL THEN
                    (value::jsonb || jsonb_build_object(
                        'id', 'bea6f7b4-2152-4bea-b52a-3a09c47c88bc',
                        'name', 'LibriVox',
                        'conditions', jsonb_build_object(
                            'formats', jsonb_build_array('mp3'),
                            'languages', jsonb_build_array('en'),
                            'minBitrateKbps', 64,
                            'indexerIds', ids
                        )
                    ))::text
                ELSE value
            END AS value
            FROM jsonb_each_text(v_settings) CROSS JOIN librivox
        )
        MERGE INTO app_settings AS current_settings
        USING desired ON current_settings.key = desired.key
        WHEN MATCHED AND current_settings.value <> desired.value THEN
            UPDATE SET value = desired.value, updated_at = now()
        WHEN NOT MATCHED THEN
            INSERT (key, value) VALUES (desired.key, desired.value);
    END IF;
END $$;

-- 3. Default request library/folder destinations with ambiguity safeguard.
DO $$
DECLARE
    v_cfg jsonb;
    v_section jsonb;
    v_mode text;
    v_books text;
    v_audiobooks text;
BEGIN
    v_cfg := current_setting('bookorbit.reconcile_config')::jsonb;
    IF NOT (v_cfg ? 'destinations') OR jsonb_typeof(v_cfg->'destinations') <> 'object' THEN
        RAISE EXCEPTION 'reconcile section "destinations" must be a JSON object';
    END IF;
    v_section := v_cfg->'destinations';
    IF jsonb_typeof(v_section->'mode') IS DISTINCT FROM 'string'
       OR (v_section->>'mode') NOT IN ('managed', 'seed', 'unmanaged') THEN
        RAISE EXCEPTION 'invalid mode % for section "destinations"; expected managed, seed, or unmanaged',
            coalesce(v_section->'mode', 'null'::jsonb);
    END IF;
    v_mode := v_section->>'mode';
    IF v_mode = 'unmanaged' THEN
        RETURN;
    END IF;

    IF (v_section ? 'books') AND jsonb_typeof(v_section->'books') NOT IN ('string', 'null') THEN
        RAISE EXCEPTION 'destinations.books must be a string or null';
    END IF;
    IF (v_section ? 'audiobooks') AND jsonb_typeof(v_section->'audiobooks') NOT IN ('string', 'null') THEN
        RAISE EXCEPTION 'destinations.audiobooks must be a string or null';
    END IF;
    v_books := coalesce(v_section->>'books', '');
    v_audiobooks := coalesce(v_section->>'audiobooks', '');

    IF v_mode = 'seed' THEN
        -- Only seed/fill a medium when both library and folder are missing or '' so
        -- we never pair a newly resolved folder ID with an existing UI library ID.
        WITH roots(medium, path) AS (
            VALUES ('ebook', v_books), ('audiobook', v_audiobooks)
        ), resolved AS (
            SELECT medium,
                   CASE WHEN count(f.id) = 1 THEN min(f.library_id)::text ELSE '' END AS library_id,
                   CASE WHEN count(f.id) = 1 THEN min(f.id)::text ELSE '' END AS folder_id
            FROM roots LEFT JOIN library_folders f ON f.path = roots.path
            WHERE roots.path <> ''
            GROUP BY medium
        ), eligible AS (
            SELECT r.medium, r.library_id, r.folder_id
            FROM resolved r
            WHERE coalesce((SELECT value FROM app_settings WHERE key = 'book_request_default_library_' || r.medium), '') = ''
              AND coalesce((SELECT value FROM app_settings WHERE key = 'book_request_default_folder_' || r.medium), '') = ''
        ), desired AS (
            SELECT 'book_request_default_library_' || medium AS key, library_id AS value FROM eligible
            UNION ALL
            SELECT 'book_request_default_folder_' || medium AS key, folder_id AS value FROM eligible
        )
        MERGE INTO app_settings AS current_settings
        USING desired ON current_settings.key = desired.key
        WHEN MATCHED AND current_settings.value = '' AND desired.value <> '' THEN
            UPDATE SET value = desired.value, updated_at = now()
        WHEN NOT MATCHED THEN
            INSERT (key, value) VALUES (desired.key, desired.value);
    ELSE
        -- BookOrbit stores an unset destination as two empty strings. Never guess when
        -- a folder is missing (first setup) or belongs to more than one library.
        WITH roots(medium, path) AS (
            VALUES ('ebook', v_books), ('audiobook', v_audiobooks)
        ), resolved AS (
            SELECT medium,
                   CASE WHEN count(f.id) = 1 THEN min(f.library_id)::text ELSE '' END AS library_id,
                   CASE WHEN count(f.id) = 1 THEN min(f.id)::text ELSE '' END AS folder_id
            FROM roots LEFT JOIN library_folders f ON f.path = roots.path
            WHERE roots.path <> ''
            GROUP BY medium
        ), desired AS (
            SELECT 'book_request_default_library_' || medium AS key, library_id AS value FROM resolved
            UNION ALL
            SELECT 'book_request_default_folder_' || medium AS key, folder_id AS value FROM resolved
        )
        MERGE INTO app_settings AS current_settings
        USING desired ON current_settings.key = desired.key
        WHEN MATCHED AND current_settings.value <> desired.value THEN
            UPDATE SET value = desired.value, updated_at = now()
        WHEN NOT MATCHED THEN
            INSERT (key, value) VALUES (desired.key, desired.value);
    END IF;
END $$;

-- 4. External HTTP metadata providers (never touching authorization_enc).
DO $$
DECLARE
    v_cfg jsonb;
    v_section jsonb;
    v_mode text;
    v_items jsonb;
    v_bad text;
BEGIN
    v_cfg := current_setting('bookorbit.reconcile_config')::jsonb;
    IF NOT (v_cfg ? 'metadataProviders') OR jsonb_typeof(v_cfg->'metadataProviders') <> 'object' THEN
        RAISE EXCEPTION 'reconcile section "metadataProviders" must be a JSON object';
    END IF;
    v_section := v_cfg->'metadataProviders';
    IF jsonb_typeof(v_section->'mode') IS DISTINCT FROM 'string'
       OR (v_section->>'mode') NOT IN ('managed', 'seed', 'unmanaged') THEN
        RAISE EXCEPTION 'invalid mode % for section "metadataProviders"; expected managed, seed, or unmanaged',
            coalesce(v_section->'mode', 'null'::jsonb);
    END IF;
    v_mode := v_section->>'mode';
    IF v_mode = 'unmanaged' THEN
        RETURN;
    END IF;

    v_items := coalesce(v_section->'items', '[]'::jsonb);
    IF jsonb_typeof(v_items) = 'null' THEN
        v_items := '[]'::jsonb;
    END IF;
    IF jsonb_typeof(v_items) <> 'array' THEN
        RAISE EXCEPTION 'metadataProviders.items must be a JSON array';
    END IF;

    SELECT item::text INTO v_bad
    FROM jsonb_array_elements(v_items) AS item
    WHERE jsonb_typeof(item) <> 'object'
       OR jsonb_typeof(item->'url') IS DISTINCT FROM 'string'
       OR btrim(item->>'url') = ''
       OR jsonb_typeof(item->'info') IS DISTINCT FROM 'object'
       OR jsonb_typeof(item->'info'->'key') IS DISTINCT FROM 'string'
       OR btrim(item->'info'->>'key') = ''
    LIMIT 1;
    IF v_bad IS NOT NULL THEN
        RAISE EXCEPTION 'invalid metadataProvider entry: %', v_bad;
    END IF;

    IF v_mode = 'seed' THEN
        -- Keep administrator-owned endpoints and disabled flags; refresh drifted loopback metadata only.
        INSERT INTO metadata_http_providers AS existing
            (key, base_url, enabled, allow_private_address, timeout_ms, info, info_fetched_at)
        SELECT info->>'key', url, true, true, 20000, info, now()
        FROM jsonb_to_recordset(v_items) AS provider(url text, info jsonb)
        ON CONFLICT (key) DO UPDATE SET
            base_url = excluded.base_url,
            info = excluded.info,
            info_fetched_at = now(),
            updated_at = now()
        WHERE existing.created_by IS NULL
          AND existing.authorization_enc IS NULL
          AND existing.base_url ~ ('^http://127[.]0[.]0[.]1:[0-9]+/' || existing.key || '$')
          AND (existing.base_url <> excluded.base_url OR existing.info IS DISTINCT FROM excluded.info);
    ELSE
        -- managed: reconcile declared provider endpoints and settings without touching authorization_enc.
        INSERT INTO metadata_http_providers AS existing
            (key, base_url, enabled, allow_private_address, timeout_ms, info, info_fetched_at)
        SELECT info->>'key', url, true, true, 20000, info, now()
        FROM jsonb_to_recordset(v_items) AS provider(url text, info jsonb)
        ON CONFLICT (key) DO UPDATE SET
            base_url = excluded.base_url,
            enabled = true,
            allow_private_address = true,
            timeout_ms = 20000,
            info = excluded.info,
            info_fetched_at = now(),
            updated_at = now()
        WHERE (existing.authorization_enc IS NULL OR existing.base_url = excluded.base_url)
          AND (existing.base_url IS DISTINCT FROM excluded.base_url
               OR existing.enabled IS DISTINCT FROM true
               OR existing.allow_private_address IS DISTINCT FROM true
               OR existing.timeout_ms IS DISTINCT FROM 20000
               OR existing.info IS DISTINCT FROM excluded.info);

        -- ON CONFLICT locked every declared row, including those skipped above.
        SELECT p.key INTO v_bad
        FROM jsonb_to_recordset(v_items) AS provider(url text, info jsonb)
        JOIN metadata_http_providers p ON p.key = provider.info->>'key'
        WHERE p.authorization_enc IS NOT NULL AND p.base_url <> provider.url
        LIMIT 1;
        IF FOUND THEN
            RAISE EXCEPTION 'remove saved authorization before changing the URL of metadata provider %', v_bad;
        END IF;
    END IF;
END $$;

-- 5. Global metadata field rules (app_settings key = 'metadata_fetch_preferences').
DO $$
DECLARE
    v_cfg jsonb;
    v_section jsonb;
    v_mode text;
    v_rules jsonb;
    v_bad_field text;
BEGIN
    v_cfg := current_setting('bookorbit.reconcile_config')::jsonb;
    IF NOT (v_cfg ? 'fieldRules') OR jsonb_typeof(v_cfg->'fieldRules') <> 'object' THEN
        RAISE EXCEPTION 'reconcile section "fieldRules" must be a JSON object';
    END IF;
    v_section := v_cfg->'fieldRules';
    IF jsonb_typeof(v_section->'mode') IS DISTINCT FROM 'string'
       OR (v_section->>'mode') NOT IN ('managed', 'seed', 'unmanaged') THEN
        RAISE EXCEPTION 'invalid mode % for section "fieldRules"; expected managed, seed, or unmanaged',
            coalesce(v_section->'mode', 'null'::jsonb);
    END IF;
    v_mode := v_section->>'mode';
    IF v_mode = 'unmanaged' THEN
        RETURN;
    END IF;

    v_rules := coalesce(v_section->'rules', '{}'::jsonb);
    IF jsonb_typeof(v_rules) = 'null' THEN
        v_rules := '{}'::jsonb;
    END IF;
    IF jsonb_typeof(v_rules) <> 'object' THEN
        RAISE EXCEPTION 'fieldRules.rules must be a JSON object';
    END IF;

    SELECT key INTO v_bad_field
    FROM jsonb_each(v_rules) AS rule
    WHERE jsonb_typeof(rule.value) <> 'object'
    LIMIT 1;
    IF v_bad_field IS NOT NULL THEN
        RAISE EXCEPTION 'fieldRules.rules.% must be a JSON object', v_bad_field;
    END IF;

    IF v_rules = '{}'::jsonb THEN
        RETURN;
    END IF;

    IF v_mode = 'seed' THEN
        -- Insert only declared fields absent from existing preferences->'fields'.
        -- (v_rules || existing) lets existing UI-edited keys win over defaults.
        INSERT INTO app_settings AS prefs (key, value)
        VALUES ('metadata_fetch_preferences', jsonb_build_object('fields', v_rules)::text)
        ON CONFLICT (key) DO UPDATE SET
            value = jsonb_set(
                prefs.value::jsonb,
                '{fields}',
                v_rules || CASE
                    WHEN jsonb_typeof(prefs.value::jsonb->'fields') = 'object'
                    THEN prefs.value::jsonb->'fields'
                    ELSE '{}'::jsonb
                END
            )::text,
            updated_at = now()
        WHERE EXISTS (
            SELECT 1
            FROM jsonb_each(v_rules) AS rule
            WHERE NOT (
                (CASE
                    WHEN jsonb_typeof(prefs.value::jsonb->'fields') = 'object'
                    THEN prefs.value::jsonb->'fields'
                    ELSE '{}'::jsonb
                END) ? rule.key
            )
        );
    ELSE
        -- managed: replace only declared fields; compare arrays in order so priority changes apply.
        INSERT INTO app_settings AS prefs (key, value)
        VALUES ('metadata_fetch_preferences', jsonb_build_object('fields', v_rules)::text)
        ON CONFLICT (key) DO UPDATE SET
            value = jsonb_set(
                prefs.value::jsonb,
                '{fields}',
                (CASE
                    WHEN jsonb_typeof(prefs.value::jsonb->'fields') = 'object'
                    THEN prefs.value::jsonb->'fields'
                    ELSE '{}'::jsonb
                END) || v_rules
            )::text,
            updated_at = now()
        WHERE EXISTS (
            SELECT 1
            FROM jsonb_each(v_rules) AS rule
            WHERE (CASE
                WHEN jsonb_typeof(prefs.value::jsonb->'fields') = 'object'
                THEN prefs.value::jsonb->'fields'
                ELSE '{}'::jsonb
            END)->rule.key IS DISTINCT FROM rule.value
        );
    END IF;
END $$;
