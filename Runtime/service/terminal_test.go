package main

import (
	"bufio"
	"bytes"
	"net"
	"net/http"
	"strings"
	"testing"
)

func TestSignInExchange(t *testing.T) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	go func() {
		_ = http.Serve(listener, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = w.Write([]byte("code " + r.URL.Query().Get("code")))
		}))
	}()
	_, port, _ := net.SplitHostPort(listener.Addr().String())
	request := "GET /callback?code=abc HTTP/1.1\r\nHost: localhost:" + port + "\r\nConnection: close\r\n\r\n"
	var out bytes.Buffer
	if err := exchange(port, strings.NewReader(request), &out); err != nil {
		t.Fatal(err)
	}
	response, err := http.ReadResponse(bufio.NewReader(&out), nil)
	if err != nil {
		t.Fatal(err)
	}
	body := new(bytes.Buffer)
	_, _ = body.ReadFrom(response.Body)
	if body.String() != "code abc" {
		t.Fatalf("unexpected response %q", body)
	}
	for _, port := range []string{"80", "0", "x", "70000"} {
		if exchange(port, strings.NewReader(""), &out) == nil {
			t.Fatalf("accepted port %s", port)
		}
	}
}
