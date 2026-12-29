package main

// A block's terminal stream. When a client shows the block, the server sends terminal.open with a stream id and a
// one-time token; the plugin connects to the hello's data_endpoint (a Unix socket) and sends 0x01 and the token's
// 16 bytes. After that both directions carry frames: a type byte, the payload's length (32-bit big-endian) and the
// payload. The server runs the terminal emulator: the plugin writes what a program would print.
//
//   plugin -> server  1  output
//   server -> plugin  1  input, as a terminal would send it (ESC [ A for up)
//                     2  resize: columns, rows, cell width, cell height (each 32-bit big-endian)
//                     3  watched: 1 when a client shows the block, 0 when none does
//                     4  who the next input is from (0x01, then JSON); ignored here
//
// The stream belongs to the block, not to a client: clients come and go (watched), and the server opens a new
// stream after the plugin restarts.

import (
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"sync"
)

const (
	frameData    = 1
	frameResize  = 2
	frameWatched = 3
	frameContext = 4

	maxFrame = 4 << 20
)

type frame struct {
	typ     byte
	payload []byte
}

func appendFrame(b []byte, typ byte, payload []byte) []byte {
	b = append(b, typ)
	b = binary.BigEndian.AppendUint32(b, uint32(len(payload)))
	return append(b, payload...)
}

func readFrame(r io.Reader) (frame, error) {
	var h [5]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		return frame{}, err
	}
	n := binary.BigEndian.Uint32(h[1:])
	if n > maxFrame {
		return frame{}, fmt.Errorf("terminal frame of %d bytes is too large", n)
	}
	p := make([]byte, n)
	if _, err := io.ReadFull(r, p); err != nil {
		return frame{}, err
	}
	return frame{typ: h[0], payload: p}, nil
}

// decodeToken reads a stream token: 16 bytes, base64url without padding.
func decodeToken(s string) ([]byte, error) {
	b, err := base64.RawURLEncoding.DecodeString(s)
	if err != nil {
		return nil, fmt.Errorf("stream token: %w", err)
	}
	if len(b) != 16 {
		return nil, fmt.Errorf("stream token: %d bytes, want 16", len(b))
	}
	return b, nil
}

type stream struct {
	id   uint64
	c    net.Conn
	mu   sync.Mutex // guards writes
	once sync.Once
}

func dialStream(endpoint string, id uint64, token string) (*stream, error) {
	tok, err := decodeToken(token)
	if err != nil {
		return nil, err
	}
	c, err := net.Dial("unix", endpoint)
	if err != nil {
		return nil, err
	}
	if _, err := c.Write(append([]byte{0x01}, tok...)); err != nil {
		c.Close()
		return nil, err
	}
	return &stream{id: id, c: c}, nil
}

// write sends output, in frames of at most maxFrame bytes.
func (s *stream) write(p []byte) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	for len(p) > 0 {
		n := min(len(p), maxFrame)
		if _, err := s.c.Write(appendFrame(nil, frameData, p[:n])); err != nil {
			return err
		}
		p = p[n:]
	}
	return nil
}

func (s *stream) close() { s.once.Do(func() { s.c.Close() }) }

// parseResize reads a resize frame's columns and rows.
func parseResize(p []byte) (cols, rows int, err error) {
	if len(p) < 8 {
		return 0, 0, errors.New("short resize frame")
	}
	return int(binary.BigEndian.Uint32(p[0:4])), int(binary.BigEndian.Uint32(p[4:8])), nil
}
