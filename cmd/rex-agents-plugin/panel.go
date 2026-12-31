package main

// One panel block: what it shows (the selected agent, the view, a note), its terminal stream, and the keys and
// methods that act on it. panel.lua draws each screen; this file decides when, and with what.

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"
)

// settings come from rex.plugin{ settings = ... }, which setup{} fills in from its own options.
type settings struct {
	Repo      string `json:"repo"`
	AgentsDir string `json:"agents_dir"`
	StateDir  string `json:"state_dir"`
	Session   string `json:"session"`
	Server    string `json:"server"`
	Refresh   int    `json:"refresh"` // seconds between redraws
}

// rexCLI runs the rex command line against the server that runs the plugin (the server sets REX_SERVER).
type rexCLI struct {
	bin string
	env []string
}

func newRexCLI(set settings) *rexCLI {
	bin := "rex"
	if d := os.Getenv("REX_BIN_DIR"); d != "" {
		bin = filepath.Join(d, "rex")
	}
	env := os.Environ()
	if set.Server != "" {
		env = append(env, "REX_SERVER="+set.Server)
	}
	return &rexCLI{bin: bin, env: env}
}

// run returns rex's output. When rex fails, the error is its "Error: ..." lines (or all of stderr).
func (r *rexCLI) run(args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, r.bin, append([]string{"--autostart=false"}, args...)...)
	cmd.Env = r.env
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		return out, errors.New(rexError(stderr.String(), err))
	}
	return out, nil
}

func rexError(stderr string, err error) string {
	var msgs []string
	for _, l := range strings.Split(stderr, "\n") {
		if m, ok := strings.CutPrefix(l, "Error: "); ok {
			msgs = append(msgs, m)
		}
	}
	if len(msgs) == 0 {
		if s := strings.TrimSpace(stderr); s != "" {
			return s
		}
		return err.Error()
	}
	return strings.Join(msgs, " ")
}

// apiCall calls a server method with a JSON payload.
func (r *rexCLI) apiCall(method string, payload any) ([]byte, error) {
	b, err := json.Marshal(payload)
	if err != nil {
		return nil, err
	}
	return r.run("api", "call", method, string(b))
}

// agentRow is one line of panel.lua's names file.
type agentRow struct {
	name, path, screen, sessionID, windowID string
	paused                                  bool
}

func parseNames(data string) []agentRow {
	var rows []agentRow
	for _, line := range strings.Split(data, "\n") {
		if line == "" {
			continue
		}
		f := strings.Split(line, "\t")
		for len(f) < 6 {
			f = append(f, "")
		}
		rows = append(rows, agentRow{name: f[0], paused: f[1] == "1", path: f[2], screen: f[3], sessionID: f[4],
			windowID: f[5]})
	}
	return rows
}

var views = map[string]bool{"details": true, "history": true, "next": true}

type block struct {
	p       *plugin
	id      string
	session string
	tmp     string // panel.lua's files for this block

	mu      sync.Mutex
	selName string // the selected agent, by name, so the selection follows it when agents come and go
	sel     int    // its row, from 1
	view    string
	note    string
	cols    int
	rows    int
	watched bool
	st      *stream
	agents  []agentRow // from the last draw

	drawMu sync.Mutex // one draw at a time
	wake   chan struct{}
	done   chan struct{}
	closed sync.Once
}

func newBlock(p *plugin, id, session string) *block {
	safe := strings.NewReplacer(":", "_", "/", "_").Replace(id)
	b := &block{p: p, id: id, session: session, tmp: filepath.Join(p.scratch, safe), sel: 1, view: "details",
		cols: 80, rows: 24, wake: make(chan struct{}, 1), done: make(chan struct{})}
	os.MkdirAll(b.tmp, 0o700)
	go b.loop()
	return b
}

func (b *block) close() {
	b.closed.Do(func() {
		close(b.done)
		b.mu.Lock()
		if b.st != nil {
			b.st.close()
			b.st = nil
		}
		b.mu.Unlock()
		os.RemoveAll(b.tmp)
	})
}

// redraw asks for a draw soon (requests that come in while one is waiting are merged).
func (b *block) redraw() {
	select {
	case b.wake <- struct{}{}:
	default:
	}
}

func (b *block) loop() {
	t := time.NewTicker(time.Duration(b.p.set.Refresh) * time.Second)
	defer t.Stop()
	for {
		select {
		case <-b.done:
			return
		case <-t.C:
		case <-b.wake:
		}
		b.draw()
	}
}

// savedState is what a snapshot keeps, so a restored panel shows what it showed.
type savedState struct {
	Selected string `json:"selected"`
	View     string `json:"view"`
}

func (b *block) snapshot(dir string) error {
	b.mu.Lock()
	s := savedState{Selected: b.selName, View: b.view}
	b.mu.Unlock()
	data, _ := json.Marshal(s)
	return os.WriteFile(filepath.Join(dir, "panel.json"), data, 0o600)
}

