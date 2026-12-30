package main

import (
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strconv"
	"time"
)

const attachmentEndpoint = "https://www.flowcy.dev/api/v1/rxcode/agent-attachments"

// Resolve a ticket at the fixed API endpoint. Only the encrypted object is
// returned to the worker. No credentials are forwarded across redirects.
func downloadAttachment(input io.Reader, output io.Writer, length string, transport http.RoundTripper) error {
	size, err := strconv.ParseInt(length, 10, 64)
	if err != nil || size <= 28 || size > (25<<20)+28 {
		return errors.New("invalid attachment size")
	}
	ticket, err := io.ReadAll(io.LimitReader(input, 8193))
	if err != nil || len(ticket) == 0 || len(ticket) > 8192 {
		return errors.New("invalid transfer ticket")
	}
	client := http.Client{
		Transport:     transport,
		Timeout:       60 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	request, err := http.NewRequest(http.MethodGet, attachmentEndpoint, nil)
	if err != nil {
		return err
	}
	request.Header.Set("X-Transfer-Ticket", string(ticket))
	response, err := client.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	var signed struct{ URL string }
	if response.StatusCode != http.StatusOK || json.NewDecoder(io.LimitReader(response.Body, 64<<10)).Decode(&signed) != nil {
		return errors.New("attachment unavailable")
	}
	get, err := http.NewRequest(http.MethodGet, signed.URL, nil)
	if err != nil || get.URL.Scheme != "https" || get.URL.Hostname() == "" || get.URL.User != nil {
		return errors.New("invalid attachment URL")
	}
	object, err := client.Do(get)
	if err != nil {
		return err
	}
	defer object.Body.Close()
	if object.StatusCode != http.StatusOK {
		return errors.New("storage download failed")
	}
	n, err := io.Copy(output, io.LimitReader(object.Body, size+1))
	if err != nil || n != size {
		return errors.New("unexpected attachment length")
	}
	return nil
}
