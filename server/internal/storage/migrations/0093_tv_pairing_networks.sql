-- +goose Up
/* Preserve existing LAN eligibility until an owner configures trusted subnets. */
ALTER TABLE server_settings ADD COLUMN tv_pairing_network_mode TEXT NOT NULL DEFAULT 'private' CHECK (tv_pairing_network_mode IN ('private', 'allowlist'));
ALTER TABLE server_settings ADD COLUMN tv_pairing_allowed_subnets TEXT NOT NULL DEFAULT '[]';

-- +goose Down
ALTER TABLE server_settings DROP COLUMN tv_pairing_allowed_subnets;
ALTER TABLE server_settings DROP COLUMN tv_pairing_network_mode;
