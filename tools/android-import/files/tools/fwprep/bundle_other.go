// SPDX-License-Identifier: GPL-3.0-or-later
//go:build !linux

package main

import "errors"

func importBundleCmd([]string) error {
	return errors.New("bundle import is supported on Linux and Android")
}
