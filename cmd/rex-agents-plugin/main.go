// rex-agents-plugin is rex-agent-scheduler's status panel as a Rex block type: a block that shows every agent's next
// run, state and last result, with keys, methods and command-palette actions to act on them. Rex starts it from
// rex.plugin{} in init.lua, which setup{} declares when this binary has been built:
//
//	go build -o bin/rex-agents-plugin ./cmd/rex-agents-plugin
//
// It reuses panel.lua to draw each screen, so it shows exactly what the shell panel (bin/rex-agents-panel) shows.
package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"os"
	"path/filepath"
	"sync"
)

func main() {
	log.SetFlags(0)
	log.SetPrefix("rex-agents-plugin: ")
	if len(os.Args) > 1 && (os.Args[1] == "-h" || os.Args[1] == "--help") {
		fmt.Println("rex-agents-plugin: rex-agent-scheduler's status panel as a Rex block plugin.\n" +
			"Rex starts it from rex.plugin{} in init.lua; setup{} declares it once this binary is built.")
		return
	}
	r, w, err := openPipes()
	if err != nil {
		log.Fatal(err)
	}
	if err := serve(newConn(r, w)); err != nil {
		log.Fatal(err)
	}
}

type plugin struct {
	c       *conn
	hello   *msg
	set     settings
	rex     *rexCLI
	scratch string
	mu      sync.Mutex
	blocks  map[string]*block
}

// serve runs the plugin until the server says shutdown (nil) or the pipe breaks.
func serve(c *conn) error {
	m, err := c.read()
	if err != nil {
		return fmt.Errorf("waiting for the server's hello: %w", err)
	}
	if m.Type != "hello" {
		return fmt.Errorf("the server sent %q before hello", m.Type)
	}
	p := &plugin{c: c, hello: m, blocks: map[string]*block{}}
	p.set = parseSettings(m.Settings)
	p.rex = newRexCLI(p.set)
	p.scratch = m.ScratchDir
	if p.scratch == "" {
		p.scratch = os.TempDir()
	}
	rev := min(m.APIRevision, apiRevision)
	if err := c.send(map[string]any{"type": "welcome", "api_revision": rev, "version": version,
		"creators": []any{creator()}}); err != nil {
		return err
	}
	for {
		m, err := c.read()
		if err != nil {
			if errors.Is(err, io.EOF) {
				return errors.New("the server closed the pipe")
			}
			if m == nil && !isJSONError(err) {
				return err
			}
			log.Print(err)
			continue
		}
		if p.handle(m) {
			return nil
		}
	}
}

const version = "0.1.0"

func isJSONError(err error) bool {
	var se *json.SyntaxError
	var te *json.UnmarshalTypeError
	return errors.As(err, &se) || errors.As(err, &te)
}

// parseSettings reads the settings, filling in what's missing: the repository is the one this binary is in.
func parseSettings(raw json.RawMessage) settings {
	var s settings
	if len(raw) > 0 {
		if err := json.Unmarshal(raw, &s); err != nil {
			log.Printf("settings: %v", err)
		}
	}
	if s.Repo == "" {
		if exe, err := os.Executable(); err == nil {
			s.Repo = filepath.Dir(filepath.Dir(exe)) // bin/rex-agents-plugin -> the repository
		}
	}
	if s.Refresh < 1 || s.Refresh > 60 {
		s.Refresh = 5
	}
	return s
}

func (p *plugin) block(id string) *block {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.blocks[id]
}

// handle acts on one message; it returns true when the plugin should exit.
func (p *plugin) handle(m *msg) bool {
	reply := func(result any, err error) {
		if m.ID != nil {
			if serr := p.c.reply(*m.ID, result, err); serr != nil {
				log.Printf("reply to %s: %v", m.Type, serr)
			}
		}
	}
	switch m.Type {
	case "block.create", "block.restore":
		if m.Creator != "" && m.Creator != creatorName {
			reply(nil, userError("this plugin has no creator %q", m.Creator))
			return false
		}
		p.mu.Lock()
		b := p.blocks[m.BlockID]
		if b == nil {
			b = newBlock(p, m.BlockID, m.SessionID)
			p.blocks[m.BlockID] = b
		}
		p.mu.Unlock()
		if m.Dir != "" {
			b.restore(m.Dir)
		}
		reply(nil, nil)
	case "block.snapshot":
		var err error
		if b := p.block(m.BlockID); b != nil && m.Dir != "" {
			err = b.snapshot(m.Dir)
		}
		reply(nil, err)
	case "block.close":
		p.mu.Lock()
		b := p.blocks[m.BlockID]
		delete(p.blocks, m.BlockID)
		p.mu.Unlock()
		if b != nil {
			b.close()
		}
		reply(nil, nil)
	case "block.call":
		b := p.block(m.BlockID)
		if b == nil {
			reply(nil, &replyError{Code: "not_found", Message: "no such panel block"})
			return false
		}
		go func() { reply(b.call(m.Method, m.Args)) }() // actions can take a while; keep reading meanwhile
	case "terminal.open":
		b := p.block(m.BlockID)
		if b == nil {
			reply(nil, &replyError{Code: "not_found", Message: "no such panel block"})
			return false
		}
		reply(nil, nil)
		go func() {
			st, err := dialStream(p.hello.DataEndpoint, m.StreamID, m.Token)
			if err != nil {
				log.Printf("terminal stream for %s: %v", m.BlockID, err)
				return
			}
			b.attach(st, m.Size)
		}()
	case "block.event", "block.action":
		if err := p.c.ack(m.BlockID, m.Seq); err != nil {
			log.Printf("ack: %v", err)
		}
	case "ping":
		reply(nil, nil)
	case "shutdown":
		p.mu.Lock()
		for _, b := range p.blocks {
			b.close()
		}
		p.mu.Unlock()
		p.c.send(map[string]any{"type": "bye"})
		return true
	default:
		// Something newer than this plugin: refuse requests, skip the rest.
		reply(nil, &replyError{Code: "unsupported", Message: fmt.Sprintf("rex-agents-plugin doesn't handle %s", m.Type)})
	}
	return false
}
