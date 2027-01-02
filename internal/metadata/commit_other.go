//go:build !linux

package metadata

import "os"

func commitCover(tmp, dest string) error {
	return os.Link(tmp, dest)
}
