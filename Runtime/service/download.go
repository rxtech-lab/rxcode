package main

import (
	"log"
	"net"
	"net/http"
	"net/netip"
	"os"
	"sync"
	"time"
)

// The adapter handles connectivity only. The worker authorizes every range.
type downloadServer struct {
	url     string
	bind    string
	mu      sync.Mutex
	server  *http.Server
	expires *time.Timer
}

func publicIP(ip netip.Addr) bool {
	ip = ip.Unmap()
	if !ip.IsGlobalUnicast() || ip.IsPrivate() || ip.Zone() != "" {
		return false
	}
	if ip.Is6() {
		return netip.MustParsePrefix("2000::/3").Contains(ip) && !netip.MustParsePrefix("2001:db8::/32").Contains(ip)
	}
	for _, block := range []string{"0.0.0.0/8", "100.64.0.0/10", "192.0.0.0/24", "192.0.2.0/24",
		"198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "240.0.0.0/4"} {
		if netip.MustParsePrefix(block).Contains(ip) {
			return false
		}
	}
	return true
}

func publicInterface(addrs []net.Addr) netip.Addr {
	var v6 netip.Addr
	for _, addr := range addrs {
		prefix, err := netip.ParsePrefix(addr.String())
		if err != nil || !publicIP(prefix.Addr()) {
			continue
		}
		ip := prefix.Addr().Unmap()
		if ip.Is4() {
			return ip
		}
		v6 = ip
	}
	return v6
}

func fileDownloads() *downloadServer {
	if relay == "" {
		return nil
	}
	if direct != "" {
		// SSH pairings may only know the relay even when this service has a direct listener.
		return &downloadServer{url: direct}
	}
	var ip netip.Addr
	var bind string
	if value, set := os.LookupEnv("RXCODE_DOWNLOAD_IP"); set {
		// Explicit public address for a host behind port forwarding. Empty disables discovery.
		ip, _ = netip.ParseAddr(value)
		if !publicIP(ip) {
			return nil
		}
	} else {
		addrs, err := net.InterfaceAddrs()
		if err != nil {
			return nil
		}
		ip = publicInterface(addrs)
		if !ip.IsValid() {
			return nil
		}
		bind = ip.String()
	}
	const port = "38151"
	return &downloadServer{url: "http://" + net.JoinHostPort(ip.String(), port) + "/runtime", bind: net.JoinHostPort(bind, port)}
}

// Only an authorized metadata reply or a paired range read can extend this lease.
// A busy port must never take down the relay or the local administrative socket.
func (d *downloadServer) renew(handler http.Handler) {
	if d.bind == "" {
		return // Using the existing direct listener.
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.server == nil {
		listener, err := net.Listen("tcp", d.bind)
		if err != nil {
			log.Print("Direct file download unavailable: ", err)
			return
		}
		d.server = server(handler)
		go d.server.Serve(listener)
	}
	if d.expires != nil {
		d.expires.Stop()
	}
	var timer *time.Timer
	timer = time.AfterFunc(2*time.Minute, func() {
		d.mu.Lock()
		defer d.mu.Unlock()
		if d.expires == timer {
			d.server.Close()
			d.server = nil
			d.expires = nil
		}
	})
	d.expires = timer
}
