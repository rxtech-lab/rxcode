package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net/http"
	"time"
)

// One request per process. Keep URLs, tokens and tool arguments off the command line.
// The worker reads a single metadata line, then the unmodified response body.
func mcpHTTP(input io.Reader, output io.Writer, transport http.RoundTripper) error {
	var call struct {
		URL          string
		Method       string
		Headers      map[string]string
		Body         []byte
		Timeout      int
		ReportStatus bool
	}
	if err := json.NewDecoder(input).Decode(&call); err != nil {
		return err
	}
	if call.Timeout <= 0 || call.Timeout > 90000 {
		return errors.New("invalid MCP timeout")
	}
	method := http.MethodGet
	if call.Body != nil {
		method = http.MethodPost
	}
	if call.Method == http.MethodPut && call.Body != nil && call.ReportStatus {
		method = http.MethodPut
	} else if call.Method != "" && call.Method != method {
		return errors.New("invalid HTTP method")
	}
	req, err := http.NewRequest(method, call.URL, bytes.NewReader(call.Body))
	if err != nil {
		return err
	}
	for key, value := range call.Headers {
		req.Header.Set(key, value)
	}
	client := http.Client{
		Transport:     transport,
		Timeout:       time.Duration(call.Timeout) * time.Millisecond,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	res, err := client.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode < 200 || res.StatusCode >= 300 {
		// A WhatsApp host must distinguish a stale claim from a retryable
		// failure. Never forward error bodies or redirect destinations.
		if call.ReportStatus {
			return json.NewEncoder(output).Encode(map[string]any{
				"status": res.StatusCode, "session": "", "stream": false,
			})
		}
		return errors.New("MCP request failed")
	}
	media, _, _ := mime.ParseMediaType(res.Header.Get("Content-Type"))
	stream := media == "text/event-stream"
	if err := json.NewEncoder(output).Encode(map[string]any{
		"status": res.StatusCode, "session": res.Header.Get("Mcp-Session-Id"), "stream": stream,
	}); err != nil {
		return err
	}
	// The worker bounds each event on long-lived streams.
	if stream {
		_, err = io.Copy(output, res.Body)
		return err
	}
	const maxBody = 4 << 20
	n, err := io.Copy(output, io.LimitReader(res.Body, maxBody+1))
	if n > maxBody {
		return errors.New("MCP response too large")
	}
	return err
}
