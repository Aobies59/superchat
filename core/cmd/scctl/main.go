// scctl is a small command-line client for superchat-core, for testing without the app.
//
//	scctl networks
//	scctl login <network> [flow]
//	scctl logout <network> <account>
//	scctl rooms
//	scctl msgs <room> [limit]
//	scctl send <room> <text...>
//	scctl react <room> <event> <emoji>
//	scctl read <room>
//	scctl watch
package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/skip2/go-qrcode"
)

type rpcClient struct {
	conn    net.Conn
	lock    sync.Mutex
	nextID  int64
	pending map[int64]chan json.RawMessage
	events  chan json.RawMessage
}

func dial() *rpcClient {
	home, _ := os.UserHomeDir()
	sock := filepath.Join(home, "Library", "Application Support", "Superchat", "core.sock")
	if v := os.Getenv("SUPERCHAT_SOCKET"); v != "" {
		sock = v
	}
	conn, err := net.Dial("unix", sock)
	if err != nil {
		fail("can't connect to superchat-core at %s: %v", sock, err)
	}
	c := &rpcClient{conn: conn, pending: make(map[int64]chan json.RawMessage), events: make(chan json.RawMessage, 1024)}
	go c.readLoop()
	return c
}

func (c *rpcClient) readLoop() {
	sc := bufio.NewScanner(c.conn)
	sc.Buffer(make([]byte, 64*1024), 16*1024*1024)
	for sc.Scan() {
		line := append([]byte(nil), sc.Bytes()...)
		var head struct {
			ID     int64  `json:"id"`
			Method string `json:"method"`
		}
		_ = json.Unmarshal(line, &head)
		if head.Method == "event" {
			c.events <- line
			continue
		}
		c.lock.Lock()
		ch := c.pending[head.ID]
		delete(c.pending, head.ID)
		c.lock.Unlock()
		if ch != nil {
			ch <- line
		}
	}
	fail("connection closed")
}

