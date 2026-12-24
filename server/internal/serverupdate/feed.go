// Package serverupdate authenticates native upgrade metadata and selects a
// compatible release. Reading a feed never downloads or executes an installer.
package serverupdate

import (
	"bytes"
	"crypto/ed25519"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"regexp"
	"strings"
	"time"
)

const (
	Repository      = "AlreadyOnTV/AlreadyOn"
	Schema          = 1
	MaxBuildNumber  = 1<<53 - 1 // preserve exact integers in the WebUI
	MaxFeedBytes    = 32 << 10
	MaxLifetime     = 30 * 24 * time.Hour
	signatureDomain = "AlreadyOn native update feed v1\n"
)

type Artifact struct {
	Format  string `json:"format"`
	Arch    string `json:"architecture"`
	Name    string `json:"name"`
	AssetID uint64 `json:"assetId"`
	Size    int64  `json:"size"`
	SHA256  string `json:"sha256"`
}

// Manifest is one channel's verified release. Asset IDs distinguish successive
// uploads even when a date tag and its human-readable filenames are reused.
type Manifest struct {
	Schema     int        `json:"schema"`
	Repository string     `json:"repository"`
	Channel    string     `json:"channel"`
	Version    string     `json:"version"`
	Build      uint64     `json:"build"`
	Revision   string     `json:"sourceRevision"`
	IssuedAt   time.Time  `json:"issuedAt"`
	ExpiresAt  time.Time  `json:"expiresAt"`
	Artifacts  []Artifact `json:"artifacts"`
}

type envelope struct {
	Payload   []byte `json:"payload"`
	Signature []byte `json:"signature"`
}

var (
	revisionPattern = regexp.MustCompile(`^[a-f0-9]{40}$`)
	digestPattern   = regexp.MustCompile(`^[a-f0-9]{64}$`)
)

func ValidChannel(channel string) bool { return channel == "stable" || channel == "nightly" }

func versionDate(channel, version string) (string, bool) {
	date, ok := strings.CutSuffix(version, "-"+channel)
	if !ok || !ValidChannel(channel) || len(date) != 8 {
		return "", false
	}
	_, err := time.Parse("2006.01.02", "20"+date)
	return date, err == nil
}

// ArtifactTarget recognizes the exact names produced by native packaging.
// The feed cannot name another repository, an arbitrary file or a custom URL.
func ArtifactTarget(version, name string) (format, arch string, ok bool) {
	for _, target := range [...]struct{ arch, rpmArch string }{{"amd64", "x86_64"}, {"arm64", "aarch64"}} {
		if name == "alreadyon_"+version+"_"+target.arch+".deb" {
			return "deb", target.arch, true
		}
		if name == "alreadyon-"+version+"."+target.rpmArch+".rpm" {
			return "rpm", target.arch, true
		}
	}
	if name == "AlreadyOn-"+version+"-windows-x64.exe" {
		return "windows", "amd64", true
	}
	return "", "", false
}

func (m Manifest) validate(now time.Time) error {
	if m.Schema != Schema || m.Repository != Repository || !revisionPattern.MatchString(m.Revision) || m.Build == 0 || m.Build > MaxBuildNumber {
		return errors.New("invalid update feed identity")
	}
	if _, ok := versionDate(m.Channel, m.Version); !ok {
		return errors.New("invalid update feed channel or version")
	}
	if m.IssuedAt.IsZero() || m.IssuedAt.After(now.Add(5*time.Minute)) || !m.ExpiresAt.After(now) || !m.ExpiresAt.After(m.IssuedAt) || m.ExpiresAt.Sub(m.IssuedAt) > MaxLifetime {
		return errors.New("update feed is expired or has an invalid validity window")
	}
	if len(m.Artifacts) == 0 || len(m.Artifacts) > 5 {
		return errors.New("invalid update artifact count")
	}
	targets := make(map[string]bool)
	ids := make(map[uint64]bool)
	for _, a := range m.Artifacts {
		format, arch, ok := ArtifactTarget(m.Version, a.Name)
		target := a.Format + "/" + a.Arch
		if !ok || format != a.Format || arch != a.Arch || targets[target] || a.AssetID == 0 || ids[a.AssetID] || a.Size < 1 || a.Size >= 2<<30 || !digestPattern.MatchString(a.SHA256) {
			return fmt.Errorf("invalid or duplicate update artifact for %q", target)
		}
		targets[target], ids[a.AssetID] = true, true
	}
	return nil
}

