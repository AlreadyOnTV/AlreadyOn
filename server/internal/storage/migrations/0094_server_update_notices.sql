-- +goose Up
/* A 30-day snooze follows the owner across browsers and guide devices. */
CREATE TABLE server_update_notices (
    user_id INTEGER PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    snoozed_until INTEGER NOT NULL DEFAULT 0
);

-- +goose Down
DROP TABLE server_update_notices;
