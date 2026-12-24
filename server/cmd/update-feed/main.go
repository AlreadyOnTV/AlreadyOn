// Command update-feed signs release metadata offline using package provenance
// and a GitHub Releases API snapshot from the validated publication.
package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/alreadyonapp/alreadyon/server/internal/serverupdate"
)

const releaseAPI = "https://api.github.com/repos/" + serverupdate.Repository + "/releases/"

type releaseAsset struct {
	ID     uint64 `json:"id"`
	Name   string `json:"name"`
	URL    string `json:"url"`
	State  string `json:"state"`
	Size   int64  `json:"size"`
	Digest string `json:"digest"`
}

type releaseSnapshot struct {
	URL         string         `json:"url"`
	Tag         string         `json:"tag_name"`
	Draft       *bool          `json:"draft"`
	Prerelease  *bool          `json:"prerelease"`
	PublishedAt time.Time      `json:"published_at"`
	Assets      []releaseAsset `json:"assets"`
}

type packageArtifact struct {
	File   string `json:"file"`
	SHA256 string `json:"sha256"`
}

type packageProvenance struct {
	Revision  string                     `json:"source_revision"`
	Version   string                     `json:"version"`
	Dirty     *bool                      `json:"source_dirty"`
	Build     uint64                     `json:"update_build"`
	PublicKey string                     `json:"update_public_key"`
	Artifacts map[string]packageArtifact `json:"artifacts"`
}

func readKey(path string) (ed25519.PrivateKey, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	block, rest := pem.Decode(raw)
	if block == nil || block.Type != "PRIVATE KEY" || strings.TrimSpace(string(rest)) != "" {
		return nil, errors.New("expected an Ed25519 PKCS#8 PEM private key")
	}
	key, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, errors.New("unable to parse signing key")
	}
	edKey, ok := key.(ed25519.PrivateKey)
	if !ok {
		return nil, errors.New("expected an Ed25519 private key")
	}
	return edKey, nil
}

func readJSON(path string, dest any) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, dest)
}

func uploadedFiles(release releaseSnapshot) (map[string]releaseAsset, error) {
	assets := make(map[string]releaseAsset, len(release.Assets))
	for _, asset := range release.Assets {
		if _, exists := assets[asset.Name]; exists {
			return nil, fmt.Errorf("duplicate release asset %q", asset.Name)
		}
		assets[asset.Name] = asset
	}
	return assets, nil
}

// Compare the retained bytes with the uploaded digest and immutable asset ID.
// A package replaced during same-day publication must have a new feed build.
func verifyFile(directory, name string, uploaded map[string]releaseAsset, limit int64, dest io.Writer) (releaseAsset, error) {
	asset := uploaded[name]
	if filepath.Base(name) != name || asset.State != "uploaded" || asset.ID == 0 || asset.Size < 1 || asset.Size > limit ||
		asset.URL != releaseAPI+"assets/"+strconv.FormatUint(asset.ID, 10) {
		return asset, fmt.Errorf("missing or invalid release asset %q", name)
	}
	f, err := os.Open(filepath.Join(directory, name))
	if err != nil {
		return asset, err
	}
	defer f.Close()
	hash := sha256.New()
	size, err := io.Copy(io.MultiWriter(hash, dest), io.LimitReader(f, asset.Size+1))
	if err != nil {
		return asset, err
	}
	if size != asset.Size || asset.Digest != "sha256:"+hex.EncodeToString(hash.Sum(nil)) {
		return asset, fmt.Errorf("local bytes differ from uploaded release asset %q", name)
	}
	return asset, nil
}

