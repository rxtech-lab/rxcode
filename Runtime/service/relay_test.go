package main

import (
	"net"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestReach(t *testing.T) {
	server := httptest.NewServer(nil)
	defer server.Close()
	if got := reach(strings.Replace(server.URL, "http", "ws", 1) + "/ws"); got != "reachable=true" {
		t.Fatal(got)
	}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	closed := listener.Addr().String()
	listener.Close()
	if got := reach("ws://" + closed); !strings.HasPrefix(got, "reachable=false: ") {
		t.Fatal(got)
	}
	if got := reach(""); got != "disabled" {
		t.Fatal(got)
	}
}