func (b *block) restore(dir string) {
	data, err := os.ReadFile(filepath.Join(dir, "panel.json"))
	if err != nil {
		return
	}
	var s savedState
	if json.Unmarshal(data, &s) != nil {
		return
	}
	b.mu.Lock()
	b.selName = s.Selected
	if views[s.View] {
		b.view = s.View
	}
	b.mu.Unlock()
}

// attach takes over a new terminal stream and reads its input until it ends.
func (b *block) attach(st *stream, size termSize) {
	b.mu.Lock()
	if b.st != nil {
		b.st.close()
	}
	b.st = st
	if size.Columns > 0 && size.Rows > 0 {
		b.cols, b.rows = size.Columns, size.Rows
	}
	b.mu.Unlock()
	// A new stream is a new terminal: report every Program Status record again.
	os.Remove(filepath.Join(b.tmp, "status"))
	os.Remove(filepath.Join(b.tmp, "records"))
	b.redraw()

	for {
		f, err := readFrame(st.c)
		if err != nil {
			break
		}
		switch f.typ {
		case frameData:
			for _, k := range splitKeys(f.payload) {
				b.key(k)
			}
		case frameResize:
			if cols, rows, err := parseResize(f.payload); err == nil && cols > 0 && rows > 0 {
				b.mu.Lock()
				b.cols, b.rows = cols, rows
				b.mu.Unlock()
				b.redraw()
			}
		case frameWatched:
			b.mu.Lock()
			b.watched = len(f.payload) > 0 && f.payload[0] == 1
			b.mu.Unlock()
			if len(f.payload) > 0 && f.payload[0] == 1 {
				b.redraw()
			}
		}
	}
	b.mu.Lock()
	if b.st == st {
		b.st = nil
	}
	b.mu.Unlock()
	st.close()
}

// selectedIndex finds the selected agent's row in rows: by name, else the remembered row, kept in range.
func selectedIndex(rows []agentRow, name string, sel int) int {
	for i, r := range rows {
		if r.name == name {
			return i + 1
		}
	}
	return max(1, min(sel, len(rows)))
}

func (b *block) draw() {
	b.drawMu.Lock()
	defer b.drawMu.Unlock()
	b.mu.Lock()
	st := b.st
	if st == nil { // nothing to draw on; the next stream redraws
		b.mu.Unlock()
		return
	}
	sel := selectedIndex(b.agents, b.selName, b.sel)
	view, note, cols, rows := b.view, b.note, b.cols, b.rows
	b.mu.Unlock()

	os.WriteFile(filepath.Join(b.tmp, "note"), []byte(note+"\n"), 0o600)
	set := b.p.set
	args := []string{"do", filepath.Join(set.Repo, "panel.lua"), "repo=" + set.Repo, "tmp=" + b.tmp,
		"width=" + strconv.Itoa(cols), "height=" + strconv.Itoa(rows), "selected=" + strconv.Itoa(sel), "view=" + view,
		"label=1"}
	for k, v := range map[string]string{"agents_dir": set.AgentsDir, "state_dir": set.StateDir, "session": set.Session} {
		if v != "" {
			args = append(args, k+"="+v)
		}
	}
	out, err := b.p.rex.run(args...)
	if err != nil {
		out = []byte("\x1b[H\x1b[2Jrex-agents-plugin: drawing failed:\r\n" +
			strings.ReplaceAll(err.Error(), "\n", "\r\n") + "\r\n")
	}

	names, _ := os.ReadFile(filepath.Join(b.tmp, "names"))
	agents := parseNames(string(names))
	b.mu.Lock()
	b.agents = agents
	// Keep the selection (a key may have moved it while this drew), unless its agent is gone: then the row.
	b.sel = selectedIndex(agents, b.selName, b.sel)
	if len(agents) > 0 {
		b.selName = agents[b.sel-1].name
	}
	b.mu.Unlock()
	st.write(out)
}

// target is the agent a key or method acts on: the one named, else the selected one.
func (b *block) target(name string) (agentRow, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if name != "" {
		for _, r := range b.agents {
			if r.name == name {
				return r, nil
			}
		}
		return agentRow{name: name}, nil // not drawn yet: the actions check the name
	}
	if len(b.agents) == 0 {
		return agentRow{}, userError("no agent is selected")
	}
	return b.agents[selectedIndex(b.agents, b.selName, b.sel)-1], nil
}

func (b *block) move(delta int) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if len(b.agents) == 0 {
		return
	}
	i := max(1, min(selectedIndex(b.agents, b.selName, b.sel)+delta, len(b.agents)))
	b.sel, b.selName = i, b.agents[i-1].name
}

func (b *block) selectName(name string) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	for i, r := range b.agents {
		if r.name == name {
			b.sel, b.selName = i+1, name
			return nil
		}
	}
	return userError("no agent %q in the panel", name)
}

// toggleView switches to view, or back to details when it's already showing.
func (b *block) toggleView(view string) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.view == view {
		b.view = "details"
	} else {
		b.view = view
	}
}

func (b *block) setView(view string) error {
	if !views[view] {
		return userError("view must be details, history or next, not %q", view)
	}
	b.mu.Lock()
	b.view = view
	b.mu.Unlock()
	return nil
}

