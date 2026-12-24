-- +goose Up
-- The window and attempted day are local to the server, shared by all owners.
CREATE TABLE windows_update_automation (
    id INTEGER PRIMARY KEY CHECK (id = 1),
    enabled INTEGER NOT NULL DEFAULT 0 CHECK (enabled IN (0, 1)),
    window_start TEXT NOT NULL DEFAULT '03:00',
    window_end TEXT NOT NULL DEFAULT '05:00',
    attempted_window TEXT NOT NULL DEFAULT ''
);
INSERT INTO windows_update_automation (id) VALUES (1);

-- +goose Down
DROP TABLE windows_update_automation;
