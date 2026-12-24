//go:build !linux

// Platform: conservative fallback where process physical disk mapping is unavailable.
package governor

func processDiskRead(int) (uint64, string, bool) { return 0, "", false }
