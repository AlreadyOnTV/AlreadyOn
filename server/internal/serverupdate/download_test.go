package serverupdate

import (
	"bytes"
	"context"
	"crypto/sha256"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestDownloadRequiresSignedBytes(t *testing.T) {
	payload := []byte("native package")
	a := Artifact{AssetID: 123, Size: int64(len(payload)), SHA256: fmt.Sprintf("%x", sha256.Sum256(payload))}
	for _, test := range []struct {
		name string
		body []byte
		ok   bool
	}{
		{"exact bytes", payload, true},
		{"same length, modified bytes", []byte("native pacKage"), false},
		{"extra bytes", append(bytes.Clone(payload), '!'), false},
		{"incomplete download", payload[:5], false},
	} {
		t.Run(test.name, func(t *testing.T) {
			// Verify the immutable asset route and ask GitHub for binary bytes.
			s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != "/123" || r.Header.Get("Accept") != "application/octet-stream" {
					http.Error(w, "unexpected request", http.StatusBadRequest)
					return
				}
				_, _ = w.Write(test.body)
			}))
			defer s.Close()
			var got bytes.Buffer
			err := download(context.Background(), s.Client(), s.URL+"/", a, &got)
			if (err == nil) != test.ok || (test.ok && !bytes.Equal(got.Bytes(), payload)) {
				t.Fatalf("got %q and error %v", got.Bytes(), err)
			}
		})
	}
}
