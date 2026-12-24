// SPDX-License-Identifier: GPL-3.0-or-later
//go:build linux

package main

import (
	"archive/tar"
	"bytes"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path"
	"slices"
	"strings"

	"github.com/blacktop/go-plist"
	"github.com/klauspost/compress/zstd"
	"golang.org/x/sys/unix"
)

const bundleSystemVersion = "rootfs/System/Library/CoreServices/SystemVersion.plist"

func importBundleCmd(args []string) error {
	flags := flag.NewFlagSet("import-bundle", flag.ContinueOnError)
	stage := flags.String("stage", "", "empty staging directory (omit to verify)")
	version := flags.String("version", "", "required iOS version")
	build := flags.String("build", "", "required iOS build")
	if err := flags.Parse(args); err != nil {
		return err
	}
	if *version == "" || *build == "" || flags.NArg() != 0 {
		return errors.New("expected iOS version and build")
	}
	return importBundle(os.Stdin, *stage, *version, *build)
}

func importBundle(src io.Reader, stage, version, build string) error {
	dec, err := zstd.NewReader(src, zstd.WithDecoderConcurrency(1), zstd.WithDecoderMaxMemory(128<<20))
	if err != nil {
		return err
	}
	defer dec.Close()
	var dst *os.Root
	if stage != "" {
		dst, err = os.OpenRoot(stage)
		if err != nil {
			return err
		}
		defer dst.Close()
	}
	required := map[string]byte{
		"rootfs": tar.TypeDir, "rootfs/.system-volume": tar.TypeReg,
		"rootfs/private": tar.TypeDir, "rootfs/sbin/launchd": tar.TypeReg,
		"rootfs/System/Library/CoreServices/SpringBoard.app": tar.TypeDir,
		bundleSystemVersion: tar.TypeReg, "var": tar.TypeDir, "var/.data-volume": tar.TypeReg,
		"var/mobile/Library/SpringBoard/IconState.plist": tar.TypeReg,
	}
	seen := map[string]byte{}
	// Only keep xattrs for regular files that have them; the copy fallback
	// uses these along with the mode and timestamp from the staged source.
	fileXattrs := map[string]map[string]string{}
	var dirs []tar.Header
	counted := &bundleCounter{Reader: dec}
	reader := tar.NewReader(counted)
	for {
		before := counted.n
		h, err := reader.Next()
		if err == io.EOF {
			// At most 511 bytes of entry padding can precede the two end blocks.
			if counted.n-before < 1024 {
				return errors.New("missing tar end marker")
			}
			break
		}
		if err != nil {
			return err
		}
		name, err := bundlePath(h.Name)
		if err != nil {
			return err
		}
		if _, duplicate := seen[name]; duplicate {
			return fmt.Errorf("duplicate bundle entry %q", name)
		}
		for parent := path.Dir(name); parent != "."; parent = path.Dir(parent) {
			if kind, ok := seen[parent]; ok && kind != tar.TypeDir {
				return fmt.Errorf("bundle entry %q has a non-directory parent", name)
			}
		}
		kind := h.Typeflag
		if kind == tar.TypeGNUSparse {
			kind = tar.TypeReg
		}
		if want, ok := required[name]; ok && kind != want {
			return fmt.Errorf("invalid type for %q", name)
		}
		switch kind {
		case tar.TypeDir, tar.TypeReg, tar.TypeSymlink:
		case tar.TypeLink:
			target, e := bundlePath(h.Linkname)
			if e != nil || seen[target] != tar.TypeReg {
				return fmt.Errorf("invalid hard link for %q", name)
			}
			h.Linkname = target
		default:
			return fmt.Errorf("unsupported bundle entry %q (type %d)", name, kind)
		}
		seen[name] = kind
		var payload io.Reader = reader
		if name == bundleSystemVersion {
			data, e := io.ReadAll(io.LimitReader(reader, 1<<20))
			if e != nil {
				return e
			}
			var actual struct{ ProductVersion, ProductBuildVersion string }
			if int64(len(data)) != h.Size {
				return errors.New("invalid SystemVersion.plist size")
			}
			if _, e = plist.Unmarshal(data, &actual); e != nil ||
				actual.ProductVersion != version || actual.ProductBuildVersion != build {
				return fmt.Errorf("bundle must contain iOS %s (%s)", version, build)
			}
			payload = bytes.NewReader(data)
		}
		if dst == nil {
			if _, err := io.Copy(io.Discard, reader); err != nil {
				return err
			}
		} else {
			h.Name, h.Typeflag = name, kind
			if err := writeBundleEntry(dst, h, payload, fileXattrs[h.Linkname]); err != nil {
				return fmt.Errorf("%s: %w", name, err)
			}
			if kind == tar.TypeDir {
				dirs = append(dirs, *h)
			} else if kind == tar.TypeReg && len(h.Xattrs) != 0 {
				fileXattrs[name] = h.Xattrs
			}
		}
	}
	// tar stops at the end marker. Read through the Zstandard checksum and reject
	// extra archive content; GNU tar can pad the last block with zeroes.
	tail, err := io.Copy(bundleZeroTail{}, io.LimitReader(dec, 10241))
	if err != nil {
		return err
	}
	if tail > 10240 {
		return errors.New("unexpected padding after tar archive")
	}
	for name, kind := range required {
		if seen[name] != kind {
			return fmt.Errorf("missing %s in bundle", name)
		}
	}
	// A parent appearing after its children must still be a directory.
	for name := range seen {
		for parent := path.Dir(name); parent != "."; parent = path.Dir(parent) {
			if kind, ok := seen[parent]; ok && kind != tar.TypeDir {
				return fmt.Errorf("bundle entry %q has a non-directory parent", name)
			}
		}
	}
	if dst == nil {
		return nil
	}
	if err := dst.Rename("var", "rootfs/private/var"); err != nil {
		return err
	}
	// Apply directory permissions only after all children have been written.
	slices.SortFunc(dirs, func(a, b tar.Header) int { return strings.Count(b.Name, "/") - strings.Count(a.Name, "/") })
	for _, dir := range dirs {
		if dir.Name == "var" || strings.HasPrefix(dir.Name, "var/") {
			dir.Name = "rootfs/private/" + dir.Name
		}
		if err := bundleMetadata(dst, &dir); err != nil {
			return err
		}
	}
	return nil
}

