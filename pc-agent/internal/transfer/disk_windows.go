//go:build windows

package transfer

import (
	"fmt"
	"path/filepath"
	"syscall"

	"golang.org/x/sys/windows"
)

/**
 * AvailableDiskBytes queries free bytes available to the current user on the volume containing dir.
 */
func AvailableDiskBytes(dir string) (uint64, error) {
	absDir, err := filepath.Abs(dir)
	if err != nil {
		return 0, fmt.Errorf("abs_dir: %w", err)
	}
	probe := absDir
	// Walk upward until an existing directory or volume root is found so GetDiskFreeSpaceEx succeeds.
	for {
		ptr, err := syscall.UTF16PtrFromString(probe)
		if err != nil {
			return 0, err
		}
		var freeBytesAvailable, totalNumberOfBytes, totalNumberOfFreeBytes uint64
		if err := windows.GetDiskFreeSpaceEx(ptr, &freeBytesAvailable, &totalNumberOfBytes, &totalNumberOfFreeBytes); err == nil {
			return freeBytesAvailable, nil
		}
		parent := filepath.Dir(probe)
		if parent == probe {
			return 0, fmt.Errorf("volume_unavailable: %s", absDir)
		}
		probe = parent
	}
}
