// Package winsys wraps the Windows host counters and process controls used by
// the native Windows server. Every implementation file is Windows-only; this
// file only keeps the package importable while Linux and Docker builds skip it.
//
// Platform: Windows.
package winsys
