-- Seed missing sources once. Preserve UI edits, credentials and disabled sources.
INSERT INTO request_indexers (name, adapter_type, base_url, enabled, settings)
SELECT name, adapter_type, base_url, true, settings
FROM (VALUES
    ('LibriVox', 'librivox', 'https://librivox.org', NULL),
    ('Soulseek (slskd)', 'soulseek', 'https://github.com/slskd/slskd', NULL),
    ('Project Gutenberg', 'project-gutenberg', 'https://gutenberg.pglaf.org/cache/epub', NULL),
    ('Standard Ebooks', 'standard-ebooks', 'https://standardebooks.org', NULL),
    ('AudiobookBay', 'audiobookbay', 'https://audiobookbay.lu', NULL),
    -- Without a saved list LibGen falls back to legacy formats that omit PDF.
    ('Library Genesis', 'libgen', 'https://libgen.li', '{"ebookFormats":"epub,pdf,azw3"}'::jsonb)
) AS source(name, adapter_type, base_url, settings)
WHERE :'sources'::jsonb ? source.adapter_type AND NOT EXISTS (
    SELECT FROM request_indexers i WHERE i.adapter_type = source.adapter_type
)
ON CONFLICT (lower(name)) DO NOTHING;

-- BookOrbit stores an unset destination as two empty strings. Never guess when
-- a folder is missing (first setup) or belongs to more than one library.
WITH roots(medium, path) AS (
    VALUES ('ebook', :'books'), ('audiobook', :'audiobooks')
), destinations AS (
    SELECT medium,
           CASE WHEN count(f.id) = 1 THEN min(f.library_id)::text ELSE '' END AS library_id,
           CASE WHEN count(f.id) = 1 THEN min(f.id)::text ELSE '' END AS folder_id
    FROM roots LEFT JOIN library_folders f ON f.path = roots.path
    WHERE roots.path <> '' -- Leave unconfigured media under UI control.
    GROUP BY medium
), librivox AS (
    -- An empty indexerIds array means *all* sources. Omit the tier instead.
    SELECT jsonb_agg(id ORDER BY id) AS ids
    FROM request_indexers WHERE adapter_type = 'librivox' AND enabled
      AND :'librivoxTier'::boolean AND :'sources'::jsonb ? 'librivox'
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
    FROM jsonb_each_text(:'settings'::jsonb) CROSS JOIN librivox
    UNION ALL
    SELECT 'book_request_default_library_' || medium, library_id FROM destinations
    UNION ALL
    SELECT 'book_request_default_folder_' || medium, folder_id FROM destinations
)
MERGE INTO app_settings AS current_settings
USING desired ON current_settings.key = desired.key
WHEN MATCHED AND current_settings.value <> desired.value THEN
    UPDATE SET value = desired.value, updated_at = now()
WHEN NOT MATCHED THEN
    INSERT (key, value) VALUES (desired.key, desired.value);
