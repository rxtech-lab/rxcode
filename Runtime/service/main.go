// Linux service adapter. The Swift worker exclusively owns keys, access
// decisions and task state. Only the per-user socket accepts admin commands.
package main

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/gorilla/websocket"
	"github.com/skip2/go-qrcode"
)

const limit = 10 << 20

var root, bin, direct, relay string

type request struct {
	ID          uint64          `json:"id"`
	Envelope    json.RawMessage `json:"envelope,omitempty"`
	Admin       []string        `json:"admin,omitempty"`
	DownloadURL string          `json:"downloadURL,omitempty"`
	RangesOnly  bool            `json:"rangesOnly,omitempty"`
}
type response struct {
	ID            uint64          `json:"id"`
	Envelope      json.RawMessage `json:"envelope,omitempty"`
	Result        json.RawMessage `json:"result,omitempty"`
	Value         string          `json:"value,omitempty"`
	Error         string          `json:"error,omitempty"`
	OfferDownload bool            `json:"offerDownload,omitempty"`
}
type worker struct {
	downloads *downloadServer
	mu        sync.Mutex
	encoder   *json.Encoder
	counter   atomic.Uint64
	pending   sync.Map
	slots     chan struct{}
}

func (w *worker) call(ctx context.Context, req request) response {
	select {
	case w.slots <- struct{}{}:
		defer func() { <-w.slots }()
	default:
		return response{Error: "Runtime busy"}
	}
	req.ID = w.counter.Add(1)
	if w.downloads != nil && !req.RangesOnly && len(req.Envelope) != 0 {
		req.DownloadURL = w.downloads.url
	}
	ch := make(chan response, 1)
	w.pending.Store(req.ID, ch)
	defer w.pending.Delete(req.ID)
	w.mu.Lock()
	err := w.encoder.Encode(req)
	w.mu.Unlock()
	if err != nil {
		return response{Error: "Invalid request"}
	}
	select {
	case result := <-ch:
		if w.downloads != nil && (result.OfferDownload || (req.RangesOnly && len(result.Envelope) != 0)) {
			w.downloads.renew(w.handler(downloadEndpoint))
		}
		return result
	case <-ctx.Done():
		return response{Error: "Cancelled"}
	case <-time.After(45 * time.Second):
		return response{Error: "Timed out"}
	}
}

type endpoint int

const (
	adminEndpoint endpoint = iota
	directEndpoint
	downloadEndpoint
)

func (w *worker) handler(kind endpoint) http.HandlerFunc {
	return func(out http.ResponseWriter, r *http.Request) {
		if r.Method != "POST" || r.URL.Path != "/runtime" {
			http.NotFound(out, r)
			return
		}
		maximum := int64(limit)
		if kind == downloadEndpoint {
			maximum = 64 << 10 // An encrypted readRange request contains no file bytes.
		}
		data, err := io.ReadAll(http.MaxBytesReader(out, r.Body, maximum))
		if err != nil || !json.Valid(data) {
			out.WriteHeader(400)
			return
		}
		admin := kind == adminEndpoint
		req := request{RangesOnly: kind == downloadEndpoint}
		if admin {
			if json.Unmarshal(data, &req.Admin) != nil {
				out.WriteHeader(400)
				return
			}
		} else {
			req.Envelope = data
		}
		if admin && len(req.Admin) == 1 && req.Admin[0] == "pair" {
			req.Admin = []string{"pair", direct, relay}
		}
		result := w.call(r.Context(), req)
		out.Header().Set("Cache-Control", "no-store")
		if admin {
			json.NewEncoder(out).Encode(result)
			return
		}
		if len(result.Envelope) == 0 {
			out.WriteHeader(403)
			return
		}
		out.Write(result.Envelope)
	}
}
func (w *worker) connect(address string) error {
	ws, _, err := websocket.DefaultDialer.Dial(address, nil)
	if err != nil {
		return err
	}
	log.Print("Relay connected")
	defer ws.Close()
	ws.SetReadLimit(limit)
	ws.SetReadDeadline(time.Now().Add(100 * time.Second))
	ping := ws.PingHandler()
	ws.SetPingHandler(func(data string) error { ws.SetReadDeadline(time.Now().Add(100 * time.Second)); return ping(data) })
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	var write sync.Mutex
	for {
		_, data, err := ws.ReadMessage()
		if err != nil {
			return err
		}
		if !json.Valid(data) {
			continue
		}
		var hdr struct{ To string }
		if json.Unmarshal(data, &hdr) != nil || hdr.To == "" {
			continue
		}
		go func() {
			reply := w.call(ctx, request{Envelope: data})
			if len(reply.Envelope) == 0 {
				return
			}
			write.Lock()
			defer write.Unlock()
			ws.SetWriteDeadline(time.Now().Add(10 * time.Second))
			if ws.WriteMessage(websocket.TextMessage, reply.Envelope) != nil {
				ws.Close()
			}
		}()
	}
}

