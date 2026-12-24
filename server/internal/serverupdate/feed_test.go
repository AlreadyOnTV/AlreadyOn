package serverupdate

import (
	"context"
	"crypto/ed25519"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

var fixtureTime = time.Date(2026, 12, 23, 12, 0, 0, 0, time.UTC)

func fixtureManifest(channel string) Manifest {
	version := "26.12.23-" + channel
	m := Manifest{
		Schema: Schema, Repository: Repository, Channel: channel, Version: version, Build: 42,
		Revision: strings.Repeat("a", 40), IssuedAt: fixtureTime, ExpiresAt: fixtureTime.Add(time.Hour),
	}
	// Include both architecture spellings used by the Linux package managers.
	for i, name := range []string{
		"alreadyon_" + version + "_amd64.deb", "alreadyon_" + version + "_arm64.deb",
		"alreadyon-" + version + ".x86_64.rpm", "alreadyon-" + version + ".aarch64.rpm",
		"AlreadyOn-" + version + "-windows-x64.exe",
	} {
		format, arch, _ := ArtifactTarget(version, name)
		m.Artifacts = append(m.Artifacts, Artifact{format, arch, name, uint64(i + 1), 123, strings.Repeat("b", 64)})
	}
	return m
}

func signFixture(t *testing.T, m Manifest, key ed25519.PrivateKey) []byte {
	t.Helper()
	signed, err := Sign(m, key, fixtureTime)
	if err != nil {
		t.Fatal(err)
	}
	return signed
}

func TestVerifiedReleaseSelection(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	for _, channel := range []string{"stable", "nightly"} {
		m, err := Verify(signFixture(t, fixtureManifest(channel), priv), pub, fixtureTime)
		if err != nil {
			t.Fatal(err)
		}
		for _, test := range []struct {
			version, format, arch string
			build, id             uint64
		}{
			{m.Version, "deb", "amd64", 41, 1},
			{m.Version, "deb", "arm64", 41, 2},
			{m.Version, "rpm", "amd64", 41, 3},
			{m.Version, "rpm", "arm64", 41, 4},
			{m.Version, "windows", "amd64", 41, 5},
			{"26.12.22-" + channel, "windows", "amd64", 41, 5},
			{m.Version, "windows", "arm64", 41, 0},
			{m.Version, "windows", "amd64", 42, 0},
			{m.Version, "windows", "amd64", 43, 0},
			{m.Version, "windows", "amd64", 0, 0},
			{m.Version, "docker", "amd64", 41, 0},
			{"26.12.24-" + channel, "windows", "amd64", 41, 0},
		} {
			a, ok := m.Select(channel, test.version, test.format, test.arch, test.build)
			if a.AssetID != test.id || ok != (test.id != 0) {
				t.Errorf("%s %+v: got id %d, selected %v", channel, test, a.AssetID, ok)
			}
		}
		other := map[string]string{"stable": "nightly", "nightly": "stable"}[channel]
		if _, ok := m.Select(other, "26.12.23-"+other, "deb", "amd64", 41); ok {
			t.Fatal("cross-channel release was selected")
		}
	}
}

func TestFeedRejectsUntrustedMetadata(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	other, _, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	m := fixtureManifest("nightly")
	signed := signFixture(t, m, priv)
	var e envelope
	if err := json.Unmarshal(signed, &e); err != nil {
		t.Fatal(err)
	}
	e.Payload[0] ^= 0x01
	modified, err := json.Marshal(e)
	if err != nil {
		t.Fatal(err)
	}
	for _, test := range []struct {
		name string
		data []byte
		key  ed25519.PublicKey
		now  time.Time
	}{
		{"wrong key", signed, other, fixtureTime},
		{"modified payload", modified, pub, fixtureTime},
		{"expired", signed, pub, m.ExpiresAt},
		{"future issuance", signed, pub, m.IssuedAt.Add(-6 * time.Minute)},
		{"oversized", make([]byte, MaxFeedBytes+1), pub, fixtureTime},
	} {
		t.Run(test.name, func(t *testing.T) {
			if _, err := Verify(test.data, test.key, test.now); err == nil {
				t.Fatal("untrusted feed accepted")
			}
		})
	}
	m.Artifacts[1].AssetID = m.Artifacts[0].AssetID
	if _, err := Sign(m, priv, fixtureTime); err == nil {
		t.Fatal("duplicate release asset ID accepted")
	}
	m = fixtureManifest("nightly")
	m.Artifacts[0].Name = "../" + m.Artifacts[0].Name
	if _, err := Sign(m, priv, fixtureTime); err == nil {
		t.Fatal("unexpected artifact path accepted")
	}
}

func TestFeedClientRejectsRollbackAndExpiresCache(t *testing.T) {
	pub, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	m := fixtureManifest("nightly")
	current := signFixture(t, m, priv)
	m.Build--
	rollback := signFixture(t, m, priv)
	stable := signFixture(t, fixtureManifest("stable"), priv)
	var requests atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/stable.json":
			// For a channel mismatch, return valid content signed for Nightly.
			_, _ = w.Write(current)
		case "/nightly.json":
			switch requests.Add(1) {
			case 1:
				_, _ = w.Write(current)
			case 2:
				_, _ = w.Write(rollback)
			default:
				_, _ = w.Write(stable)
			}
		default:
			http.Error(w, fmt.Sprintf("unexpected path %s", r.URL.Path), http.StatusNotFound)
		}
	}))
	defer server.Close()
	now := fixtureTime
	client := NewClient(pub)
	client.base = server.URL + "/"
	client.now = func() time.Time { return now }
	ctx := context.Background()
	check := func(want uint64) {
		t.Helper()
		got, err := client.Feed(ctx, "nightly")
		if err != nil || got.Build != want {
			t.Fatalf("got build %d, error %v; want %d", got.Build, err, want)
		}
	}
	check(42)
	check(42)
	if requests.Load() != 1 {
		t.Fatal("fresh feed was fetched again")
	}
	now = now.Add(5 * time.Minute)
	check(42)
	if requests.Load() != 2 {
		t.Fatal("feed did not recheck")
	}
	if _, err := client.Feed(ctx, "stable"); err == nil {
		t.Fatal("valid signature for the wrong channel was accepted")
	}
	now = m.ExpiresAt
	if _, err := client.Feed(ctx, "nightly"); err == nil {
		t.Fatal("expired cached feed still available")
	}
}

func TestPublicationPreventsRollbackAfterExpiration(t *testing.T) {
	publicKey, key, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	old := fixtureManifest("stable")
	signed := signFixture(t, old, key)
	next := fixtureManifest("stable")
	next.IssuedAt = old.ExpiresAt.Add(time.Hour)
	next.ExpiresAt = next.IssuedAt.Add(time.Hour)
	// A dormant channel may refresh its exact release beyond the old expiry.
	if err := CheckPublication(signed, publicKey, next); err != nil {
		t.Fatal(err)
	}
	next.Artifacts[0].AssetID = 1000
	if err := CheckPublication(signed, publicKey, next); err == nil {
		t.Fatal("same build replaced with different assets")
	}
	next.Build++
	if err := CheckPublication(signed, publicKey, next); err != nil {
		t.Fatal(err)
	}
	next.Build = old.Build - 1
	if err := CheckPublication(signed, publicKey, next); err == nil {
		t.Fatal("older build accepted after predecessor expiration")
	}
}
