-- Keep administrator-owned endpoints and disabled flags. Field rules are never seeded.
INSERT INTO metadata_http_providers AS existing
    (key, base_url, enabled, allow_private_address, timeout_ms, info, info_fetched_at)
SELECT info->>'key', url, true, true, 20000, info, now()
FROM jsonb_to_recordset(:'providers'::jsonb) AS provider(url text, info jsonb)
ON CONFLICT (key) DO UPDATE SET
    base_url = excluded.base_url, info = excluded.info, info_fetched_at = now(), updated_at = now()
WHERE existing.created_by IS NULL AND existing.authorization_enc IS NULL
  AND existing.base_url ~ ('^http://127[.]0[.]0[.]1:[0-9]+/' || existing.key || '$')
  AND (existing.base_url <> excluded.base_url OR existing.info IS DISTINCT FROM excluded.info);
