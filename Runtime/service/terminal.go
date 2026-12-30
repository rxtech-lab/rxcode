package main

import (
	"errors"
	"io"
	"net"
	"os"
	"strconv"
	"time"
)

// An agent's client starts this as an MCP server. The runtime owns the
// terminals, so everything passes through to its socket.
func terminal(socket string) error {
	conn, err := net.Dial("unix", socket)
	if err != nil {
		return errors.New("This agent run has ended")
	}
	defer conn.Close()
	go func() {
		_, _ = io.Copy(conn, os.Stdin)
		_ = conn.Close()
	}()
	_, _ = io.Copy(os.Stdout, conn)
	return nil
}

// Runs inside a container, where a sign-in waits on the container's own
// loopback address. The runtime has checked the request and the port.
func exchange(port string, in io.Reader, out io.Writer) error {
	number, err := strconv.ParseUint(port, 10, 16)
	if err != nil || number < 1024 {
		return errors.New("Invalid port")
	}
	request, err := io.ReadAll(io.LimitReader(in, 1<<20))
	if err != nil {
		return err
	}
	var conn net.Conn
	for _, host := range []string{"127.0.0.1", "::1"} {
		if conn, err = net.DialTimeout("tcp", net.JoinHostPort(host, port), 2*time.Second); err == nil {
			break
		}
	}
	if err != nil {
		return err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(20 * time.Second))
	if _, err = conn.Write(request); err != nil {
		return err
	}
	_, err = io.Copy(out, conn)
	return err
}
