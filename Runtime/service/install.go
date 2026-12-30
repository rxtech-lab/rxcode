package main

import (
	"fmt"
	"os"
	"os/user"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

func activate(base, name, target string) error {
	link := filepath.Join(base, name)
	tmp := link + ".new"
	os.Remove(tmp)
	if err := os.Symlink(target, tmp); err != nil {
		return err
	}
	return os.Rename(tmp, link)
}

// Without lingering, systemd stops the service after the last logout and doesn't
// start it at boot. Most systems let users enable it for themselves. Never use sudo here.
func linger() bool {
	account, err := user.Current()
	if err != nil {
		return false
	}
	marker := filepath.Join("/var/lib/systemd/linger", account.Username)
	if _, err := os.Stat(marker); err != nil {
		_, _ = command(10*time.Second, "loginctl", "--no-ask-password", "enable-linger")
	}
	_, err = os.Stat(marker)
	return err == nil
}
func install(home string) {
	base := filepath.Join(home, ".local/lib/rxcode")
	must(os.MkdirAll(filepath.Join(base, "releases"), 0700))
	lock, err := os.OpenFile(filepath.Join(base, "install.lock"), os.O_CREATE|os.O_RDWR, 0600)
	must(err)
	defer lock.Close()
	must(syscall.Flock(int(lock.Fd()), syscall.LOCK_EX))
	local := filepath.Join(home, ".local/bin")
	must(os.MkdirAll(local, 0700))
	if fi, err := os.Lstat(filepath.Join(local, "rxcode")); err == nil {
		dest, err := os.Readlink(filepath.Join(local, "rxcode"))
		if err != nil || fi.Mode()&os.ModeSymlink == 0 || dest != filepath.Join(base, "current/rxcode") {
			panic("Existing rxcode command is not managed by this installer")
		}
	}
	v, err := os.ReadFile(filepath.Join(bin, "VERSION"))
	must(err)
	version := strings.TrimSpace(string(v))
	if !regexp.MustCompile("^[0-9]+[.][0-9]+[.][0-9]+(-[a-zA-Z0-9.-]+)?$").MatchString(version) {
		panic("Invalid version")
	}
	target := filepath.Join(base, "releases", version)
	if _, err := os.Stat(target); os.IsNotExist(err) {
		stage, err := os.MkdirTemp(base, "staging-")
		must(err)
		defer os.RemoveAll(stage)
		for _, item := range []string{"rxcode", "rxcode-service", "VERSION"} {
			data, err := os.ReadFile(filepath.Join(bin, item))
			must(err)
			must(os.WriteFile(filepath.Join(stage, item), data, 0700))
		}
		run(filepath.Join(stage, "rxcode"), "self-check")
		must(os.Rename(stage, target))
	}
	if old, err := os.Readlink(filepath.Join(base, "current")); err == nil && old != target {
		must(activate(base, "previous", old))
	}
	must(activate(base, "current", target))
	must(activate(local, "rxcode", filepath.Join(base, "current/rxcode")))
	unit := filepath.Join(home, ".config/systemd/user")
	must(os.MkdirAll(unit, 0700))
	must(os.WriteFile(filepath.Join(unit, "rxcode.service"), []byte(`[Unit]
Description=RxCode Runtime
After=network.target
[Service]
ExecStart=%h/.local/lib/rxcode/current/rxcode serve
Environment=RXCODE_MANAGED=1
Environment=PATH=%h/.local/bin:%h/.opencode/bin:/usr/local/bin:/usr/bin:/bin
EnvironmentFile=-%h/.config/rxcode/environment
Restart=on-failure
RestartSec=5
UMask=0077
KillMode=control-group
[Install]
WantedBy=default.target
`), 0600))
	if _, err := os.Stat("/run/systemd/system"); err != nil {
		fmt.Println("Start ~/.local/bin/rxcode serve under your foreground supervisor.")
		return
	}
	run("systemctl", "--user", "daemon-reload")
	run("systemctl", "--user", "enable", "rxcode.service")
	fmt.Println("Run ~/.local/bin/rxcode restart.")
	if !linger() {
		fmt.Println("The runtime will stop when you sign out. To keep it running, run: sudo loginctl enable-linger \"$USER\"")
	}
}
