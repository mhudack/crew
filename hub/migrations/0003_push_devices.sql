-- Registered push notification devices (APNs) and recent notification deduplication

CREATE TABLE IF NOT EXISTS push_devices (
  email TEXT NOT NULL REFERENCES accounts(email) ON DELETE CASCADE,
  device_token TEXT NOT NULL,
  platform TEXT NOT NULL DEFAULT 'ios',
  environment TEXT NOT NULL DEFAULT 'production',
  label TEXT NOT NULL DEFAULT '',
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (email, device_token)
);

CREATE INDEX IF NOT EXISTS idx_push_devices_email ON push_devices(email);

CREATE TABLE IF NOT EXISTS push_notifications (
  id TEXT PRIMARY KEY,
  email TEXT NOT NULL,
  created_at INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_push_notifications_created_at ON push_notifications(created_at);
