package main

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestGitHubPR(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "credential"), []byte("username=me\npassword=private-token\n"), 0600); err != nil {
		t.Fatal(err)
	}
	input := `{"title":"Fix","head":"feature","base":"main","body":"test","draft":true}`
	var out bytes.Buffer
	calls := 0
	transport := attachmentTransport(func(r *http.Request) (*http.Response, error) {
		calls++
		if r.URL.String() != "https://api.github.com/repos/org/demo/pulls" || r.Header.Get("Authorization") != "Bearer private-token" || r.Method != "POST" {
			t.Fatal("incorrect PR request")
		}
		body, _ := io.ReadAll(r.Body)
		if string(body) != input {
			t.Fatal("wrong PR fields")
		}
		return &http.Response{StatusCode: 201, Body: io.NopCloser(strings.NewReader(`{"html_url":"https://github.com/org/demo/pull/1"}`))}, nil
	})
	if err := githubPR("org/demo", dir, strings.NewReader(input), &out, transport); err != nil || out.String() != "https://github.com/org/demo/pull/1\n" {
		t.Fatal("invalid PR response")
	}
	if githubPR("org/..", dir, strings.NewReader(input), &out, transport) == nil || calls != 1 {
		t.Fatal("accepted invalid repository")
	}
}

func TestGitHubRenewal(t *testing.T) {
	for _, redirect := range []bool{false, true} {
		var out bytes.Buffer
		transport := attachmentTransport(func(r *http.Request) (*http.Response, error) {
			var body map[string]string
			if r.Method != "POST" || r.URL.String() != githubAccessURL || r.Header.Get("X-Runtime-Grant") != "secret" ||
				json.NewDecoder(r.Body).Decode(&body) != nil || len(body) != 1 || body["repository"] != "org/demo" {
				t.Fatal("incorrect renewal request")
			}
			if redirect {
				return &http.Response{StatusCode: 307, Header: http.Header{"Location": {"https://other.example/"}}, Body: http.NoBody}, nil
			}
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader("token"))}, nil
		})
		err := renewGitHub(strings.NewReader(`{"repository":"org/demo","appGrant":"secret"}`), &out, transport)
		if (err != nil) != redirect || (!redirect && out.String() != "token") || (redirect && out.Len() > 0) {
			t.Fatal("bad renewal response")
		}
	}
}
