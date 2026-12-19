INSERT INTO libraries (id, name) VALUES (10, 'Reading'), (20, 'Listening');
INSERT INTO library_folders (id, library_id, path) VALUES
    (11, 10, '/media/My Books'), (21, 20, '/mnt/Spoken Word');

CREATE FUNCTION pg_temp.destination(medium text) RETURNS text[] LANGUAGE sql AS $$
    SELECT ARRAY[
        (SELECT value FROM app_settings WHERE key = 'book_request_default_library_' || medium),
        (SELECT value FROM app_settings WHERE key = 'book_request_default_folder_' || medium)
    ];
$$;

-- Each startup applies the policy in its own transaction.
BEGIN;
\i :automation
COMMIT;

DO $$
BEGIN
    ASSERT pg_temp.destination('ebook') = ARRAY['10', '11'], 'custom books path must resolve exactly';
    ASSERT pg_temp.destination('audiobook') = ARRAY['20', '21'], 'independent audio path must resolve exactly';
    ASSERT (SELECT value::jsonb = '[]'::jsonb FROM app_settings
            WHERE key = 'book_request_release_profile_audiobook'), 'the LibriVox tier is opt-in';
END $$;

-- A missing managed path clears only its own destination.
\set books ''
\set audiobooks '/unregistered'
\set librivoxTier true
BEGIN;
\i :automation
COMMIT;

DO $$
DECLARE
    profile jsonb;
    librivox_id integer;
BEGIN
    ASSERT pg_temp.destination('ebook') = ARRAY['10', '11'], 'audio-only setup must preserve book destinations';
    ASSERT pg_temp.destination('audiobook') = ARRAY['', ''], 'missing audio folder must clear both IDs';
    ASSERT (SELECT array_agg(adapter_type::text ORDER BY adapter_type) = ARRAY['libgen', 'librivox', 'soulseek']
                   AND bool_and(enabled AND credentials_enc IS NULL)
            FROM request_indexers), 'expected only the selected sources, once each, without credentials';
    ASSERT (SELECT 'pdf' = ANY(string_to_array(settings->>'ebookFormats', ','))
            FROM request_indexers WHERE adapter_type = 'libgen'), 'LibGen must include PDF';

    SELECT id INTO STRICT librivox_id FROM request_indexers WHERE adapter_type = 'librivox';
    SELECT value::jsonb INTO STRICT profile FROM app_settings
    WHERE key = 'book_request_release_profile_audiobook';
    ASSERT jsonb_array_length(profile) = 1
           AND profile #> '{0,conditions,minBitrateKbps}' = '64'::jsonb
           AND profile #> '{0,conditions,indexerIds}' = jsonb_build_array(librivox_id),
           'the 64 kbps tier must apply only to LibriVox';
END $$;

-- A disabled source must not be recreated or produce a tier with an empty
-- indexerIds list: BookOrbit would apply that tier to every source.
UPDATE request_indexers SET enabled = false, name = 'Disabled audio' WHERE adapter_type = 'librivox';

-- The same book folder belongs to two libraries. Never guess between them.
INSERT INTO library_folders (library_id, path) VALUES (20, '/media/My Books');
UPDATE app_settings SET value = '20' WHERE key = 'book_request_default_library_audiobook';
UPDATE app_settings SET value = '21' WHERE key = 'book_request_default_folder_audiobook';
\set books '/media/My Books'
\set audiobooks ''
BEGIN;
\i :automation
COMMIT;

DO $$
BEGIN
    ASSERT pg_temp.destination('ebook') = ARRAY['', ''], 'ambiguous book folder must clear both IDs';
    ASSERT pg_temp.destination('audiobook') = ARRAY['20', '21'], 'books-only setup must preserve audio destinations';
    ASSERT (SELECT count(*) = 1 AND bool_and(NOT enabled AND name = 'Disabled audio')
            FROM request_indexers WHERE adapter_type = 'librivox'), 'startup must preserve source edits';
    ASSERT (SELECT value::jsonb = '[]'::jsonb FROM app_settings
            WHERE key = 'book_request_release_profile_audiobook'), 'disabled LibriVox must not add a tier';
END $$;