// Tests the network path only. The relay accepts work once the service connects.
func reach(address string) string {
	if address == "" {
		return "disabled"
	}
	u, err := url.Parse(address)
	if err != nil {
		return "reachable=false: invalid address"
	}
	port := u.Port()
	if port == "" {
		port = map[string]string{"wss": "443", "ws": "80"}[u.Scheme]
	}
	target := net.JoinHostPort(u.Hostname(), port)
	dialer := &net.Dialer{Timeout: 8 * time.Second}
	var c net.Conn
	if u.Scheme == "wss" {
		c, err = tls.DialWithDialer(dialer, "tcp", target, nil)
	} else {
		c, err = dialer.Dial("tcp", target)
	}
	if err != nil {
		return "reachable=false: " + err.Error()
	}
	c.Close()
	return "reachable=true"
}
func must(err error) {
	if err != nil {
		log.Fatal(err)
	}
}
func serve() {
	must(os.MkdirAll(root, 0700))
	lock, err := os.OpenFile(filepath.Join(root, "runtime.lock"), os.O_CREATE|os.O_RDWR, 0600)
	must(err)
	defer lock.Close()
	must(syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB))
	cmd := exec.Command(filepath.Join(bin, "rxcode"), "worker", root)
	stdin, err := cmd.StdinPipe()
	must(err)
	stdout, err := cmd.StdoutPipe()
	must(err)
	cmd.Stderr = os.Stderr
	must(cmd.Start())
	w := &worker{encoder: json.NewEncoder(stdin), slots: make(chan struct{}, 32), downloads: fileDownloads()}
	go func() {
		decoder := json.NewDecoder(stdout)
		for {
			var r response
			if decoder.Decode(&r) != nil {
				break
			}
			if value, ok := w.pending.Load(r.ID); ok {
				value.(chan response) <- r
			}
		}
		log.Fatal("Runtime worker exited")
	}()
	identity := w.call(context.Background(), request{Admin: []string{"identity"}})
	if len(identity.Value) != 64 {
		log.Fatal("Could not load runtime identity")
	}
	path := filepath.Join(root, "admin.sock")
	os.Remove(path)
	local, err := net.Listen("unix", path)
	must(err)
	must(os.Chmod(path, 0600))
	if relay != "" {
		u, err := url.Parse(relay)
		must(err)
		if u.Scheme != "wss" && !(u.Scheme == "ws" && u.Hostname() == "127.0.0.1") {
			log.Fatal("Expected a secure relay URL")
		}
		u.RawQuery = "pubkey=" + identity.Value
		go func() {
			// Repeated failures share one line, so an outage doesn't fill the journal.
			last := ""
			for {
				started := time.Now()
				err := w.connect(u.String()).Error()
				if err != last || time.Since(started) > time.Minute {
					log.Print("Relay unavailable, retrying: ", err)
				}
				last = err
				time.Sleep(3 * time.Second)
			}
		}()
	}
	if direct != "" {
		u, err := url.Parse(direct)
		must(err)
		if u.Port() == "" || u.Path != "/runtime" {
			log.Fatal("RXCODE_DIRECT must include a port and /runtime")
		}
		host := ""
		if u.Hostname() == "127.0.0.1" || u.Hostname() == "localhost" {
			host = "127.0.0.1"
		}
		listener, err := net.Listen("tcp", net.JoinHostPort(host, u.Port()))
		must(err)
		go func() { must(server(w.handler(directEndpoint)).Serve(listener)) }()
	}
	must(server(w.handler(adminEndpoint)).Serve(local))
}
func server(h http.Handler) *http.Server {
	return &http.Server{Handler: h, ReadTimeout: 10 * time.Second, WriteTimeout: 55 * time.Second, IdleTimeout: 60 * time.Second, MaxHeaderBytes: 8192}
}
func admin(args ...string) response {
	c := &http.Client{Timeout: 50 * time.Second, Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "unix", filepath.Join(root, "admin.sock"))
	}}}
	b, err := json.Marshal(args)
	must(err)
	result, err := c.Post("http://localhost/runtime", "application/json", strings.NewReader(string(b)))
	must(err)
	defer result.Body.Close()
	var r response
	must(json.NewDecoder(result.Body).Decode(&r))
	if r.Error != "" {
		log.Fatal(r.Error)
	}
	return r
}
func pair() {
	if direct == "" && relay == "" {
		log.Fatal("Configure RXCODE_DIRECT or RXCODE_RELAY")
	}
	id, link, ok := strings.Cut(admin("pair").Value, " ")
	if !ok {
		log.Fatal("Pairing unavailable")
	}
	if term, err := os.Stdout.Stat(); err == nil && term.Mode()&os.ModeCharDevice != 0 {
		qr, err := qrcode.New(link, qrcode.Low)
		must(err)
		fmt.Println(qr.ToSmallString(false))
	}
	fmt.Println(link)
	fmt.Println("Expires in five minutes. Approve only a matching code on your device.")
	for end := time.Now().Add(5 * time.Minute); time.Now().Before(end); time.Sleep(time.Second) {
		code := admin("pending", id).Value
		if code == "" {
			continue
		}
		fmt.Printf("Code %s. Grant access to projects, edits, tasks and approvals? [y/N] ", code)
		var answer string
		fmt.Scanln(&answer)
		if answer == "y" {
			fmt.Println(admin("confirm", id, code).Value)
		}
		return
	}
	log.Fatal("Invitation expired")
}
func run(name string, args ...string) {
	c := exec.Command(name, args...)
	c.Stdin = os.Stdin
	c.Stdout = os.Stdout
	c.Stderr = os.Stderr
	must(c.Run())
}

