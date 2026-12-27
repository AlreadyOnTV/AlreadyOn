-- +goose Up
-- The username identifies the account, so PIN digests can repeat across users.
-- Copy the digests intact and keep account deletion cascading to its PIN.
CREATE TABLE tv_pairing_pins_new (
    user_id INTEGER PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    pin_digest BLOB NOT NULL
);
INSERT INTO tv_pairing_pins_new (user_id, pin_digest)
    SELECT user_id, pin_digest FROM tv_pairing_pins;
DROP TABLE tv_pairing_pins;
ALTER TABLE tv_pairing_pins_new RENAME TO tv_pairing_pins;

-- +goose Down
-- If accounts share a PIN, the copy fails and Goose rolls back without data loss.
CREATE TABLE tv_pairing_pins_previous (
    user_id INTEGER PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    pin_digest BLOB NOT NULL UNIQUE
);
INSERT INTO tv_pairing_pins_previous (user_id, pin_digest)
    SELECT user_id, pin_digest FROM tv_pairing_pins;
DROP TABLE tv_pairing_pins;
ALTER TABLE tv_pairing_pins_previous RENAME TO tv_pairing_pins;
