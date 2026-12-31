package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

const githubAccessURL = "https://www.flowcy.dev/api/v1/rxcode/github-access"

var githubSlug = regexp.MustCompile(`^[a-z0-9-]{1,100}/[a-z0-9_.-]{1,100}$`)

func githubPost(url, header, value string, payload any, transport http.RoundTripper) (*http.Response, error) {
	data, err := json.Marshal(payload)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequest(http.MethodPost, url, bytes.NewReader(data))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set(header, value)
	client := http.Client{Transport: transport, Timeout: 30 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
	return client.Do(req)
}

// The host sends a grant on stdin. Never pass it in argv, a URL, or the job environment.
func renewGitHub(input io.Reader, output io.Writer, transport http.RoundTripper) error {
	var ticket struct{ Repository, AppGrant string }
	if json.NewDecoder(io.LimitReader(input, 16384)).Decode(&ticket) != nil ||
		ticket.AppGrant == "" || !githubSlug.MatchString(ticket.Repository) {
		return errors.New("invalid GitHub grant")
	}
	response, err := githubPost(githubAccessURL, "X-Runtime-Grant", ticket.AppGrant,
		map[string]string{"repository": ticket.Repository}, transport)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return errors.New("renew GitHub access in Flowcy")
	}
	_, err = io.Copy(output, io.LimitReader(response.Body, 16384))
	return err
}

// The default job image has Git but no gh. Offer PR creation without requiring
// the agent to copy a token into a command, a tool result or a file in the checkout.
func githubPR(repo, directory string, input io.Reader, output io.Writer, transport http.RoundTripper) error {
	var pr struct {
		Title string `json:"title"`
		Head  string `json:"head"`
		Base  string `json:"base"`
		Body  string `json:"body"`
		Draft bool   `json:"draft"`
	}
	if !githubSlug.MatchString(repo) || strings.HasSuffix(repo, "/.") || strings.HasSuffix(repo, "/..") ||
		json.NewDecoder(io.LimitReader(input, 128<<10)).Decode(&pr) != nil ||
		pr.Title == "" || pr.Head == "" || pr.Base == "" {
		return errors.New("provide JSON with title, head, base and optional body and draft on stdin")
	}
	data, err := os.ReadFile(filepath.Join(directory, "credential"))
	if err != nil {
		return errors.New("missing project GitHub sign-in")
	}
	_, token, ok := strings.Cut(strings.TrimSuffix(string(data), "\n"), "\npassword=")
	if !ok || token == "" {
		return errors.New("invalid GitHub sign-in")
	}
	response, err := githubPost("https://api.github.com/repos/"+repo+"/pulls", "Authorization",
		"Bearer "+token, pr, transport)
	if err != nil {
		return errors.New("could not reach GitHub")
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusCreated {
		return fmt.Errorf("GitHub declined the pull request (HTTP %d). Check branch names, existing PRs and Pull requests write access", response.StatusCode)
	}
	var created struct {
		URL string `json:"html_url"`
	}
	if json.NewDecoder(io.LimitReader(response.Body, 1<<20)).Decode(&created) != nil || created.URL == "" {
		return errors.New("check GitHub for the created pull request")
	}
	_, err = fmt.Fprintln(output, created.URL)
	return err
}
