package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/gorilla/websocket"
)

func TestRelayRegion(t *testing.T) {
	for _, key := range []string{"RELAY_REGION", "AWS_REGION", "AWS_DEFAULT_REGION", "RELAY_NODE_NAME"} {
		t.Setenv(key, "")
	}
	hub := NewHub()
	handler := healthHandler(hub, nil, nil)
	check := func(expected string) {
		t.Helper()
		rec := httptest.NewRecorder()
		handler(rec, httptest.NewRequest("GET", "/healthz", nil))
		var payload map[string]any
		if err := json.Unmarshal(rec.Body.Bytes(), &payload); err != nil {
			t.Fatal(err)
		}
		if payload["region"] != expected && !(expected == "" && payload["region"] == nil) {
			t.Fatalf("unexpected region %v, wanted %q", payload["region"], expected)
		}
	}
	t.Setenv("RELAY_NODE_NAME", "private-host")
	check("")
	t.Setenv("RELAY_NODE_NAME", "ip-10-0-0-1.ap-southeast-1.compute.internal")
	check("ap-southeast-1")
	t.Setenv("AWS_REGION", "us-east-2")
	t.Setenv("RELAY_REGION", "bad\r\nheader")
	check("us-east-2")
	t.Setenv("RELAY_REGION", "United States")
	check("United States")
	server := httptest.NewServer(http.HandlerFunc(hub.ServeWS))
	defer server.Close()
	conn, response, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(server.URL, "http")+"/ws?pubkey="+testPubkey('a'), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if response.Header.Get("X-Relay-Region") != "United States" {
		t.Fatal("missing upgrade region")
	}
}
