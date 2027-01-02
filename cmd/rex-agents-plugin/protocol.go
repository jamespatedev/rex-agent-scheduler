package main

// The Rex block plugin protocol, as far as this plugin needs it. Rex doesn't document it yet (its SDK,
// go.superlogical.com/rex/sdk/blockplugin, is unpublished); this was worked out against Rex 1.1.0-preview.4
// (API revision 69) and checked against 1.1.0-preview.5 (77; its server refuses plugins older than 72). See README.md, "Status panel".
//
// The server starts the plugin with REX_PLUGIN_PIPES=R,W: the plugin reads messages from file descriptor R and
// writes to W, one JSON object per line. The server speaks first (hello); the plugin answers with welcome and
// the block types it offers. After that the server sends requests (they have an id, and each gets one reply)
// and notifications (block.event, which the plugin acknowledges by seq).
//
// A block's terminal is a separate stream on a Unix socket (see terminal.go).

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"
	"sync"
)

// The newest API revision this plugin was written against.
const apiRevision = 77

// msg is any message from the server. Only the fields of its type are set.
type msg struct {
	Type string  `json:"type"`
	ID   *uint64 `json:"id,omitempty"` // set on requests

	// hello
	APIRevision  int             `json:"api_revision,omitempty"`
	RexVersion   string          `json:"rex_version,omitempty"`
	Name         string          `json:"name,omitempty"`
	StateDir     string          `json:"state_dir,omitempty"`
	ScratchDir   string          `json:"scratch_dir,omitempty"`
	Settings     json.RawMessage `json:"settings,omitempty"`
	DataEndpoint string          `json:"data_endpoint,omitempty"`

	// block.*
	SessionID string          `json:"session_id,omitempty"`
	BlockID   string          `json:"block_id,omitempty"`
	Creator   string          `json:"creator,omitempty"`
	Flavor    string          `json:"flavor,omitempty"`
	Dir       string          `json:"dir,omitempty"`
	Seq       uint64          `json:"seq,omitempty"`
	Method    string          `json:"method,omitempty"`
	Args      json.RawMessage `json:"args,omitempty"`
	Event     json.RawMessage `json:"event,omitempty"`

	// terminal.open
	StreamID uint64   `json:"stream_id,omitempty"`
	Token    string   `json:"token,omitempty"`
	Size     termSize `json:"size,omitempty"`

	// shutdown
	GraceMS int64 `json:"grace_ms,omitempty"`
}

type termSize struct {
	Columns int `json:"columns"`
	Rows    int `json:"rows"`
}

// replyError is a failed request's error, as the server passes it on to the caller.
type replyError struct {
	Code    string `json:"code"`
	Message string `json:"message"`
}

func (e *replyError) Error() string { return e.Message }

// userError is an error for the person (or program) that called a method: the reply says bad_request.
func userError(format string, a ...any) error {
	return &replyError{Code: "bad_request", Message: fmt.Sprintf(format, a...)}
}

// conn is the plugin's end of the pipes.
type conn struct {
	r  *bufio.Reader
	mu sync.Mutex // guards w
	w  io.Writer
}

func newConn(r io.Reader, w io.Writer) *conn {
	return &conn{r: bufio.NewReaderSize(r, 64*1024), w: w}
}

// openPipes opens the pipes named by REX_PLUGIN_PIPES.
func openPipes() (io.Reader, io.Writer, error) {
	v := os.Getenv("REX_PLUGIN_PIPES")
	if v == "" {
		return nil, nil, errors.New("REX_PLUGIN_PIPES isn't set: Rex starts this program, from rex.plugin{} in init.lua")
	}
	rs, ws, ok := strings.Cut(v, ",")
	rfd, err1 := strconv.Atoi(rs)
	wfd, err2 := strconv.Atoi(ws)
	if !ok || err1 != nil || err2 != nil || rfd < 3 || wfd < 3 {
		return nil, nil, fmt.Errorf("REX_PLUGIN_PIPES=%q: want two file descriptors, such as 3,4", v)
	}
	return os.NewFile(uintptr(rfd), "rex-plugin-in"), os.NewFile(uintptr(wfd), "rex-plugin-out"), nil
}

// read returns the next message. Lines that aren't JSON are skipped (and returned as an error to log).
func (c *conn) read() (*msg, error) {
	line, err := c.r.ReadBytes('\n')
	if len(line) == 0 && err != nil {
		return nil, err
	}
	var m msg
	if jerr := json.Unmarshal(line, &m); jerr != nil {
		return nil, fmt.Errorf("bad message from the server: %w", jerr)
	}
	return &m, nil
}

// send writes one message.
func (c *conn) send(v any) error {
	b, err := json.Marshal(v)
	if err != nil {
		return err
	}
	b = append(b, '\n')
	c.mu.Lock()
	defer c.mu.Unlock()
	_, err = c.w.Write(b)
	return err
}

// reply answers request id with result, or with err when it isn't nil.
func (c *conn) reply(id uint64, result any, err error) error {
	if err != nil {
		var re *replyError
		if !errors.As(err, &re) {
			re = &replyError{Code: "internal", Message: err.Error()}
		}
		return c.send(map[string]any{"type": "reply", "id": id, "error": re})
	}
	if result == nil {
		result = struct{}{}
	}
	return c.send(map[string]any{"type": "reply", "id": id, "result": result})
}

func (c *conn) ack(blockID string, seq uint64) error {
	return c.send(map[string]any{"type": "ack", "block_id": blockID, "seq": seq})
}
