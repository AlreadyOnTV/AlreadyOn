// Platform: Linux package identity tests.
package httpapi

import "testing"

func TestInstalledRPMMatchesExactBuild(t *testing.T) {
	for _, test := range []struct {
		version, query string
		want           bool
	}{
		{"26.12.23-nightly", "alreadyon\t26.12.23-nightly.fc45", true},
		{"26.12.23-nightly", "alreadyon\t26.12.23-nightly", true},
		{"26.12.23-nightly", "alreadyon\t26.12.23-nightly.1.fc45", false},
		{"26.12.23-stable", "alreadyon\t26.12.23-nightly.fc45", false},
		{"26.12.23-nightly", "unrelated\t26.12.23-nightly.fc45", false},
		{"26.12.23-nightly", "alreadyon\t26.12.24-nightly.fc45", false},
		{"26.12.23", "alreadyon\t26.12.23-1.fc45", true},
	} {
		if got := matchesInstalledRPM(test.version, test.query); got != test.want {
			t.Errorf("%q %q: got %v, want %v", test.version, test.query, got, test.want)
		}
	}
}