func (b *block) setNote(s string) {
	b.mu.Lock()
	b.note = s
	b.mu.Unlock()
}

// key handles one key press; what it did (or why it couldn't) shows as the note.
func (b *block) key(k string) {
	b.setNote("")
	var note string
	var err error
	switch k {
	case "up", "k":
		b.move(-1)
	case "down", "j":
		b.move(1)
	case "enter":
		note, err = b.act("show_tab", "")
	case "r":
		note, err = b.act("run_now", "")
	case "p":
		note, err = b.act("toggle_pause", "")
	case "h":
		b.toggleView("history")
	case "n":
		b.toggleView("next")
	case "v":
		note, err = b.act("open_screen", "")
	case "e":
		note, err = b.act("edit", "")
	case "q", "Q":
		if _, err := b.p.rex.apiCall("block.close", map[string]string{"session_id": b.session, "block_id": b.id}); err != nil {
			note = "couldn't close the panel: " + err.Error()
		}
	default:
		return
	}
	if err != nil {
		note = err.Error()
	}
	b.setNote(note)
	b.redraw()
}

// act runs one of the panel's actions on the agent named (or the selected one). It returns a note for the person.
func (b *block) act(action, name string) (string, error) {
	r, err := b.target(name)
	if err != nil {
		return "", err
	}
	rex := b.p.rex
	switch action {
	case "run_now":
		if _, err := rex.run("do", "agents_run_now", "name="+r.name); err != nil {
			return "", err
		}
		return "Started a run of " + r.name, nil
	case "toggle_pause":
		// The names file says whether it's paused; an agent named before the first draw counts as running.
		if r.paused {
			if _, err := rex.run("do", "agents_resume", "name="+r.name); err != nil {
				return "", err
			}
			return "Resumed " + r.name, nil
		}
		if _, err := rex.run("do", "agents_pause", "name="+r.name); err != nil {
			return "", err
		}
		return "Paused " + r.name, nil
	case "show_tab":
		if r.windowID == "" {
			return "", userError("%s has no run tab yet", r.name)
		}
		if _, err := rex.run("focus", "-s", r.sessionID, r.windowID); err != nil {
			return "", userError("%s's last tab has been closed (v: its saved screen)", r.name)
		}
		return "", nil
	case "open_screen":
		if r.screen == "" {
			return "", userError("%s has no saved screen", r.name)
		}
		return "", b.openWindow(r.name+": last screen", `exec ${PAGER:-less} +G "$1"`, r.screen)
	case "edit":
		if r.path == "" {
			return "", userError("%s's file isn't known yet", r.name)
		}
		return "", b.openWindow(r.name+": edit", `exec ${VISUAL:-${EDITOR:-vi}} "$1"`, r.path)
	}
	return "", fmt.Errorf("unknown action %q", action)
}

// openWindow opens a tab next to the panel running sh -c script with one argument (a pager, an editor).
func (b *block) openWindow(label, script, arg string) error {
	_, err := b.p.rex.apiCall("session.new_window", map[string]any{
		"session_id": b.session, "window_label": label, "focus": true,
		"layout": map[string]any{"block": map[string]any{
			"flavor":  "com.superlogical.terminal.shell",
			"options": map[string]any{"command": []string{"sh", "-c", script, "sh", arg}},
		}},
	})
	return err
}

// state is what the state method returns.
func (b *block) state() map[string]any {
	b.mu.Lock()
	defer b.mu.Unlock()
	names := make([]string, len(b.agents))
	for i, r := range b.agents {
		names[i] = r.name
	}
	return map[string]any{"selected": b.selName, "view": b.view, "note": b.note, "agents": names,
		"columns": b.cols, "rows": b.rows, "watched": b.watched, "attached": b.st != nil}
}

type callArgs struct {
	Name string `json:"name"`
	View string `json:"view"`
}

// call runs one of the block's methods (see catalog.go).
func (b *block) call(method string, raw json.RawMessage) (any, error) {
	var a callArgs
	if len(raw) > 0 && string(raw) != "null" {
		if err := json.Unmarshal(raw, &a); err != nil {
			return nil, userError("arguments: %v", err)
		}
	}
	switch method {
	case "state":
		return b.state(), nil
	case "refresh":
		b.redraw()
		return b.state(), nil
	case "select":
		if a.Name == "" {
			return nil, userError("name is required")
		}
		if err := b.selectName(a.Name); err != nil {
			return nil, err
		}
		b.redraw()
		return b.state(), nil
	case "view":
		if err := b.setView(a.View); err != nil {
			return nil, err
		}
		b.redraw()
		return b.state(), nil
	case "run_now", "toggle_pause", "show_tab", "open_screen", "edit":
		note, err := b.act(method, a.Name)
		if err != nil {
			return nil, err
		}
		b.setNote(note)
		b.redraw()
		return map[string]any{"note": note}, nil
	}
	return nil, &replyError{Code: "method_not_found", Message: fmt.Sprintf("the panel has no method %q", method)}
}