// Sign wraps the exact JSON bytes so clients need no JSON canonicalization.
func Sign(m Manifest, key ed25519.PrivateKey, now time.Time) ([]byte, error) {
	if len(key) != ed25519.PrivateKeySize {
		return nil, errors.New("invalid update signing key")
	}
	if err := m.validate(now); err != nil {
		return nil, err
	}
	payload, err := json.Marshal(m)
	if err != nil {
		return nil, err
	}
	return json.Marshal(envelope{Payload: payload, Signature: ed25519.Sign(key, signedBytes(payload))})
}

func signedBytes(payload []byte) []byte { return append([]byte(signatureDomain), payload...) }

func Verify(data []byte, key ed25519.PublicKey, now time.Time) (Manifest, error) {
	m, err := verifiedManifest(data, key)
	if err != nil {
		return m, err
	}
	return m, m.validate(now)
}

// CheckPublication keeps an expired predecessor useful for ordering without
// allowing clients to accept that old document as an installable update.
func CheckPublication(previous []byte, key ed25519.PublicKey, next Manifest) error {
	m, err := verifiedManifest(previous, key)
	if err != nil {
		return err
	}
	if err := m.validate(m.IssuedAt); err != nil {
		return err
	}
	oldDate, _ := versionDate(m.Channel, m.Version)
	newDate, valid := versionDate(next.Channel, next.Version)
	if !valid || m.Channel != next.Channel || newDate < oldDate || next.Build < m.Build || next.IssuedAt.Before(m.IssuedAt) {
		return errors.New("native feed publication would roll back the channel")
	}
	if next.Build == m.Build && !sameBuild(next, m) {
		return errors.New("native feed publication would change the identity of an existing build")
	}
	return nil
}

func verifiedManifest(data []byte, key ed25519.PublicKey) (Manifest, error) {
	var m Manifest
	if len(data) > MaxFeedBytes || len(key) != ed25519.PublicKeySize {
		return m, errors.New("invalid update feed size or trust key")
	}
	var e envelope
	if err := decode(data, &e); err != nil {
		return m, err
	}
	if !ed25519.Verify(key, signedBytes(e.Payload), e.Signature) {
		return m, errors.New("invalid update feed signature")
	}
	if err := decode(e.Payload, &m); err != nil {
		return m, err
	}
	return m, nil
}

func decode(data []byte, dest any) error {
	d := json.NewDecoder(bytes.NewReader(data))
	d.DisallowUnknownFields()
	if err := d.Decode(dest); err != nil {
		return err
	}
	if err := d.Decode(new(any)); !errors.Is(err, io.EOF) {
		return errors.New("unexpected data after update feed JSON")
	}
	return nil
}

// Select compares both the signed build counter and calendar date. An older
// date, a different channel, or an unstamped installed build cannot upgrade.
func (m Manifest) Select(channel, installedVersion, format, arch string, installedBuild uint64) (Artifact, bool) {
	installedDate, installedOK := versionDate(channel, installedVersion)
	feedDate, feedOK := versionDate(m.Channel, m.Version)
	if channel != m.Channel || !installedOK || !feedOK || feedDate < installedDate || installedBuild == 0 || m.Build <= installedBuild {
		return Artifact{}, false
	}
	for _, artifact := range m.Artifacts {
		if artifact.Format == format && artifact.Arch == arch {
			return artifact, true
		}
	}
	return Artifact{}, false
}
