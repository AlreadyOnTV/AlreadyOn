package httpapi

import (
	"encoding/json"
	"net/http/httptest"
	"runtime"
	"testing"
)

func TestNativePackageIdentity(t *testing.T) {
	for _, test := range []struct{ stamp, version, channel string }{
		{"26.12.23-nightly_2cb9a25", "26.12.23-nightly", "nightly"},
		{"26.12.23-stable_2cb9a25", "26.12.23-stable", "stable"},
		{"26.12.23-dev.2cb9a25_2cb9a25", "26.12.23-dev.2cb9a25", ""},
		{"26.12.23_2cb9a25", "26.12.23", ""},
		{"26.02.30-nightly_2cb9a25", "", ""},
		{"26.12.23-nightly_invalid", "", ""},
		{"", "", ""},
	} {
		version, channel := nativePackageIdentity(test.stamp)
		if version != test.version || channel != test.channel {
			t.Errorf("%q: got version %q channel %q, want %q %q", test.stamp, version, channel, test.version, test.channel)
		}
	}
}

func TestServerUpdateIdentityPreview(t *testing.T) {
	// A stamped executable outside the registered installation must not be
	// presented as a native service just because it was built for that OS.
	previous := nativeBuildVersion
	t.Cleanup(func() { nativeBuildVersion = previous })
	nativeBuildVersion = "26.12.23-nightly_2cb9a25"
	response := httptest.NewRecorder()
	NewRouter(t.TempDir(), t.TempDir(), openTestDB(t)).ServeHTTP(response, httptest.NewRequest("GET", "/api/admin/server-updates", nil))
	var build installedServerBuild
	if err := json.Unmarshal(response.Body.Bytes(), &build); err != nil {
		t.Fatal(err)
	}
	if response.Code != 200 || build.BuildVersion != nativeBuildVersion || build.Architecture != runtime.GOARCH || build.InstallationType != "unsupported" || build.ReleaseChannel != "" {
		t.Fatalf("unexpected identity: %+v (HTTP %d)", build, response.Code)
	}
}
