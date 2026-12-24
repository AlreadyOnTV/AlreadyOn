package httpapi

// Native availability providers will be wired here once package-manager and
// installer verification are implemented. Build identity alone is insufficient
// to offer an actionable upgrade.
func newGuideUpdateBackend() guideUpdateBackend {
	return guideUpdateBackend{installed: detectInstalledServerBuild()}
}