type bundleCounter struct {
	io.Reader
	n int64
}

func (r *bundleCounter) Read(p []byte) (int, error) {
	n, err := r.Reader.Read(p)
	r.n += int64(n)
	return n, err
}

type bundleZeroTail struct{}

func (bundleZeroTail) Write(p []byte) (int, error) {
	if len(bytes.Trim(p, "\x00")) != 0 {
		return 0, errors.New("data after tar archive")
	}
	return len(p), nil
}

func bundlePath(raw string) (string, error) {
	name := strings.TrimSuffix(raw, "/")
	if name != path.Clean(name) || !strings.HasPrefix(name+"/", "rootfs/") && !strings.HasPrefix(name+"/", "var/") ||
		name == "rootfs/private/var" || strings.HasPrefix(name, "rootfs/private/var/") {
		return "", fmt.Errorf("invalid bundle path %q", raw)
	}
	return name, nil
}

func writeBundleEntry(dst *os.Root, h *tar.Header, r io.Reader, targetXattrs map[string]string) error {
	name := h.Name
	// os.Root confines all ordinary operations. Also forbid traversing any
	// archive-created symlink, even one pointing to another staged directory.
	parent := path.Dir(name)
	for prefix := parent; prefix != "."; prefix = path.Dir(prefix) {
		info, err := dst.Lstat(prefix)
		if err == nil && !info.IsDir() {
			return errors.New("non-directory parent")
		}
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	if err := dst.MkdirAll(parent, 0700); err != nil {
		return err
	}
	switch h.Typeflag {
	case tar.TypeDir:
		info, err := dst.Lstat(name)
		if err == nil && info.IsDir() {
			return nil
		} // implicit parent
		return dst.Mkdir(name, 0700)
	case tar.TypeSymlink:
		if err := dst.Symlink(h.Linkname, name); err != nil {
			return err
		}
	case tar.TypeLink:
		err := dst.Link(h.Linkname, name)
		if !errors.Is(err, unix.EACCES) && !errors.Is(err, unix.EPERM) && !errors.Is(err, unix.EOPNOTSUPP) {
			return err // if linked, the target already holds the inode metadata
		}
		// Android may deny hard links even inside the app's own files.
		// Fall back to a sparse copy of the previously verified regular file.
		info, err := dst.Lstat(h.Linkname)
		if err != nil {
			return err
		}
		if !info.Mode().IsRegular() {
			return errors.New("hard link target is not a regular file")
		}
		source, err := dst.Open(h.Linkname)
		if err != nil {
			return err
		}
		defer source.Close()
		copyHeader := &tar.Header{
			Name: name, Typeflag: tar.TypeReg, Mode: int64(info.Mode().Perm()),
			Size: info.Size(), ModTime: info.ModTime(), Xattrs: targetXattrs,
		}
		return writeBundleEntry(dst, copyHeader, source, nil)
	case tar.TypeReg:
		f, err := dst.OpenFile(name, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0600)
		if err != nil {
			return err
		}
		err = copyBundleFile(f, r, h.Size)
		if closeErr := f.Close(); err == nil {
			err = closeErr
		}
		if err != nil {
			return err
		}
	}
	return bundleMetadata(dst, h)
}

func bundleMetadata(dst *os.Root, h *tar.Header) error {
	// The stage is private and its parent directories were checked. Android
	// supplies the UID and SELinux label; only user namespace metadata travels.
	for key, value := range h.Xattrs {
		if strings.HasPrefix(key, "user.") {
			if err := unix.Lsetxattr(path.Join(dst.Name(), h.Name), key, []byte(value), 0); err != nil {
				return fmt.Errorf("restore %s on %q: %w", key, h.Name, err)
			}
		}
	}
	if h.Typeflag == tar.TypeSymlink {
		return nil
	}
	if !h.ModTime.IsZero() {
		if err := dst.Chtimes(h.Name, h.ModTime, h.ModTime); err != nil {
			return err
		}
	}
	return dst.Chmod(h.Name, os.FileMode(h.Mode)&0777)
}

func copyBundleFile(f *os.File, r io.Reader, size int64) error {
	// archive/tar exposes sparse holes as zeros. Seeking over zero blocks avoids
	// allocating and writing them on the phone, even for the guest disk image.
	buf := make([]byte, 64<<10)
	var copied int64
	for {
		n, err := io.ReadFull(r, buf)
		copied += int64(n)
		if n > 0 {
			if len(bytes.Trim(buf[:n], "\x00")) == 0 {
				if _, e := f.Seek(int64(n), io.SeekCurrent); e != nil {
					return e
				}
			} else if _, e := f.Write(buf[:n]); e != nil {
				return e
			}
		}
		if err == io.EOF || err == io.ErrUnexpectedEOF {
			break
		}
		if err != nil {
			return err
		}
	}
	if copied != size {
		return io.ErrUnexpectedEOF
	}
	return f.Truncate(size)
}
