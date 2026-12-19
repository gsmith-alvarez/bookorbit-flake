-- Each startup applies the policy in its own transaction.
BEGIN;
\i :automation
COMMIT;
BEGIN;
\i :automation
COMMIT;

DO $$
DECLARE
    profile jsonb;
    librivox_id integer;
BEGIN
    ASSERT (SELECT array_agg(adapter_type::text ORDER BY adapter_type) = ARRAY['libgen', 'librivox']
                   AND bool_and(enabled AND credentials_enc IS NULL)
            FROM request_indexers), 'expected only the two selected sources, once each, without credentials';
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
BEGIN;
\i :automation
COMMIT;

DO $$
BEGIN
    ASSERT (SELECT count(*) = 1 AND bool_and(NOT enabled AND name = 'Disabled audio')
            FROM request_indexers WHERE adapter_type = 'librivox'), 'startup must preserve source edits';
    ASSERT (SELECT value::jsonb = '[]'::jsonb FROM app_settings
            WHERE key = 'book_request_release_profile_audiobook'), 'disabled LibriVox must not add a tier';
END $$;