func (c *rpcClient) call(method string, params any, out any) error {
	c.lock.Lock()
	c.nextID++
	reqID := c.nextID
	ch := make(chan json.RawMessage, 1)
	c.pending[reqID] = ch
	c.lock.Unlock()
	data, _ := json.Marshal(map[string]any{"id": reqID, "method": method, "params": params})
	if _, err := c.conn.Write(append(data, '\n')); err != nil {
		return err
	}
	var resp struct {
		Result json.RawMessage `json:"result"`
		Error  *struct {
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.Unmarshal(<-ch, &resp); err != nil {
		return err
	}
	if resp.Error != nil {
		return fmt.Errorf("%s", resp.Error.Message)
	}
	if out != nil {
		return json.Unmarshal(resp.Result, out)
	}
	return nil
}

func fail(format string, args ...any) {
	fmt.Fprintf(os.Stderr, "error: "+format+"\n", args...)
	os.Exit(1)
}

func must(err error) {
	if err != nil {
		fail("%v", err)
	}
}

var stdin = bufio.NewReader(os.Stdin)

func prompt(label string) string {
	fmt.Print(label + ": ")
	line, _ := stdin.ReadString('\n')
	return strings.TrimSpace(line)
}

func main() {
	if len(os.Args) < 2 {
		fmt.Println("usage: scctl networks | login <net> [flow] | logout <net> <account> | rooms | msgs <room> [n] | send <room> <text> | react <room> <event> <emoji> | read <room> | watch")
		os.Exit(2)
	}
	c := dial()
	args := os.Args[2:]
	switch os.Args[1] {
	case "networks":
		var nets []struct {
			ID, Name, Error string
			Available       bool
			Flows           []struct {
				ID   string
				Name any
			}
			Accounts        []struct{ ID, Name, State string }
		}
		must(c.call("networks.list", nil, &nets))
		for _, n := range nets {
			status := "available"
			if !n.Available {
				status = "UNAVAILABLE: " + n.Error
			}
			fmt.Printf("%-10s %s\n", n.ID, status)
			for _, f := range n.Flows {
				fmt.Printf("    flow    %-12s %s\n", f.ID, instructionText(f.Name))
			}
			for _, a := range n.Accounts {
				fmt.Printf("    account %-12s %s (%s)\n", a.ID, a.Name, a.State)
			}
		}
	case "login":
		if len(args) < 1 {
			fail("usage: scctl login <network> [flow]")
		}
		flow := ""
		if len(args) > 1 {
			flow = args[1]
		}
		login(c, args[0], flow)
	case "logout":
		if len(args) < 2 {
			fail("usage: scctl logout <network> <account>")
		}
		must(c.call("logout", map[string]any{"network": args[0], "account_id": args[1]}, nil))
		fmt.Println("Logged out")
	case "rooms":
		var rooms []map[string]any
		must(c.call("rooms.list", nil, &rooms))
		for _, r := range rooms {
			preview := ""
			if p, ok := r["preview"].(map[string]any); ok {
				preview = fmt.Sprintf("%v: %v", p["sender_name"], p["text"])
			}
			unread := ""
			if n, _ := r["unread"].(float64); n > 0 {
				unread = fmt.Sprintf(" [%d]", int(n))
			}
			fmt.Printf("%-9v %-28.28v%s  %.60s\n    %v\n", r["network"], r["name"], unread, preview, r["id"])
		}
	case "msgs":
		if len(args) < 1 {
			fail("usage: scctl msgs <room> [limit]")
		}
		limit := 30
		if len(args) > 1 {
			limit, _ = strconv.Atoi(args[1])
		}
		var msgs []map[string]any
		must(c.call("messages.list", map[string]any{"room_id": args[0], "limit": limit}, &msgs))
		for _, m := range msgs {
			printMessage(m)
		}
	case "send":
		if len(args) < 2 {
			fail("usage: scctl send <room> <text>")
		}
		var evtID string
		must(c.call("message.send", map[string]any{"room_id": args[0], "text": strings.Join(args[1:], " ")}, &evtID))
		fmt.Println("Sent", evtID)
		// Wait briefly for the bridge to confirm delivery.
		deadline := time.After(15 * time.Second)
		for {
			select {
			case raw := <-c.events:
				var ev struct {
					Params struct {
						Type     string           `json:"type"`
						Messages []map[string]any `json:"messages"`
					} `json:"params"`
				}
				_ = json.Unmarshal(raw, &ev)
				for _, m := range ev.Params.Messages {
					if m["id"] == evtID && m["status"] != "pending" {
						fmt.Printf("Status: %v %v\n", m["status"], m["error"])
						return
					}
				}
			case <-deadline:
				fmt.Println("Status: still pending after 15s")
				return
			}
		}
	case "react":
		if len(args) < 3 {
			fail("usage: scctl react <room> <event> <emoji>")
		}
		must(c.call("message.react", map[string]any{"room_id": args[0], "event_id": args[1], "key": args[2]}, nil))
		fmt.Println("Reacted")
	case "read":
		if len(args) < 1 {
			fail("usage: scctl read <room>")
		}
		must(c.call("room.mark_read", map[string]any{"room_id": args[0]}, nil))
		fmt.Println("Marked as read")
	case "watch":
		for raw := range c.events {
			var ev struct {
				Params map[string]any `json:"params"`
			}
			_ = json.Unmarshal(raw, &ev)
			switch ev.Params["type"] {
			case "messages":
				for _, m := range ev.Params["messages"].([]any) {
					printMessage(m.(map[string]any))
				}
			case "rooms":
				for _, r := range ev.Params["rooms"].([]any) {
					room := r.(map[string]any)
					fmt.Printf("~ room %v (%v) unread=%v\n", room["name"], room["network"], room["unread"])
				}
			default:
				data, _ := json.Marshal(ev.Params)
				fmt.Println("~", string(data))
			}
		}
	default:
		fail("unknown command %s", os.Args[1])
	}
}

func printMessage(m map[string]any) {
	ts := time.UnixMilli(int64(m["ts"].(float64))).Format("Jan 02 15:04")
	body, _ := m["body"].(string)
	if media, ok := m["media"].(map[string]any); ok {
		body = fmt.Sprintf("[%v %v] %s", m["msgtype"], media["path"], body)
	}
	if m["deleted"] == true {
		body = "(deleted)"
	}
	extra := ""
	if m["edited"] == true {
		extra += " (edited)"
	}
	if rs, ok := m["reactions"].([]any); ok && len(rs) > 0 {
		var parts []string
		for _, r := range rs {
			rr := r.(map[string]any)
			parts = append(parts, fmt.Sprintf("%v×%v", rr["key"], rr["count"]))
		}
		sort.Strings(parts)
		extra += " {" + strings.Join(parts, " ") + "}"
	}
	if m["status"] != "sent" {
		extra += fmt.Sprintf(" <%v %v>", m["status"], m["error"])
	}
	fmt.Printf("%s %-16.16v %s%s\n    %v\n", ts, m["sender_name"], body, extra, m["id"])
}

type loginStep struct {
	Type         string `json:"type"`
	StepID       string `json:"step_id"`
	Instructions any    `json:"instructions"`
	UserInput    *struct {
		Fields []struct {
			Type        string `json:"type"`
			ID          string `json:"id"`
			Name        any    `json:"name"`
			Description any    `json:"description"`
		} `json:"fields"`
	} `json:"user_input"`
	DisplayAndWait *struct {
		Type string `json:"type"`
		Data string `json:"data"`
	} `json:"display_and_wait"`
	Cookies *struct {
		URL    string `json:"url"`
		Fields []struct {
			ID string `json:"id"`
		} `json:"fields"`
	} `json:"cookies"`
	Complete *struct {
		UserLoginID string `json:"user_login_id"`
	} `json:"complete"`
}

func instructionText(v any) string {
	switch t := v.(type) {
	case string:
		return t
	case map[string]any:
		if s, ok := t["text"].(string); ok {
			return s
		}
		if s, ok := t["body"].(string); ok {
			return s
		}
	}
	data, _ := json.Marshal(v)
	return string(data)
}

func login(c *rpcClient, network, flow string) {
	var res struct {
		ProcessID string     `json:"process_id"`
		Step      *loginStep `json:"step"`
	}
	must(c.call("login.start", map[string]any{"network": network, "flow_id": flow}, &res))
	for {
		step := res.Step
		if text := instructionText(step.Instructions); text != "" && text != "null" {
			fmt.Println(text)
		}
		switch step.Type {
		case "complete":
			fmt.Println("Logged in:", step.Complete.UserLoginID)
			return
		case "user_input":
			fields := map[string]string{}
			for _, f := range step.UserInput.Fields {
				label := instructionText(f.Name)
				if d := instructionText(f.Description); d != "" && d != "null" {
					label += " (" + d + ")"
				}
				fields[f.ID] = prompt(label)
			}
			must(c.call("login.submit", map[string]any{"process_id": res.ProcessID, "fields": fields}, &res))
		case "cookies":
			fmt.Println("Sign in at", step.Cookies.URL, "and paste these cookies:")
			fields := map[string]string{}
			for _, f := range step.Cookies.Fields {
				fields[f.ID] = prompt(f.ID)
			}
			must(c.call("login.submit", map[string]any{"process_id": res.ProcessID, "fields": fields}, &res))
		case "display_and_wait":
			d := step.DisplayAndWait
			switch d.Type {
			case "qr":
				if qr, err := qrcode.New(d.Data, qrcode.Low); err == nil {
					fmt.Println(qr.ToSmallString(false))
				} else {
					fmt.Println("QR data:", d.Data)
				}
			default:
				fmt.Printf("%s: %s\n", d.Type, d.Data)
			}
			fmt.Println("Waiting…")
			must(c.call("login.wait", map[string]any{"process_id": res.ProcessID}, &res))
		default:
			fail("unsupported login step type %q", step.Type)
		}
	}
}
