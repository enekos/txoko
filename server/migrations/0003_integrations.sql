-- Integrations: personal access tokens (txk_…) and incoming webhooks.
-- Only SHA-256 hashes of secrets are stored; plaintext is shown exactly once.

CREATE TABLE api_tokens (
  id TEXT PRIMARY KEY,
  user_id TEXT NOT NULL,
  name TEXT NOT NULL,
  token_hash TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  last_used_at INTEGER,
  revoked_at INTEGER
);
CREATE INDEX idx_api_tokens_hash ON api_tokens(token_hash);
CREATE INDEX idx_api_tokens_user ON api_tokens(user_id);

-- Each webhook posts as its own bot user (users.kind = 'bot'), so clients
-- render author/avatar with zero special cases.
CREATE TABLE webhooks (
  id TEXT PRIMARY KEY,
  workspace_id TEXT NOT NULL,
  channel_id TEXT NOT NULL,
  bot_user_id TEXT NOT NULL,
  name TEXT NOT NULL,
  token_hash TEXT NOT NULL,
  created_by TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  revoked_at INTEGER
);
CREATE INDEX idx_webhooks_hash ON webhooks(token_hash);
CREATE INDEX idx_webhooks_ws ON webhooks(workspace_id);
