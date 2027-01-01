package main

import (
	"bytes"
	"io"
	"net/http"
	"strings"
	"testing"
)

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
