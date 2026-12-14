package storage

import (
	"testing"

	"github.com/pressly/goose/v3"
)

// Exercise an upgrade of an existing database with customized server settings.
func TestTVPairingNetworksMigrationPreservesSettings(t *testing.T) {
	db, err := Open(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer db.Close()
	goose.SetBaseFS(migrationsFS)
	defer goose.SetBaseFS(nil)
	if err := goose.DownTo(db.DB, "migrations", 92); err != nil {
		t.Fatal(err)
	}
	if _, err := db.Exec(`UPDATE server_settings SET server_name = 'Fixture Server', transcoding = 'intel' WHERE id = 1`); err != nil {
		t.Fatal(err)
	}
	if err := migrate(db.DB); err != nil {
		t.Fatal(err)
	}
	var name, transcoding, mode, subnets string
	err = db.QueryRow(`SELECT server_name, transcoding, tv_pairing_network_mode, tv_pairing_allowed_subnets FROM server_settings WHERE id = 1`).
		Scan(&name, &transcoding, &mode, &subnets)
	if err != nil {
		t.Fatal(err)
	}
	if name != "Fixture Server" || transcoding != "intel" || mode != "private" || subnets != "[]" {
		t.Fatalf("unexpected settings after upgrading: %q %q %q %q", name, transcoding, mode, subnets)
	}
}
