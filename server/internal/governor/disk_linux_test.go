// Platform: Linux physical block ancestry and read accounting tests.
package governor

import (
	"os"
	"path/filepath"
	"sort"
	"strings"
	"testing"
)

func TestReadBytesAndBackingDisks(t *testing.T) {
	if n, ok := parseReadBytes("rchar: 777\nread_bytes: 512\nwrite_bytes: 12\n"); !ok || n != 512 {
		t.Fatal(n, ok)
	}
	if _, ok := parseReadBytes("rchar: 777\n"); ok {
		t.Fatal("logical reads alone cannot establish physical storage demand")
	}
	root := t.TempDir()
	for _, name := range []string{"dm", "md", "sda", "sdb"} {
		if err := os.MkdirAll(filepath.Join(root, name, "slaves"), 0755); err != nil {
			t.Fatal(err)
		}
	}
	for _, name := range []string{"sda", "sdb"} {
		if err := os.Mkdir(filepath.Join(root, name, "device"), 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(filepath.Join(root, name), filepath.Join(root, "md", "slaves", name)); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.Symlink(filepath.Join(root, "md"), filepath.Join(root, "dm", "slaves", "md")); err != nil {
		t.Fatal(err)
	}
	got, ok := physicalBackingDisks(filepath.Join(root, "dm"), 0)
	sort.Strings(got)
	if !ok || strings.Join(got, ",") != "sda,sdb" {
		t.Fatal(got, ok)
	}
}
