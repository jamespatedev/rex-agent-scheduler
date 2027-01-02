package main

import (
	"bufio"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"net"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestFrames(t *testing.T) {
	b := appendFrame(nil, frameData, []byte("hi"))
	if want := []byte{1, 0, 0, 0, 2, 'h', 'i'}; !bytes.Equal(b, want) {
		t.Fatalf("appendFrame = %v, want %v", b, want)
	}
	b = appendFrame(b, frameWatched, []byte{1})
	r := bytes.NewReader(b)
	f, err := readFrame(r)
	if err != nil || f.typ != frameData || string(f.payload) != "hi" {
		t.Fatalf("first frame = %+v, %v", f, err)
	}
	f, err = readFrame(r)
	if err != nil || f.typ != frameWatched || !bytes.Equal(f.payload, []byte{1}) {
		t.Fatalf("second frame = %+v, %v", f, err)
	}
	if _, err := readFrame(r); err != io.EOF {
		t.Fatalf("after the last frame: %v, want EOF", err)
	}
	if _, err := readFrame(bytes.NewReader([]byte{1, 0xff, 0, 0, 0})); err == nil {
		t.Fatal("a 4 GB frame was accepted")
	}
	cols, rows, err := parseResize([]byte{0, 0, 0, 120, 0, 0, 0, 40, 0, 0, 0, 8, 0, 0, 0, 16})
	if err != nil || cols != 120 || rows != 40 {
		t.Fatalf("parseResize = %d, %d, %v", cols, rows, err)
	}
	if _, _, err := parseResize([]byte{1, 2}); err == nil {
		t.Fatal("a short resize frame was accepted")
	}
}

func TestDecodeToken(t *testing.T) {
	tok, err := decodeToken("fCnvFE81FMFaU0ZqmKVrow")
	if err != nil || len(tok) != 16 {
		t.Fatalf("decodeToken = %v, %v", tok, err)
	}
	if _, err := decodeToken("abc"); err == nil {
		t.Fatal("a short token was accepted")
	}
	if _, err := decodeToken("!!!!"); err == nil {
		t.Fatal("a bad token was accepted")
	}
}

func TestSplitKeys(t *testing.T) {
	cases := map[string][]string{
		"j":                {"j"},
		"\x1b[A\x1b[B":     {"up", "down"},
		"\x1bOA":           {"up"},
		"\r":               {"enter"},
		"\r\n":             {"enter"},
		"\n":               {"enter"},
		"\x1b[C\x1b[1;5Dq": {"q"}, // other arrows skipped whole
		"\x1b[<0;10;5Mr":   {"r"}, // a mouse report skipped whole
		"\x1b":             nil,   // a lone escape
		"\x1b[1;":          nil,   // cut off
		"é\x03p":           {"p"}, // UTF-8 and control characters skipped
		"jj\x1b[Bk":        {"j", "j", "down", "k"},
	}
	for in, want := range cases {
		if got := splitKeys([]byte(in)); !reflect.DeepEqual(got, want) {
			t.Errorf("splitKeys(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestParseNames(t *testing.T) {
	rows := parseNames("ok\t0\t/a/ok.md\t/s/screen.txt\tsession:1\twindow:2\nbad\t1\t/a/bad.md\t\t\t\n\nshort\t0\n")
	want := []agentRow{
		{name: "ok", path: "/a/ok.md", screen: "/s/screen.txt", sessionID: "session:1", windowID: "window:2"},
		{name: "bad", paused: true, path: "/a/bad.md"},
		{name: "short"},
	}
	if !reflect.DeepEqual(rows, want) {
		t.Fatalf("parseNames = %+v\nwant %+v", rows, want)
	}
}

func TestSelectedIndex(t *testing.T) {
	rows := []agentRow{{name: "a"}, {name: "b"}, {name: "c"}}
	for _, c := range []struct {
		name string
		sel  int
		want int
	}{{"b", 1, 2}, {"gone", 3, 3}, {"gone", 9, 3}, {"", 0, 1}} {
		if got := selectedIndex(rows, c.name, c.sel); got != c.want {
			t.Errorf("selectedIndex(%q, %d) = %d, want %d", c.name, c.sel, got, c.want)
		}
	}
	if got := selectedIndex(nil, "a", 2); got != 1 {
		t.Errorf("selectedIndex with no rows = %d, want 1", got)
	}
}

func TestRexError(t *testing.T) {
	if got := rexError("Usage...\nError: no agent \"x\"\n", io.EOF); got != `no agent "x"` {
		t.Errorf("rexError = %q", got)
	}
	if got := rexError("  boom\n", io.EOF); got != "boom" {
		t.Errorf("rexError = %q", got)
	}
	if got := rexError("", io.EOF); got != "EOF" {
		t.Errorf("rexError = %q", got)
	}
}

// harness runs serve() on pipes, with a fake rex that draws "SCREEN" and writes a names file, and records each
// command it was given.
type harness struct {
	t      *testing.T
	toP    *os.File // the server's end: writes to the plugin
	fromP  *bufio.Reader
	done   chan error
	dir    string
	calls  string // the fake rex's log
	sock   string
	listen net.Listener
}

const fakeRex = `#!/bin/sh
echo "$*" >>"$CALLS"
for a in "$@"; do case $a in tmp=*) t=${a#tmp=} ;; esac; done
if [ -n "${t:-}" ]; then
  printf 'ok\t0\t/a/ok.md\t/s/ok.txt\tsession:1\twindow:9\nbad\t1\t/a/bad.md\t\t\t\n' >"$t/names"
  printf 'SCREEN'
fi
case $* in *agents_run_now*name=bad*) echo "Error: bad is broken" >&2; exit 1 ;; esac
exit 0
`

func newHarness(t *testing.T) *harness {
	t.Helper()
	dir := t.TempDir()
	bin := filepath.Join(dir, "bin")
	os.MkdirAll(bin, 0o755)
	if err := os.WriteFile(filepath.Join(bin, "rex"), []byte(fakeRex), 0o755); err != nil {
		t.Fatal(err)
	}
	h := &harness{t: t, dir: dir, calls: filepath.Join(dir, "calls"), sock: filepath.Join(dir, "d.sock")}
	t.Setenv("REX_BIN_DIR", bin)
	t.Setenv("CALLS", h.calls)
	l, err := net.Listen("unix", h.sock)
	if err != nil {
		t.Fatal(err)
	}
	h.listen = l
	pr, pw, _ := os.Pipe() // server -> plugin
	qr, qw, _ := os.Pipe() // plugin -> server
	h.toP, h.fromP = pw, bufio.NewReader(qr)
	h.done = make(chan error, 1)
	go func() { h.done <- serve(newConn(pr, qw)); qw.Close() }()
	t.Cleanup(func() { pw.Close(); l.Close() })

	settings, _ := json.Marshal(map[string]any{"repo": dir, "refresh": 60})
	h.send(map[string]any{"type": "hello", "api_revision": apiRevision + 1, "name": "agents", "scratch_dir": dir,
		"data_endpoint": h.sock, "settings": json.RawMessage(settings)})
	w := h.recv()
	if w["type"] != "welcome" || w["api_revision"] != float64(apiRevision) {
		t.Fatalf("welcome = %v", w)
	}
	cs := w["creators"].([]any)
	if c := cs[0].(map[string]any); c["name"] != creatorName {
		t.Fatalf("creator = %v", c["name"])
	}
	return h
}

func (h *harness) send(m map[string]any) {
	h.t.Helper()
	b, _ := json.Marshal(m)
	if _, err := h.toP.Write(append(b, '\n')); err != nil {
		h.t.Fatal(err)
	}
}

func (h *harness) recv() map[string]any {
	h.t.Helper()
	type res struct {
		line []byte
		err  error
	}
	ch := make(chan res, 1)
	go func() { l, err := h.fromP.ReadBytes('\n'); ch <- res{l, err} }()
	select {
	case r := <-ch:
		if r.err != nil {
			h.t.Fatalf("reading from the plugin: %v", r.err)
		}
		var m map[string]any
		if err := json.Unmarshal(r.line, &m); err != nil {
			h.t.Fatalf("plugin sent %q: %v", r.line, err)
		}
		return m
	case <-time.After(5 * time.Second):
		h.t.Fatal("the plugin didn't answer")
	}
	return nil
}

// request sends a request and returns its reply.
func (h *harness) request(id int, m map[string]any) map[string]any {
	h.t.Helper()
	m["id"] = id
	h.send(m)
	r := h.recv()
	if r["type"] != "reply" || r["id"] != float64(id) {
		h.t.Fatalf("reply to %v = %v", m["type"], r)
	}
	return r
}

func (h *harness) log() string {
	b, _ := os.ReadFile(h.calls)
	return string(b)
}

func eventually(t *testing.T, what string, ok func() bool) {
	t.Helper()
	for end := time.Now().Add(5 * time.Second); time.Now().Before(end); time.Sleep(20 * time.Millisecond) {
		if ok() {
			return
		}
	}
	t.Fatalf("timed out waiting for %s", what)
}

func TestProtocol(t *testing.T) {
	h := newHarness(t)
	const B = "block:1"
	if r := h.request(1, map[string]any{"type": "block.create", "session_id": "session:1", "block_id": B,
		"creator": creatorName, "flavor": "panel"}); r["error"] != nil {
		t.Fatalf("block.create: %v", r)
	}
	if r := h.request(2, map[string]any{"type": "block.create", "block_id": "block:x", "creator": "other"}); r["error"] == nil {
		t.Fatal("block.create for another creator succeeded")
	}

	h.send(map[string]any{"type": "block.event", "block_id": B, "seq": 7, "event": map[string]any{"type": "x"}})
	if a := h.recv(); a["type"] != "ack" || a["seq"] != float64(7) || a["block_id"] != B {
		t.Fatalf("ack = %v", a)
	}
	if r := h.request(3, map[string]any{"type": "ping"}); r["error"] != nil {
		t.Fatalf("ping: %v", r)
	}
	if r := h.request(4, map[string]any{"type": "something.new"}); r["error"] == nil {
		t.Fatal("an unknown request succeeded")
	}
	if r := h.request(5, map[string]any{"type": "block.call", "block_id": B, "method": "nope"}); r["error"].(map[string]any)["code"] != "method_not_found" {
		t.Fatalf("unknown method: %v", r)
	}
	if r := h.request(6, map[string]any{"type": "block.call", "block_id": "block:none", "method": "state"}); r["error"] == nil {
		t.Fatal("a call on an unknown block succeeded")
	}

	// The terminal: the plugin dials the data socket and sends 0x01 and the token, then draws.
	tok := make([]byte, 16)
	for i := range tok {
		tok[i] = byte(i)
	}
	if r := h.request(7, map[string]any{"type": "terminal.open", "block_id": B, "stream_id": 2,
		"token": base64.RawURLEncoding.EncodeToString(tok), "size": map[string]any{"columns": 100, "rows": 30}}); r["error"] != nil {
		t.Fatalf("terminal.open: %v", r)
	}
	c, err := h.listen.Accept()
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	hdr := make([]byte, 17)
	if _, err := io.ReadFull(c, hdr); err != nil || hdr[0] != 1 || !bytes.Equal(hdr[1:], tok) {
		t.Fatalf("stream header = %v, %v", hdr, err)
	}
	f, err := readFrame(c)
	if err != nil || f.typ != frameData || string(f.payload) != "SCREEN" {
		t.Fatalf("first draw = %+v, %v", f, err)
	}
	if l := h.log(); !strings.Contains(l, "width=100 height=30 selected=1 view=details") {
		t.Fatalf("draw command: %s", l)
	}

	// Keys: down selects bad; h shows its history; a failed action shows rex's error as the note.
	go func() {
		c.Write(appendFrame(nil, frameContext, []byte("\x01{}")))
		c.Write(appendFrame(nil, frameData, []byte("\x1b[Bh")))
	}()
	readFrame(c)
	readFrame(c)
	state := func() map[string]any {
		return h.request(8, map[string]any{"type": "block.call", "block_id": B, "method": "state"})["result"].(map[string]any)
	}
	eventually(t, "the history view", func() bool { s := state(); return s["selected"] == "bad" && s["view"] == "history" })
	if r := h.request(9, map[string]any{"type": "block.call", "block_id": B, "method": "run_now"}); r["error"].(map[string]any)["message"] != "bad is broken" {
		t.Fatalf("run_now on bad: %v", r)
	}
	if r := h.request(10, map[string]any{"type": "block.call", "block_id": B, "method": "toggle_pause"}); r["result"].(map[string]any)["note"] != "Resumed bad" {
		t.Fatalf("toggle_pause on bad (paused): %v", r)
	}
	if r := h.request(11, map[string]any{"type": "block.call", "block_id": B, "method": "show_tab"}); r["error"].(map[string]any)["message"] != "bad has no run tab yet" {
		t.Fatalf("show_tab on bad: %v", r)
	}
	if r := h.request(12, map[string]any{"type": "block.call", "block_id": B, "method": "show_tab", "args": map[string]any{"name": "ok"}}); r["error"] != nil {
		t.Fatalf("show_tab on ok: %v", r)
	}
	if l := h.log(); !strings.Contains(l, "focus -s session:1 window:9") || !strings.Contains(l, "agents_resume name=bad") {
		t.Fatalf("actions: %s", l)
	}
	if r := h.request(13, map[string]any{"type": "block.call", "block_id": B, "method": "view", "args": map[string]any{"view": "sideways"}}); r["error"] == nil {
		t.Fatal("a bad view was accepted")
	}
	if r := h.request(14, map[string]any{"type": "block.call", "block_id": B, "method": "select", "args": map[string]any{"name": "ok"}}); r["result"].(map[string]any)["selected"] != "ok" {
		t.Fatalf("select: %v", r)
	}
	// Enter on ok: focuses its tab (a second focus call).
	c.Write(appendFrame(nil, frameData, []byte("\r")))
	eventually(t, "enter", func() bool { return strings.Count(h.log(), "focus -s session:1 window:9") == 2 })

	// Resize redraws at the new size.
	sz := make([]byte, 16)
	sz[3], sz[7] = 90, 20
	c.Write(appendFrame(nil, frameResize, sz))
	eventually(t, "a redraw at 90x20", func() bool { return strings.Contains(h.log(), "width=90 height=20") })

	// Snapshot and restore keep the selection and the view.
	snap := t.TempDir()
	h.request(15, map[string]any{"type": "block.call", "block_id": B, "method": "view", "args": map[string]any{"view": "next"}})
	if r := h.request(16, map[string]any{"type": "block.snapshot", "block_id": B, "dir": snap}); r["error"] != nil {
		t.Fatalf("snapshot: %v", r)
	}
	h.request(17, map[string]any{"type": "block.close", "block_id": B})
	h.request(18, map[string]any{"type": "block.restore", "session_id": "session:1", "block_id": B,
		"creator": creatorName, "dir": snap})
	if s := state(); s["selected"] != "ok" || s["view"] != "next" {
		t.Fatalf("restored state = %v", s)
	}

	h.send(map[string]any{"type": "shutdown", "grace_ms": 5000})
	if m := h.recv(); m["type"] != "bye" {
		t.Fatalf("after shutdown: %v", m)
	}
	select {
	case err := <-h.done:
		if err != nil {
			t.Fatalf("serve: %v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("serve didn't return after shutdown")
	}
}

func TestParseSettings(t *testing.T) {
	s := parseSettings(json.RawMessage(`{"repo":"/r","agents_dir":"/a","refresh":0}`))
	if s.Repo != "/r" || s.AgentsDir != "/a" || s.Refresh != 5 {
		t.Fatalf("parseSettings = %+v", s)
	}
	if s := parseSettings(nil); s.Repo == "" || s.Refresh != 5 {
		t.Fatalf("parseSettings(nil) = %+v", s)
	}
}

// Rex leaves out a default key whose action no method lists, so the catalog must name every one.
func TestKeysNameListedActions(t *testing.T) {
	api := creator()["api"].(map[string]any)
	listed := map[string]bool{}
	for name, m := range api["methods"].(map[string]any) {
		method := m.(map[string]any)
		if _, ok := method["action"]; ok {
			t.Errorf("method %s has a lone action, which Rex ignores: use actions", name)
		}
		actions, _ := method["actions"].([]map[string]any)
		for _, a := range actions {
			listed[a["name"].(string)] = true
		}
	}
	for _, k := range api["keys"].([]map[string]any) {
		if !listed[k["action"].(string)] {
			t.Errorf("key %v: no method lists the action %v", k["key"], k["action"])
		}
	}
}
