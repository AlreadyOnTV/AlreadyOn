package main

import (
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/serverupdate"
)

func TestSignUploadedRelease(t *testing.T) {
	now := time.Date(2026, 12, 23, 12, 0, 0, 0, time.UTC)
	pub, priv, err := ed25519.GenerateKey(nil)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	revision := strings.Repeat("c", 40)
	publicKey := base64.StdEncoding.EncodeToString(pub)
	draft, prerelease := false, true
	release := releaseSnapshot{
		URL: releaseAPI + "100", Tag: "26.12.23-nightly", PublishedAt: now.Add(-time.Minute),
		Draft: &draft, Prerelease: &prerelease,
	}
	// Simulate the retained package files and GitHub's uploaded asset metadata.
	upload := func(name string, data []byte) packageArtifact {
		t.Helper()
		if err := os.WriteFile(filepath.Join(dir, name), data, 0600); err != nil {
			t.Fatal(err)
		}
		id := len(release.Assets) + 10
		digest := fmt.Sprintf("%x", sha256.Sum256(data))
		release.Assets = append(release.Assets, releaseAsset{
			ID: uint64(id), Name: name, URL: fmt.Sprintf("%sassets/%d", releaseAPI, id),
			State: "uploaded", Size: int64(len(data)), Digest: "sha256:" + digest,
		})
		return packageArtifact{File: name, SHA256: digest}
	}
	provenance := packageProvenance{Revision: revision, Version: release.Tag, Dirty: &draft, Build: 42, PublicKey: publicKey}
	writeProvenance := func(name string, artifacts map[string]packageArtifact) {
		t.Helper()
		provenance.Artifacts = artifacts
		raw, err := json.Marshal(provenance)
		if err != nil {
			t.Fatal(err)
		}
		upload(name, raw)
	}
	deb := upload("alreadyon_"+release.Tag+"_amd64.deb", []byte("deb fixture"))
	rpm := upload("alreadyon-"+release.Tag+".x86_64.rpm", []byte("rpm fixture"))
	exe := upload("AlreadyOn-"+release.Tag+"-windows-x64.exe", []byte("exe fixture"))
	writeProvenance("native-release.json", map[string]packageArtifact{"deb": deb, "rpm": rpm})
	writeProvenance("windows-release.json", map[string]packageArtifact{"exe": exe})

	m, err := buildManifest(release, dir, revision, publicKey, now)
	if err != nil {
		t.Fatal(err)
	}
	signed, err := serverupdate.Sign(m, priv, now)
	if err != nil {
		t.Fatal(err)
	}
	verified, err := serverupdate.Verify(signed, pub, now)
	if err != nil {
		t.Fatal(err)
	}
	if a, ok := verified.Select("nightly", release.Tag, "windows", "amd64", 41); !ok || a.AssetID != 12 || a.SHA256 != exe.SHA256 {
		t.Fatalf("unexpected signed Windows candidate: %+v, %v", a, ok)
	}
	if _, err := buildManifest(release, dir, revision, "unexpected key", now); err == nil {
		t.Fatal("signed a feed for packages using a different verification key")
	}
	provenance.Build++
	release.Assets = slices.Delete(release.Assets, 4, 5)
	writeProvenance("windows-release.json", map[string]packageArtifact{"exe": exe})
	if _, err := buildManifest(release, dir, revision, publicKey, now); err == nil {
		t.Fatal("accepted packages with inconsistent build numbers")
	}
	provenance.Build--
	release.Assets = slices.Delete(release.Assets, 4, 5)
	writeProvenance("windows-release.json", map[string]packageArtifact{"exe": exe})
	if err := os.WriteFile(filepath.Join(dir, deb.File), []byte("deb altered"), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := buildManifest(release, dir, revision, publicKey, now); err == nil {
		t.Fatal("signed package bytes different from the uploaded digest")
	}
}
