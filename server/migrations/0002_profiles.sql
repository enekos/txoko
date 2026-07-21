-- Profiles: bio + avatar on users; `kind` distinguishes humans from webhook
-- bot users (used by the integrations milestone). Avatars are small
-- (client-downscaled, ≤ 128 KiB) so a D1 blob beats provisioning R2.
ALTER TABLE users ADD COLUMN bio TEXT NOT NULL DEFAULT '';
ALTER TABLE users ADD COLUMN kind TEXT NOT NULL DEFAULT 'user';
ALTER TABLE users ADD COLUMN avatar BLOB;
ALTER TABLE users ADD COLUMN avatar_type TEXT;
ALTER TABLE users ADD COLUMN avatar_etag TEXT;
