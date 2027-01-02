//go:build linux

package metadata

import "golang.org/x/sys/unix"

// Android's private storage can deny link(2) even for files in the same
// app directory. Android also satisfies the linux build constraint.
func commitCover(tmp, dest string) error {
	return unix.Renameat2(unix.AT_FDCWD, tmp, unix.AT_FDCWD, dest, unix.RENAME_NOREPLACE)
}