func buildManifest(release releaseSnapshot, directory, revision, publicKey string, now time.Time) (serverupdate.Manifest, error) {
	_, channel, _ := strings.Cut(release.Tag, "-")
	manifest := serverupdate.Manifest{
		Schema: serverupdate.Schema, Repository: serverupdate.Repository,
		Channel: channel, Version: release.Tag, Revision: revision,
		IssuedAt: now, ExpiresAt: now.Add(serverupdate.MaxLifetime),
	}
	releaseID, err := strconv.ParseUint(strings.TrimPrefix(release.URL, releaseAPI), 10, 64)
	if !serverupdate.ValidChannel(channel) || !strings.HasPrefix(release.URL, releaseAPI) || err != nil || releaseID == 0 ||
		release.Draft == nil || *release.Draft || release.Prerelease == nil || *release.Prerelease != (channel == "nightly") ||
		release.PublishedAt.IsZero() || release.PublishedAt.After(now) {
		return manifest, errors.New("expected a published AlreadyOn Stable or Nightly release")
	}
	uploaded, err := uploadedFiles(release)
	if err != nil {
		return manifest, err
	}
	for _, group := range []struct {
		provenance string
		formats    []string
	}{
		{"native-release.json", []string{"deb", "rpm"}},
		{"windows-release.json", []string{"exe"}},
	} {
		var provenanceJSON bytes.Buffer
		if _, err := verifyFile(directory, group.provenance, uploaded, serverupdate.MaxFeedBytes, &provenanceJSON); err != nil {
			return manifest, err
		}
		var provenance packageProvenance
		if err := json.Unmarshal(provenanceJSON.Bytes(), &provenance); err != nil {
			return manifest, err
		}
		if provenance.Dirty == nil || *provenance.Dirty || provenance.Revision != revision || provenance.Version != release.Tag ||
			provenance.PublicKey != publicKey || provenance.Build == 0 || (manifest.Build != 0 && provenance.Build != manifest.Build) {
			return manifest, fmt.Errorf("unexpected release provenance in %s", group.provenance)
		}
		manifest.Build = provenance.Build
		for _, kind := range group.formats {
			item := provenance.Artifacts[kind]
			format, arch, ok := serverupdate.ArtifactTarget(release.Tag, item.File)
			expected := kind
			if kind == "exe" {
				expected = "windows"
			}
			if !ok || format != expected {
				return manifest, fmt.Errorf("invalid %s filename in %s", kind, group.provenance)
			}
			asset, err := verifyFile(directory, item.File, uploaded, (2<<30)-1, io.Discard)
			if err != nil {
				return manifest, err
			}
			digest := strings.TrimPrefix(asset.Digest, "sha256:")
			if digest != item.SHA256 {
				return manifest, fmt.Errorf("provenance digest differs for %s", item.File)
			}
			manifest.Artifacts = append(manifest.Artifacts, serverupdate.Artifact{
				Format: format, Arch: arch, Name: asset.Name, AssetID: asset.ID, Size: asset.Size, SHA256: digest,
			})
		}
	}
	return manifest, nil
}

func run() error {
	keyPath := flag.String("key", "", "Ed25519 PKCS#8 PEM private key")
	showPublic := flag.Bool("public-key", false, "print the matching raw public key in base64")
	snapshotPath := flag.String("release", "", "saved GitHub Releases API response for the published tag")
	assets := flag.String("assets", "", "directory containing the validated packages and provenance")
	revision := flag.String("source", "", "validated 40-character source commit")
	previousPath := flag.String("previous", "", "currently published signed channel feed, including an expired feed")
	flag.Parse()
	if *keyPath == "" || flag.NArg() != 0 {
		return errors.New("supply -key and use -help for usage")
	}
	key, err := readKey(*keyPath)
	if err != nil {
		return err
	}
	verificationKey := key.Public().(ed25519.PublicKey)
	publicKey := base64.StdEncoding.EncodeToString(verificationKey)
	if *showPublic {
		_, err = fmt.Fprintln(os.Stdout, publicKey)
		return err
	}
	if *snapshotPath == "" || *assets == "" || *revision == "" {
		return errors.New("signing requires -release, -assets and -source")
	}
	var release releaseSnapshot
	if err := readJSON(*snapshotPath, &release); err != nil {
		return err
	}
	now := time.Now().UTC().Truncate(time.Second)
	m, err := buildManifest(release, *assets, *revision, publicKey, now)
	if err != nil {
		return err
	}
	if *previousPath != "" {
		previous, err := os.ReadFile(*previousPath)
		if err != nil {
			return err
		}
		if err := serverupdate.CheckPublication(previous, verificationKey, m); err != nil {
			return err
		}
	}
	signed, err := serverupdate.Sign(m, key, now)
	if err != nil {
		return err
	}
	_, err = fmt.Fprintln(os.Stdout, string(signed))
	return err
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "update-feed:", err)
		os.Exit(1)
	}
}
