CREATE TABLE IF NOT EXISTS fuel_guilds (
  ns text NOT NULL, id text NOT NULL, state jsonb NOT NULL,
  PRIMARY KEY (ns, id)
);
ALTER TABLE fuel_accounts ADD COLUMN IF NOT EXISTS guild_id text;
CREATE INDEX IF NOT EXISTS fuel_members_by_guild ON fuel_accounts(ns,guild_id) WHERE guild_id IS NOT NULL;