// Registry downloads also work on minimal hosts without the curl CLI.
func downloadClient(location, target string) error {
	if !strings.HasPrefix(location, "https://") {
		return errors.New("Expected HTTPS registry URL")
	}
	client := http.Client{
		Timeout: 210 * time.Second,
		CheckRedirect: func(req *http.Request, via []*http.Request) error {
			if req.URL.Scheme != "https" || len(via) >= 10 {
				return errors.New("Invalid registry redirect")
			}
			return nil
		},
	}
	resp, err := client.Get(location)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("Registry download failed (HTTP %d)", resp.StatusCode)
	}
	// The worker samples the destination file while we stream the body.
	// Match curl's header format without forwarding URLs or other headers.
	if resp.ContentLength > 0 {
		fmt.Printf("Content-Length: %d\n", resp.ContentLength)
	}
	return writeDownload(resp.Body, target, 1<<30)
}

func main() {
	syscall.Umask(0077)
	home, err := os.UserHomeDir()
	must(err)
	root = filepath.Join(home, ".local/share/rxcode")
	exe, err := os.Executable()
	must(err)
	bin = filepath.Dir(exe)
	direct = os.Getenv("RXCODE_DIRECT")
	var ok bool
	relay, ok = os.LookupEnv("RXCODE_RELAY")
	if !ok {
		relay = "wss://relaycode.rxlab.app/ws"
	}
	if len(os.Args) < 2 {
		must(errors.New("Missing command"))
	}
	switch os.Args[1] {
	case "github-token":
		if renewGitHub(os.Stdin, os.Stdout, http.DefaultTransport) != nil {
			log.Fatal("Could not renew GitHub access")
		}
	case "github-pr":
		if len(os.Args) != 4 {
			log.Fatal("Missing GitHub repository or sign-in")
		}
		must(githubPR(os.Args[2], os.Args[3], os.Stdin, os.Stdout, http.DefaultTransport))
	case "mcp-http":
		if mcpHTTP(os.Stdin, os.Stdout, http.DefaultTransport) != nil {
			log.Fatal("MCP request failed")
		}
	case "download-attachment":
		if len(os.Args) != 3 || downloadAttachment(os.Stdin, os.Stdout, os.Args[2], http.DefaultTransport) != nil {
			// HTTP errors can include the signed storage URL.
			log.Fatal("Could not download shared file")
		}
	case "download-client":
		if len(os.Args) != 4 {
			log.Fatal("Expected a registry URL and destination")
		}
		must(downloadClient(os.Args[2], os.Args[3]))
	case "terminal", "exchange":
		if len(os.Args) != 3 {
			log.Fatal("Missing terminal connection")
		}
		if os.Args[1] == "terminal" {
			must(terminal(os.Args[2]))
		} else {
			must(exchange(os.Args[2], os.Stdin, os.Stdout))
		}
	case "serve":
		serve()
	case "pair":
		pair()
	case "start", "restart", "stop":
		run("systemctl", "--user", os.Args[1], "rxcode.service")
	case "logs":
		run("journalctl", "--user", "-u", "rxcode.service", "--no-pager", "-n", "100")
	case "doctor":
		for _, name := range []string{"git", "systemctl", "node", "npm", "docker", "codex", "claude", "opencode"} {
			_, err := exec.LookPath(name)
			fmt.Printf("%s available=%t\n", name, err == nil)
		}
		fmt.Println("relay " + reach(relay))
	case "update", "scheduled", "restart-idle":
		var local string
		if len(os.Args) > 2 {
			if len(os.Args) != 4 || os.Args[2] != "--from-archive" {
				log.Fatal("Expected update --from-archive PATH")
			}
			local, err = filepath.Abs(os.Args[3])
			must(err)
		}
		if err = maintain(home, os.Args[1], local); err != nil {
			state("Maintenance: " + err.Error())
			log.Fatal(err)
		}
	case "install":
		install(home)
	default:
		result := admin(os.Args[1:]...)
		if result.Value != "" {
			fmt.Println(result.Value)
		} else {
			fmt.Println(string(result.Result))
		}
	}
}
