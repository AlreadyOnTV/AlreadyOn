-- +goose Up
/* Owner choices follow the account across browsers and guide devices. */
CREATE TABLE server_update_notices (
    user_id INTEGER PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    dismissed_candidate TEXT NOT NULL DEFAULT '',
    snoozed_until INTEGER NOT NULL DEFAULT 0
);

-- +goose Down
DROP TABLE server_update_notices;
