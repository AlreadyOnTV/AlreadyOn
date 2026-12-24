package playback

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

func TestHLSOriginSharingViolation(t *testing.T) {
	for _, name := range []string{"index.m3u8", "stream-0.m3u8"} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			path := filepath.Join(dir, name)
			want := time.Date(2026, 9, 29, 12, 0, 0, 0, time.UTC)
			if err := os.WriteFile(path, []byte("#EXTM3U\n#EXT-X-PROGRAM-DATE-TIME:"+want.Format(time.RFC3339Nano)+"\n"), 0600); err != nil {
				t.Fatal(err)
			}
			namePtr, err := windows.UTF16PtrFromString(path)
			if err != nil {
				t.Fatal(err)
			}
			// A handle opened without sharing makes Windows reject concurrent reads.
			locked, err := windows.CreateFile(namePtr, windows.GENERIC_READ, 0, nil, windows.OPEN_EXISTING, windows.FILE_ATTRIBUTE_NORMAL, 0)
			if err != nil {
				t.Fatal(err)
			}
			t.Cleanup(func() {
				if locked != windows.InvalidHandle {
					_ = windows.CloseHandle(locked)
				}
			})
			if captured, err := captureHLSOrigin(dir, true); captured || err != nil {
				t.Fatalf("active muxer: captured=%t, err=%v", captured, err)
			}
			if captured, err := captureHLSOrigin(dir, false); captured || !errors.Is(err, windows.ERROR_SHARING_VIOLATION) {
				t.Fatalf("finished muxer: captured=%t, err=%v", captured, err)
			}
			if err := windows.CloseHandle(locked); err != nil {
				t.Fatal(err)
			}
			locked = windows.InvalidHandle
			if captured, err := captureHLSOrigin(dir, false); !captured || err != nil {
				t.Fatalf("after release: captured=%t, err=%v", captured, err)
			}
			if got, err := HLSOrigin(dir); err != nil || !got.Equal(want) {
				t.Fatalf("saved origin = %v, want %v, err=%v", got, want, err)
			}
		})
	}
}
