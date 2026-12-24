package httpapi

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"fmt"

	"github.com/alreadyonapp/alreadyon/server/internal/serverupdate"
)

// Discovery has no installer implementation. The preview and a future
// independently authorized native installer can supply that capability.
func newGuideUpdateBackend() guideUpdateBackend {
	installed := detectInstalledServerBuild()
	backend := guideUpdateBackend{installed: installed}
	key, err := base64.StdEncoding.Strict().DecodeString(nativeUpdatePublicKey)
	if installed.BuildNumber != 0 && err == nil && len(key) == ed25519.PublicKeySize {
		backend.source = signedGuideUpdates{installed: installed, client: serverupdate.NewClient(ed25519.PublicKey(key))}
	}
	return backend
}

type signedGuideUpdates struct {
	installed installedServerBuild
	client    *serverupdate.Client
}

func (p signedGuideUpdates) Pending(ctx context.Context) (*guideUpdateCandidate, error) {
	b := p.installed
	m, err := p.client.Feed(ctx, b.ReleaseChannel)
	if err != nil {
		return nil, err
	}
	version, _ := nativePackageIdentity(b.BuildVersion)
	asset, ok := m.Select(b.ReleaseChannel, version, b.InstallationType, b.Architecture, b.BuildNumber)
	if !ok {
		return nil, nil
	}
	return &guideUpdateCandidate{
		ID: fmt.Sprintf("%s:%d:%d", m.Channel, m.Build, asset.AssetID), Version: m.Version,
		BuildNumber: m.Build, ReleaseURL: "https://github.com/" + serverupdate.Repository + "/releases/tag/" + m.Version,
	}, nil
}
