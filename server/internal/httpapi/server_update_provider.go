package httpapi

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"fmt"

	"github.com/alreadyonapp/alreadyon/server/internal/serverupdate"
)

func newGuideUpdateBackend() guideUpdateBackend {
	installed := detectInstalledServerBuild()
	backend := guideUpdateBackend{installed: installed}
	if source, ok := newSignedGuideUpdates(installed); ok {
		backend.source = nativeGuideUpdateSource(source)
	}
	return backend
}

// Both discovery and installation use the trust anchor embedded at packaging.
func newSignedGuideUpdates(installed installedServerBuild) (signedGuideUpdates, bool) {
	key, err := base64.StdEncoding.Strict().DecodeString(nativeUpdatePublicKey)
	if installed.BuildNumber == 0 || err != nil || len(key) != ed25519.PublicKeySize {
		return signedGuideUpdates{}, false
	}
	return signedGuideUpdates{installed: installed, client: serverupdate.NewClient(ed25519.PublicKey(key))}, true
}

type signedGuideUpdates struct {
	installed installedServerBuild
	client    *serverupdate.Client
}

func (p signedGuideUpdates) Pending(ctx context.Context) (*guideUpdateCandidate, error) {
	m, asset, ok, err := p.release(ctx)
	if !ok || err != nil {
		return nil, err
	}
	return &guideUpdateCandidate{
		ID: candidateID(m, asset), Version: m.Version,
		BuildNumber: m.Build, ReleaseURL: "https://github.com/" + serverupdate.Repository + "/releases/tag/" + m.Version,
	}, nil
}

func (p signedGuideUpdates) release(ctx context.Context) (serverupdate.Manifest, serverupdate.Artifact, bool, error) {
	b := p.installed
	m, err := p.client.Feed(ctx, b.ReleaseChannel)
	if err != nil {
		return m, serverupdate.Artifact{}, false, err
	}
	version, _ := nativePackageIdentity(b.BuildVersion)
	asset, ok := m.Select(b.ReleaseChannel, version, b.InstallationType, b.Architecture, b.BuildNumber)
	return m, asset, ok, nil
}

func candidateID(m serverupdate.Manifest, asset serverupdate.Artifact) string {
	return fmt.Sprintf("%s:%d:%d", m.Channel, m.Build, asset.AssetID)
}
