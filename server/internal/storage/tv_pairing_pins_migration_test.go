package storage

import (
	"strings"
	"testing"

	"github.com/alreadyonapp/alreadyon/server/internal/auth"
	"github.com/pressly/goose/v3"
)

// Exercise a legacy pairing PIN through upgrade and a rollback that cannot
// represent the new data, then verify the database's account deletion cascade.
func TestAccountTVPairingPINMigration(t *testing.T) {
	db, err := Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	goose.SetBaseFS(migrationsFS)
	defer goose.SetBaseFS(nil)
	if err := goose.DownTo(db.DB, "migrations", 95); err != nil {
		t.Fatal(err)
	}
	ctx := t.Context()
	owner, err := auth.CreateAccount(ctx, db.DB, "owner", "synthetic-owner-pass")
	if err != nil {
		t.Fatal(err)
	}
	viewer, err := auth.CreateUser(ctx, db.DB, auth.NewUser{Username: "viewer", Password: "synthetic-viewer-pass", Role: auth.RoleViewer})
	if err != nil {
		t.Fatal(err)
	}
	const pin = "001234"
	if err := auth.SetTVPIN(ctx, db.DB, owner.ID, pin); err != nil {
		t.Fatal(err)
	}
	if err := migrate(db.DB); err != nil {
		t.Fatal(err)
	}
	assertPairing := func(account auth.User) {
		t.Helper()
		got, ok, err := auth.AuthenticateTVPIN(ctx, db.DB, account.Username, pin)
		if err != nil || !ok || got.ID != account.ID {
			t.Fatalf("authenticate %s: user %d, ok=%t, err=%v", account.Username, got.ID, ok, err)
		}
	}
	assertPairing(owner)
	if err := auth.SetTVPIN(ctx, db.DB, viewer.ID, pin); err != nil {
		t.Fatal(err)
	}
	goose.SetBaseFS(migrationsFS)
	if err := goose.DownTo(db.DB, "migrations", 95); err == nil || !strings.Contains(err.Error(), "UNIQUE constraint failed") {
		t.Fatalf("rollback must reject unrepresentable shared PINs: %v", err)
	}
	assertPairing(owner)
	assertPairing(viewer)

	if _, err := db.Exec(`DELETE FROM users WHERE id = ?`, viewer.ID); err != nil {
		t.Fatal(err)
	}
	if exists, err := auth.HasTVPIN(ctx, db.DB, viewer.ID); err != nil || exists {
		t.Fatalf("account deletion must cascade to its PIN: exists=%t, err=%v", exists, err)
	}
	assertPairing(owner)
}
