package main

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
)

func TestHTTPReportsWhatsAppToolsWithPut(t *testing.T) {
	transport := attachmentTransport(func(r *http.Request) (*http.Response, error) {
		if r.Method != http.MethodPut {
			t.Fatalf("unexpected report method %s", r.Method)
		}
		return &http.Response{StatusCode: http.StatusOK, Body: io.NopCloser(strings.NewReader("{}"))}, nil
	})
	input := `{"url":"https://example.org/tools","method":"PUT","body":"e30=","reportStatus":true,"timeout":1000}`
	if err := mcpHTTP(strings.NewReader(input), io.Discard, transport); err != nil {
		t.Fatal(err)
	}
}

func TestHTTPReportsStatusWithoutErrorBody(t *testing.T) {
	for _, status := range []int{http.StatusForbidden, http.StatusConflict, http.StatusServiceUnavailable} {
		var out bytes.Buffer
		transport := attachmentTransport(func(r *http.Request) (*http.Response, error) {
			return &http.Response{StatusCode: status, Body: io.NopCloser(strings.NewReader("private error"))}, nil
		})
		input := `{"url":"https://example.org/","reportStatus":true,"timeout":1000}`
		if err := mcpHTTP(strings.NewReader(input), &out, transport); err != nil {
			t.Fatal(err)
		}
		var metadata struct{ Status int }
		if err := json.Unmarshal(out.Bytes(), &metadata); err != nil || metadata.Status != status {
			t.Fatalf("expected only metadata for status %d, got %q", status, out.String())
		}
	}
}

func TestMCPRejectsRedirectsAndErrors(t *testing.T) {
	for _, status := range []int{http.StatusTemporaryRedirect, http.StatusUnauthorized} {
		var out bytes.Buffer
		calls := 0
		transport := attachmentTransport(func(r *http.Request) (*http.Response, error) {
			calls++
			if r.Header.Get("X-Secret") != "private" || r.URL.Host != "mcp.example" {
				t.Fatal("unexpected credential destination")
			}
			return &http.Response{
				StatusCode: status, Header: http.Header{"Location": {"https://other.example/"}},
				Body: io.NopCloser(strings.NewReader("private error")),
			}, nil
		})
		input := `{"url":"https://mcp.example/","headers":{"X-Secret":"private"},"timeout":1000}`
		if mcpHTTP(strings.NewReader(input), &out, transport) == nil || calls != 1 || out.Len() != 0 {
			t.Fatalf("did not reject status %d", status)
		}
	}
}
