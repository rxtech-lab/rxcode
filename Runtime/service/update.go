package main

import (
	"archive/tar"
	"compress/gzip"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

const catalog = "https://github.com/rxtech-lab/rxcode/releases/download/runtime-stable/"

func stageFile(location, target string, limit int64) error {
	var input io.ReadCloser
	if strings.HasPrefix(location, "https://github.com/rxtech-lab/rxcode/releases/download/") {
		client := http.Client{Timeout: 5 * time.Minute}
		resp, err := client.Get(location)
		if err != nil {
			return err
		}
		input = resp.Body
		defer input.Close()
		if resp.StatusCode != http.StatusOK {
			return errors.New("Release unavailable")
		}
	} else {
		if !filepath.IsAbs(location) {
			return errors.New("Expected local archive")
		}
		f, err := os.Open(location)
		if err != nil {
			return err
		}
		input = f
		defer f.Close()
	}
	return writeDownload(input, target, limit)
}

func writeDownload(input io.Reader, target string, limit int64) error {
	dest, err := os.OpenFile(target, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	defer dest.Close()
	n, err := io.Copy(dest, io.LimitReader(input, limit+1))
	if err != nil {
		return err
	}
	if n > limit {
		return errors.New("Release file too large")
	}
	return dest.Sync()
}
func unpack(archive, dir string) error {
	file, err := os.Open(archive)
	if err != nil {
		return err
	}
	defer file.Close()
	data, err := gzip.NewReader(file)
	if err != nil {
		return err
	}
	defer data.Close()
	reader := tar.NewReader(data)
	required := map[string]bool{"rxcode": true, "rxcode-service": true, "VERSION": true}
	for {
		header, err := reader.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}
		if !required[header.Name] || header.Typeflag != tar.TypeReg || header.Size < 1 || header.Size > 512000000 {
			return errors.New("Unexpected archive entry")
		}
		delete(required, header.Name)
		dst, err := os.OpenFile(filepath.Join(dir, header.Name), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0700)
		if err != nil {
			return err
		}
		_, err = io.Copy(dst, reader)
		closeErr := dst.Close()
		if err != nil {
			return err
		}
		if closeErr != nil {
			return closeErr
		}
	}
	if len(required) != 0 {
		return errors.New("Incomplete release")
	}
	return nil
}

func command(timeout time.Duration, exe string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	out, err := exec.CommandContext(ctx, exe, args...).Output()
	return strings.TrimSpace(string(out)), err
}
func state(text string) { _ = os.WriteFile(filepath.Join(root, "update-status"), []byte(text), 0600) }
func verify(dir string, archive ...string) (string, string, error) {
	out, err := command(time.Minute, filepath.Join(bin, "rxcode"), append([]string{"verify-release", dir}, archive...)...)
	parts := strings.Split(out, "\n")
	if err != nil || len(parts) != 2 || !regexp.MustCompile("^[0-9]+[.][0-9]+[.][0-9]+$").MatchString(parts[0]) {
		return "", "", errors.New("Release not newer or signature invalid")
	}
	return parts[0], parts[1], nil
}
func health(target, identity string) bool {
	deadline := time.Now().Add(25 * time.Second)
	for time.Now().Before(deadline) {
		key, err := command(2*time.Second, filepath.Join(target, "rxcode"), "identity")
		if err == nil && key == identity {
			data, err := command(2*time.Second, filepath.Join(target, "rxcode"), "status")
			version, _ := os.ReadFile(filepath.Join(target, "VERSION"))
			if err == nil && strings.Contains(data, "\"version\":\""+strings.TrimSpace(string(version))+"\"") {
				return true
			}
		}
		time.Sleep(time.Second)
	}
	return false
}
func swap(base, old, target string, restart func() bool) error {
	if err := activate(base, "previous", old); err != nil {
		return err
	}
	if err := activate(base, "current", target); err != nil {
		return err
	}
	if restart() {
		return nil
	}
	if err := activate(base, "current", old); err != nil {
		return err
	}
	return errors.New("Candidate failed readiness")
}

// Runs outside the service cgroup so a broken candidate cannot prevent rollback.
func maintain(home, mode, local string) error {
	base := filepath.Join(home, ".local/lib/rxcode")
	lock, err := os.OpenFile(filepath.Join(base, "install.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return err
	}
	old, err := os.Readlink(filepath.Join(base, "current"))
	if err != nil || old != bin {
		return errors.New("Not the active installation")
	}
	cli := filepath.Join(bin, "rxcode")
	identity, err := command(5*time.Second, cli, "identity")
	if err != nil || len(identity) != 64 {
		return errors.New("No running service")
	}
	restart := func(target string) bool {
		_, err := command(25*time.Second, "systemctl", "--user", "restart", "rxcode.service")
		return err == nil && health(target, identity)
	}
	if mode == "restart-idle" {
		if _, err = command(time.Second*5, cli, "pause"); err != nil {
			return errors.New("Runtime busy")
		}
		defer command(time.Second*5, cli, "resume")
		if !restart(old) {
			return errors.New("Restart failed")
		}
		return nil
	}
	stage, err := os.MkdirTemp(base, "staging-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(stage)
	state("Checking release")
	for _, name := range []string{"runtime-manifest.json", "runtime-manifest.json.sig"} {
		src := catalog + name
		if local != "" {
			src = filepath.Join(filepath.Dir(local), name)
		}
		if err = stageFile(src, filepath.Join(stage, name), 64000); err != nil {
			return err
		}
	}
	version, location, err := verify(stage)
	if err != nil {
		return err
	}
	failed := filepath.Join(base, "failed-"+version)
	if _, e := os.Stat(failed); !os.IsNotExist(e) {
		return errors.New("Previously failed version")
	}
	if local != "" {
		location = local
	}
	archive := filepath.Join(stage, "archive")
	state("Downloading " + version)
	if err = stageFile(location, archive, 512000000); err != nil {
		return err
	}
	state("Verifying " + version)
	if _, _, err = verify(stage, archive); err != nil {
		return err
	}
	release := filepath.Join(stage, "candidate")
	if err = os.Mkdir(release, 0700); err != nil {
		return err
	}
	if err = unpack(archive, release); err != nil {
		return err
	}
	v, err := os.ReadFile(filepath.Join(release, "VERSION"))
	if err != nil || strings.TrimSpace(string(v)) != version {
		return errors.New("Version mismatch")
	}
	if _, err = command(time.Second*15, filepath.Join(release, "rxcode"), "self-check"); err != nil {
		return err
	}
	target := filepath.Join(base, "releases", version)
	state("Waiting for idle")
	if _, err = command(time.Second*5, cli, "pause", mode); err != nil {
		return errors.New("Busy or outside maintenance window")
	}
	defer command(time.Second*5, cli, "resume")
	backup := filepath.Join(stage, "snapshot")
	if err = os.Mkdir(backup, 0700); err != nil {
		return err
	}
	for _, item := range []string{"config.json", "tasks", "identity"} {
		path := filepath.Join(root, item)
		if _, e := os.Stat(path); os.IsNotExist(e) {
			continue
		}
		if _, err = command(time.Minute, "cp", "-a", path, backup); err != nil {
			return err
		}
	}
	if err = os.Rename(release, target); err != nil {
		return err
	}
	marker := filepath.Join(root, "activating")
	if err = os.WriteFile(marker, []byte(version), 0600); err != nil {
		return err
	}
	defer os.Remove(marker)
	state("Restarting " + version)
	err = swap(base, old, target, func() bool { return restart(target) })
	if err == nil {
		state("Updated to " + version)
		return nil
	}
	restored, readErr := os.Readlink(filepath.Join(base, "current"))
	if readErr != nil || restored != old {
		return errors.New("Rollback requires manual repair")
	}
	if _, stopErr := command(25*time.Second, "systemctl", "--user", "stop", "rxcode.service"); stopErr != nil {
		return stopErr
	}
	if _, copyErr := command(time.Minute, "cp", "-a", backup+"/.", root); copyErr != nil {
		return copyErr
	}
	if err = os.WriteFile(failed, []byte("readiness"), 0600); err != nil {
		return err
	}
	if !restart(old) {
		return errors.New("Previous service failed to restart")
	}
	state(fmt.Sprintf("Rolled back %s", version))
	return errors.New("Rolled back " + version)
}
