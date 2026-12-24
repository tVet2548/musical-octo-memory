// SPDX-License-Identifier: GPL-3.0-or-later
package main

import (
	"errors"
	"flag"
	"os"
	"path/filepath"
)

func bootDiskCmd(args []string) error {
	flags := flag.NewFlagSet("boot-disk", flag.ContinueOnError)
	root := flags.String("root", "", "installed iOS root")
	ikernel := flags.String("ikernel", "", "ikernel to run the guest disk formatter")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *root == "" || *ikernel == "" || flags.NArg() != 0 {
		return errors.New("boot-disk requires -root and -ikernel")
	}
	for _, marker := range []string{".system-volume", "private/var/.data-volume", "sbin/newfs_apfs"} {
		info, err := os.Stat(filepath.Join(*root, marker))
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() {
			return errors.New("invalid installed iOS file: " + marker)
		}
	}
	if err := makeDisk(*root, *ikernel); err != nil {
		return err
	}
	image, err := os.Open(filepath.Join(filepath.Dir(*root), "disks", "disk0s1"))
	if err != nil {
		return err
	}
	defer image.Close()
	var magic [4]byte
	if _, err := image.ReadAt(magic[:], 32); err != nil {
		return err
	}
	if string(magic[:]) != "NXSB" {
		return errors.New("boot disk has no APFS superblock")
	}
	return nil
}
