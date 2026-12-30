package main

import (
	"bytes"
	"io"
	"net/http"
	"strings"
	"testing"
)

type attachmentTransport func(*http.Request) (*http.Response, error)

func (f attachmentTransport) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func TestAttachmentTicketAndPresignedDownload(t *testing.T) {
	const storage = "https://storage.example.test/item?signature=test"
	for _, tc := range []struct {
		name     string
		url      string
		size     int
		redirect bool
		ok       bool
	}{
		{"complete", storage, 32, false, true},
		{"truncated", storage, 31, false, false},
		{"oversized", storage, 33, false, false},
		{"insecure", "http://storage.example.test/item", 32, false, false},
		{"redirect", storage, 32, true, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			calls := 0
			transport := attachmentTransport(func(req *http.Request) (*http.Response, error) {
				calls++
				status, body := http.StatusOK, ""
				header := make(http.Header)
				switch calls {
				case 1:
					if req.URL.String() != attachmentEndpoint || req.Header.Get("X-Transfer-Ticket") != "private-ticket" {
						t.Fatal("missing or misdirected ticket")
					}
					if tc.redirect {
						header.Set("Location", storage)
						status = http.StatusFound
					}
					body = `{"url":"` + tc.url + `"}`
				case 2:
					if tc.redirect || req.URL.String() != storage || req.Header.Get("X-Transfer-Ticket") != "" {
						t.Fatal("unsafe storage request")
					}
					body = strings.Repeat("x", tc.size)
				default:
					t.Fatal("unexpected request")
				}
				return &http.Response{StatusCode: status, Header: header, Body: io.NopCloser(strings.NewReader(body))}, nil
			})
			var out bytes.Buffer
			err := downloadAttachment(strings.NewReader("private-ticket"), &out, "32", transport)
			if (err == nil) != tc.ok || tc.ok && out.String() != strings.Repeat("x", 32) {
				t.Fatalf("unexpected download result: %v (%d bytes)", err, out.Len())
			}
		})
	}
}
