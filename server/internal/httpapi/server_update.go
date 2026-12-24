package httpapi

import (
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"runtime/debug"
	"strconv"
	"strings"
	"sync"
	"time"
)

type installedServerBuild struct {
	BuildVersion     string `json:"buildVersion"`
	BuildNumber      uint64 `json:"buildNumber,omitempty"`
	SourceRevision   string `json:"sourceRevision"`
	Architecture     string `json:"architecture"`
	InstallationType string `json:"installationType"`
	ReleaseChannel   string `json:"releaseChannel"`
}

// These linker values are set together by an updater-capable native packager.
// An unstamped build never makes an ordering or trust decision from a date alone.
var nativeUpdateBuild, nativeUpdatePublicKey string

var nativeVersionPattern = regexp.MustCompile(`^([0-9]{2}\.[0-9]{2}\.[0-9]{2})(?:-([A-Za-z0-9.]+))?_([0-9a-f]{7})$`)

// Only explicit release stamps identify a channel. A development build or a
// Docker image's date and short SHA cannot establish the owner's channel.
func nativePackageIdentity(stamp string) (version, channel string) {
	match := nativeVersionPattern.FindStringSubmatch(stamp)
	if match == nil {
		return "", ""
	}
	if _, err := time.Parse("2006.01.02", "20"+match[1]); err != nil {
		return "", ""
	}
	version = strings.TrimSuffix(stamp, "_"+match[3])
	if match[2] == "stable" || match[2] == "nightly" {
		channel = match[2]
	}
	return version, channel
}

// Bind the full revision to the running executable's build stamp. Older or
// unstamped builds may only have a short revision, which is insufficient for
// comparing different releases published on the same date.
func runningSourceRevision(stamp string) string {
	_, short, ok := strings.Cut(stamp, "_")
	if !ok || len(short) != 7 {
		return ""
	}
	if info, ok := debug.ReadBuildInfo(); ok {
		for _, setting := range info.Settings {
			if setting.Key == "vcs.revision" && len(setting.Value) == 40 && strings.HasPrefix(setting.Value, short) {
				return setting.Value
			}
		}
	}
	return ""
}

func detectInstalledServerBuild() installedServerBuild {
	stamp := appVersion()
	build := installedServerBuild{BuildVersion: stamp, SourceRevision: runningSourceRevision(stamp), Architecture: runtime.GOARCH, InstallationType: "unsupported"}
	executable, err := os.Executable()
	if err != nil {
		return build
	}
	executable, err = filepath.EvalSymlinks(executable)
	if err != nil {
		return build
	}
	version, channel := nativePackageIdentity(nativeBuildVersion)
	build.InstallationType = serverInstallationType(executable, version)
	// Report the installed release's channel only when installation ownership
	// can be established by the host. A copied native binary is unsupported.
	switch build.InstallationType {
	case "deb", "rpm", "windows":
		build.ReleaseChannel = channel
		if channel != "" {
			if number, err := strconv.ParseUint(nativeUpdateBuild, 10, 53); err == nil {
				build.BuildNumber = number
			}
		}
	}
	return build
}

func handleServerUpdateIdentity() http.HandlerFunc {
	var identity installedServerBuild
	var once sync.Once
	return func(w http.ResponseWriter, r *http.Request) {
		once.Do(func() { identity = detectInstalledServerBuild() })
		w.Header().Set("Cache-Control", "no-store")
		writeJSON(w, http.StatusOK, identity)
	}
}
