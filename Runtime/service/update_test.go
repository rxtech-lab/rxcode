package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestRollback(t *testing.T) {
	for _, ready := range []bool{true, false} {
		base := t.TempDir()
		if err := activate(base, "current", "old"); err != nil {
			t.Fatal(err)
		}
		err := swap(base, "old", "new", func() bool {
			got, _ := os.Readlink(filepath.Join(base, "current"))
			if got != "new" {
				t.Fatal(got)
			}
			return ready
		})
		got, _ := os.Readlink(filepath.Join(base, "current"))
		if ready && (err != nil || got != "new") {
			t.Fatal(err, got)
		}
		if !ready && (err == nil || got != "old") {
			t.Fatal(err, got)
		}
	}
}

func TestPublicEndpointCannotIssueAdminCommands(t *testing.T) {
	var data bytes.Buffer
	w := &worker{encoder: json.NewEncoder(&data), slots: make(chan struct{}, 1)}
	ctx, cancel := context.WithTimeout(context.Background(), time.Millisecond)
	defer cancel()
	r := httptest.NewRequest("POST", "/runtime", strings.NewReader(`{"admin":["bootstrap","untrusted"]}`)).WithContext(ctx)
	out := httptest.NewRecorder()
	w.handler(directEndpoint)(out, r)
	var req request
	if json.Unmarshal(data.Bytes(), &req) != nil || req.Admin != nil || req.Envelope == nil || out.Code != 403 {
		t.Fatal(data.String(), out.Code)
	}
}

func TestRegistryDownloadGuards(t *testing.T) {
	target := filepath.Join(t.TempDir(), "release")
	for _, location := range []string{"http://example.org/release", "file:///release", "/release"} {
		if downloadClient(location, target) == nil {
			t.Fatal("accepted non-HTTPS download")
		}
	}
	if err := writeDownload(strings.NewReader("release"), target, 7); err != nil {
		t.Fatal(err)
	}
	if writeDownload(strings.NewReader("replace"), target, 7) == nil {
		t.Fatal("replaced an existing file")
	}
	if writeDownload(strings.NewReader("oversized"), target+"2", 7) == nil {
		t.Fatal("accepted an oversized release")
	}
}
