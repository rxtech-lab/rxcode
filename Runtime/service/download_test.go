package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
	"time"
)

func TestPublicDownloadInterface(t *testing.T) {
	for _, address := range []string{"", "0.0.0.0", "::", "::1", "127.0.0.1", "10.1.2.3", "100.64.1.2", "172.16.1.1",
		"192.168.1.2", "169.254.169.254", "::ffff:127.0.0.1", "fd00::1", "fe80::1", "2001:db8::1", "255.255.255.255"} {
		ip, _ := netip.ParseAddr(address)
		if publicIP(ip) {
			t.Errorf("unexpected public address: %s", address)
		}
	}
	var addrs []net.Addr
	for _, cidr := range []string{"192.168.1.2/24", "2606:4700:4700::1111/64", "1.1.1.1/24"} {
		ip, network, err := net.ParseCIDR(cidr)
		if err != nil {
			t.Fatal(err)
		}
		network.IP = ip
		addrs = append(addrs, network)
	}
	if publicInterface(addrs[:1]).IsValid() || publicInterface(addrs[:2]).String() != "2606:4700:4700::1111" ||
		publicInterface(addrs).String() != "1.1.1.1" {
		t.Fatal("expected public IPv4, then public IPv6")
	}
}

func TestDownloadConfiguration(t *testing.T) {
	oldRelay, oldDirect := relay, direct
	defer func() { relay, direct = oldRelay, oldDirect }()
	relay, direct = "wss://example.org/ws", ""
	t.Setenv("RXCODE_DOWNLOAD_IP", "")
	if fileDownloads() != nil {
		t.Fatal("discovery must respect opt-out")
	}
	t.Setenv("RXCODE_DOWNLOAD_IP", "1.1.1.1")
	if d := fileDownloads(); d == nil || d.url != "http://1.1.1.1:38151/runtime" || d.bind != ":38151" || d.server != nil {
		t.Fatal("expected a dormant forwarded endpoint")
	}
	direct = "http://1.1.1.1:24680/runtime"
	if d := fileDownloads(); d.url != direct || d.bind != "" {
		t.Fatal("do not start a second direct server")
	}
	relay = ""
	if fileDownloads() != nil {
		t.Fatal("no discovery needed for direct-only pairings")
	}
}

func TestDownloadEndpointForcesRangeOnlyWorkerRequests(t *testing.T) {
	var data bytes.Buffer
	w := &worker{encoder: json.NewEncoder(&data), slots: make(chan struct{}, 1)}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	for _, body := range []string{`{"rangesOnly":false,"admin":["identity"]}`, `"` + strings.Repeat("a", 65536) + `"`} {
		r := httptest.NewRequest("POST", "/runtime", strings.NewReader(body)).WithContext(ctx)
		out := httptest.NewRecorder()
		w.handler(downloadEndpoint)(out, r)
		if len(body) > 65536 {
			if out.Code != http.StatusBadRequest || data.Len() != 0 {
				t.Fatal("oversized request reached worker")
			}
			continue
		}
		var req request
		if json.Unmarshal(data.Bytes(), &req) != nil || req.Admin != nil || req.Envelope == nil || !req.RangesOnly || out.Code != 403 {
			t.Fatal(data.String(), out.Code)
		}
		data.Reset()
	}
}

func TestDownloadListenerIsTemporaryAndPortFailureIsNonfatal(t *testing.T) {
	socket, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	d := &downloadServer{bind: socket.Addr().String()}
	d.renew(http.NotFoundHandler())
	if d.server != nil {
		t.Fatal("port collision must leave downloads on the relay")
	}
	socket.Close()
	d.renew(http.NotFoundHandler())
	if d.server == nil {
		t.Fatal("listener did not start")
	}
	first := d.server
	defer first.Close()
	d.renew(http.NotFoundHandler())
	if first != d.server {
		t.Fatal("renewal replaced a live listener")
	}
	resp, err := http.Get("http://" + d.bind + "/runtime")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	d.expires.Reset(time.Millisecond)
	for deadline := time.Now().Add(time.Second); time.Now().Before(deadline); {
		d.mu.Lock()
		expired := d.server == nil
		d.mu.Unlock()
		if expired {
			return
		}
		time.Sleep(time.Millisecond)
	}
	t.Fatal("idle listener did not close")
}
