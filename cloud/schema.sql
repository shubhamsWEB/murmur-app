-- Murmur Cloud's database (Cloudflare D1): who has signed in, on which devices, and how much of this month's
-- allowance each account has used. No audio, no text, nothing anyone said: only counts.

CREATE TABLE IF NOT EXISTS accounts (
  id TEXT PRIMARY KEY,
  email TEXT NOT NULL UNIQUE,
  created INTEGER NOT NULL
);

-- A device signed in to an account (the app's own random install id, never a hardware id).
CREATE TABLE IF NOT EXISTS devices (
  device TEXT NOT NULL,
  account TEXT NOT NULL,
  month TEXT NOT NULL,          -- the month it signed in to this account ("2026-12"): a device can't keep switching
  created INTEGER NOT NULL,
  last_seen INTEGER NOT NULL,
  PRIMARY KEY (device, account)
);
CREATE INDEX IF NOT EXISTS devices_by_account ON devices (account);

-- Sign-in codes: only a hash of each, for ten minutes, five tries.
CREATE TABLE IF NOT EXISTS codes (
  email TEXT PRIMARY KEY,
  hash TEXT NOT NULL,
  expires INTEGER NOT NULL,
  tries INTEGER NOT NULL DEFAULT 0
);

-- Spending, in paise: per account per month, and everyone's per day (the cap that keeps the credits from draining).
CREATE TABLE IF NOT EXISTS usage (
  account TEXT NOT NULL,
  month TEXT NOT NULL,
  paise REAL NOT NULL DEFAULT 0,
  speech_seconds REAL NOT NULL DEFAULT 0,
  requests INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (account, month)
);
CREATE TABLE IF NOT EXISTS daily (
  day TEXT PRIMARY KEY,
  paise REAL NOT NULL DEFAULT 0
);

-- How often an address asked for codes or made accounts (hashed, kept for a day): stops a script making many.
CREATE TABLE IF NOT EXISTS limits (
  key TEXT NOT NULL,
  hour TEXT NOT NULL,
  count INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (key, hour)
);
