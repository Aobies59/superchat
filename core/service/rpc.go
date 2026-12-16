package service

import (
	"bufio"
	"context"
	"encoding/json"
	jsonv2 "encoding/json/v2"
	"errors"
	"fmt"
	"net"
	"os"
	"sync"

	"maunium.net/go/mautrix/id"

	"superchat/core/local"
)

// The app talks to the core with newline-delimited JSON over a Unix socket:
//
//	→ {"id": 1, "method": "rooms.list", "params": {}}
//	← {"id": 1, "result": [...]}            or {"id": 1, "error": {"message": "..."}}
//	← {"method": "event", "params": {...}}  (pushed notifications, no id)
type request struct {
	ID     int64           `json:"id"`
	Method string          `json:"method"`
	Params json.RawMessage `json:"params"`
}

type response struct {
	ID     int64      `json:"id"`
	Result any        `json:"result"`
	Error  *respError `json:"error,omitempty"`
}

type respError struct {
	Message string `json:"message"`
}

type notification struct {
	Method string `json:"method"`
	Params any    `json:"params"`
}

type handler func(ctx context.Context, params json.RawMessage) (any, error)

type client struct {
	conn      net.Conn
	writeLock sync.Mutex
}

func (c *client) send(v any) error {
	// JSON v2 so that bridgev2 types (login steps etc.) serialize with their own rules.
	data, err := jsonv2.Marshal(v)
	if err != nil {
		return err
	}
	c.writeLock.Lock()
	defer c.writeLock.Unlock()
	_, err = c.conn.Write(append(data, '\n'))
	return err
}

type Server struct {
	svc      *Service
	handlers map[string]handler

	clientsLock sync.Mutex
	clients     map[*client]struct{}
}

func NewServer(svc *Service) *Server {
	s := &Server{svc: svc, clients: make(map[*client]struct{})}
	s.handlers = map[string]handler{
		"networks.list": func(ctx context.Context, _ json.RawMessage) (any, error) {
			return svc.ListNetworks(ctx), nil
		},
		"network.configure": withParams(func(ctx context.Context, p struct {
			Network string            `json:"network"`
			Values  map[string]string `json:"values"`
		}) (any, error) {
			if err := svc.Configure(ctx, p.Network, p.Values); err != nil {
				return nil, err
			}
			return svc.ListNetworks(ctx), nil
		}),
		"login.start": withParams(func(ctx context.Context, p struct {
			Network string `json:"network"`
			FlowID  string `json:"flow_id"`
		}) (any, error) {
			return svc.LoginStart(ctx, p.Network, p.FlowID)
		}),
		"login.submit": withParams(func(ctx context.Context, p struct {
			ProcessID string            `json:"process_id"`
			Fields    map[string]string `json:"fields"`
		}) (any, error) {
			return svc.LoginSubmit(ctx, p.ProcessID, p.Fields)
		}),
		"login.wait": withParams(func(ctx context.Context, p struct {
			ProcessID string `json:"process_id"`
		}) (any, error) {
			return svc.LoginWait(ctx, p.ProcessID)
		}),
		"login.cancel": withParams(func(ctx context.Context, p struct {
			ProcessID string `json:"process_id"`
		}) (any, error) {
			svc.LoginCancel(p.ProcessID)
			return true, nil
		}),
		"logout": withParams(func(ctx context.Context, p struct {
			Network   string `json:"network"`
			AccountID string `json:"account_id"`
		}) (any, error) {
			return true, svc.Logout(ctx, p.Network, p.AccountID)
		}),
		"sync.status": func(ctx context.Context, _ json.RawMessage) (any, error) {
			return svc.SyncStatus(ctx), nil
		},
		"rooms.list": func(ctx context.Context, _ json.RawMessage) (any, error) {
			return svc.RenderRooms(ctx, nil)
		},
		"messages.list": withParams(func(ctx context.Context, p MessagesParams) (any, error) {
			return svc.Messages(ctx, p)
		}),
		"message.send": withParams(func(ctx context.Context, p SendParams) (any, error) {
			return svc.SendText(ctx, p)
		}),
		"message.send_file": withParams(func(ctx context.Context, p SendFileParams) (any, error) {
			return svc.SendFile(ctx, p)
		}),
		"room.receipts": withParams(func(ctx context.Context, p struct {
			RoomID id.RoomID `json:"room_id"`
		}) (any, error) {
			return svc.Receipts(ctx, p.RoomID)
		}),
		"room.typing": withParams(func(ctx context.Context, p struct {
			RoomID id.RoomID `json:"room_id"`
			Typing bool      `json:"typing"`
		}) (any, error) {
			return true, svc.SetTyping(ctx, p.RoomID, p.Typing)
		}),
		"message.retry": withParams(func(ctx context.Context, p struct {
			EventID id.EventID `json:"event_id"`
		}) (any, error) {
			return true, svc.RetrySend(ctx, p.EventID)
		}),
		"message.cancel": withParams(func(ctx context.Context, p struct {
			EventID id.EventID `json:"event_id"`
		}) (any, error) {
			return true, svc.Store.CancelFailed(ctx, p.EventID)
		}),
		"message.resolve_media": withParams(func(ctx context.Context, p struct {
			EventID id.EventID `json:"event_id"`
		}) (any, error) {
			return true, svc.ResolveMedia(ctx, p.EventID)
		}),
		"message.edit": withParams(func(ctx context.Context, p struct {
			RoomID  id.RoomID  `json:"room_id"`
			EventID id.EventID `json:"event_id"`
			Text    string     `json:"text"`
		}) (any, error) {
			return svc.Edit(ctx, p.RoomID, p.EventID, p.Text)
		}),
		"message.delete": withParams(func(ctx context.Context, p struct {
			RoomID  id.RoomID  `json:"room_id"`
			EventID id.EventID `json:"event_id"`
		}) (any, error) {
			return svc.Redact(ctx, p.RoomID, p.EventID)
		}),
		"message.react": withParams(func(ctx context.Context, p struct {
			RoomID  id.RoomID  `json:"room_id"`
			EventID id.EventID `json:"event_id"`
			Key     string     `json:"key"`
			Remove  bool       `json:"remove"`
		}) (any, error) {
			if p.Remove {
				return true, svc.Unreact(ctx, p.RoomID, p.EventID, p.Key)
			}
			return svc.React(ctx, p.RoomID, p.EventID, p.Key)
		}),
		"room.mark_read": withParams(func(ctx context.Context, p struct {
			RoomID id.RoomID `json:"room_id"`
		}) (any, error) {
			return true, svc.MarkRead(ctx, p.RoomID)
		}),
		"room.mark_unread": withParams(func(ctx context.Context, p struct {
			RoomID id.RoomID `json:"room_id"`
		}) (any, error) {
			return true, svc.MarkUnread(ctx, p.RoomID)
		}),
		"room.archive": withParams(func(ctx context.Context, p struct {
			RoomID   id.RoomID `json:"room_id"`
			Archived bool      `json:"archived"`
		}) (any, error) {
			return true, svc.SetArchived(ctx, p.RoomID, p.Archived)
		}),
		"room.pin": withParams(func(ctx context.Context, p struct {
			RoomID id.RoomID `json:"room_id"`
			Pinned bool      `json:"pinned"`
		}) (any, error) {
			return true, svc.SetPinned(ctx, p.RoomID, p.Pinned)
		}),
		"room.reorder_pins": withParams(func(ctx context.Context, p struct {
			RoomIDs []id.RoomID `json:"room_ids"`
		}) (any, error) {
			return true, svc.Store.ReorderPins(ctx, p.RoomIDs)
		}),
		"room.info": withParams(func(ctx context.Context, p struct {
			RoomID  id.RoomID `json:"room_id"`
			Refresh bool      `json:"refresh"`
		}) (any, error) {
			return svc.RoomInfo(ctx, p.RoomID, p.Refresh)
		}),
		"room.shared": withParams(func(ctx context.Context, p SharedParams) (any, error) {
			return svc.Shared(ctx, p)
		}),
		"room.low_priority": withParams(func(ctx context.Context, p struct {
			RoomID      id.RoomID `json:"room_id"`
			LowPriority bool      `json:"low_priority"`
		}) (any, error) {
			return true, svc.SetLowPriority(ctx, p.RoomID, p.LowPriority)
		}),
	}
	return s
}

func withParams[T any](fn func(ctx context.Context, p T) (any, error)) handler {
	return func(ctx context.Context, raw json.RawMessage) (any, error) {
		var p T
		if len(raw) > 0 && string(raw) != "null" {
			if err := json.Unmarshal(raw, &p); err != nil {
				return nil, fmt.Errorf("invalid params: %w", err)
			}
		}
		return fn(ctx, p)
	}
}

// Serve listens on the socket and pushes store changes to every client until ctx ends.
func (s *Server) Serve(ctx context.Context, socketPath string) error {
	_ = os.Remove(socketPath)
	ln, err := net.Listen("unix", socketPath)
	if err != nil {
		return err
	}
	_ = os.Chmod(socketPath, 0o600)
	go func() {
		<-ctx.Done()
		_ = ln.Close()
	}()
	go s.pushLoop(ctx)
	go s.syncLoop(ctx)
	for {
		conn, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return err
		}
		go s.handleConn(ctx, conn)
	}
}

func (s *Server) handleConn(ctx context.Context, conn net.Conn) {
	c := &client{conn: conn}
	s.clientsLock.Lock()
	s.clients[c] = struct{}{}
	s.clientsLock.Unlock()
	defer func() {
		s.clientsLock.Lock()
		delete(s.clients, c)
		s.clientsLock.Unlock()
		_ = conn.Close()
	}()
	scanner := bufio.NewScanner(conn)
	scanner.Buffer(make([]byte, 64*1024), 16*1024*1024)
	for scanner.Scan() {
		var req request
		if err := json.Unmarshal(scanner.Bytes(), &req); err != nil {
			_ = c.send(response{Error: &respError{Message: "invalid request: " + err.Error()}})
			continue
		}
		go s.handleRequest(ctx, c, req)
	}
}

func (s *Server) handleRequest(ctx context.Context, c *client, req request) {
	resp := response{ID: req.ID}
	h, ok := s.handlers[req.Method]
	if !ok {
		resp.Error = &respError{Message: "unknown method " + req.Method}
	} else {
		result, err := h(ctx, req.Params)
		if err != nil {
			resp.Error = &respError{Message: err.Error()}
		} else {
			resp.Result = result
			if resp.Result == nil {
				resp.Result = []any{}
			}
		}
	}
	if err := c.send(resp); err != nil {
		s.svc.Log.Debug().Err(err).Msg("Failed to send response")
	}
}

func (s *Server) broadcast(params any) {
	s.clientsLock.Lock()
	defer s.clientsLock.Unlock()
	for c := range s.clients {
		_ = c.send(notification{Method: "event", Params: params})
	}
}

// pushLoop renders store changes once and sends them to all connected clients.
func (s *Server) pushLoop(ctx context.Context) {
	sub := s.svc.Store.Hub.Subscribe()
	defer s.svc.Store.Hub.Unsubscribe(sub)
	for {
		select {
		case <-ctx.Done():
			return
		case n := <-sub:
			if err := s.push(ctx, n); err != nil {
				s.svc.Log.Err(err).Str("type", n.Type).Msg("Failed to push notification")
			}
		}
	}
}

func (s *Server) push(ctx context.Context, n local.Notification) error {
	switch n.Type {
	case "rooms":
		rooms, err := s.svc.RenderRooms(ctx, n.RoomIDs)
		if err != nil {
			return err
		}
		if len(rooms) > 0 {
			s.broadcast(map[string]any{"type": "rooms", "rooms": rooms})
		}
	case "messages":
		msgs, err := s.svc.MessagesByID(ctx, n.EventIDs)
		if err != nil {
			return err
		}
		if len(msgs) > 0 {
			s.broadcast(map[string]any{"type": "messages", "room_id": n.RoomID, "messages": msgs})
		}
	case "timeline_reset":
		s.broadcast(map[string]any{"type": "timeline_reset", "room_id": n.RoomID})
	case "typing":
		data, _ := n.Data.(map[string]any)
		if data == nil {
			return nil
		}
		// Add the name for "<name> is typing".
		if userID, ok := data["user_id"].(id.UserID); ok {
			data["name"], _ = s.svc.newNameCache().get(ctx, n.RoomID, userID)
		}
		s.broadcast(map[string]any{"type": "typing", "room_id": n.RoomID, "typing": data})
	case "receipts":
		receipts, err := s.svc.Receipts(ctx, n.RoomID)
		if err != nil {
			return err
		}
		s.broadcast(map[string]any{"type": "receipts", "room_id": n.RoomID, "receipts": receipts})
	case "networks":
		s.broadcast(map[string]any{"type": "networks", "networks": s.svc.ListNetworks(ctx)})
	case "bridge_state":
		s.broadcast(map[string]any{"type": "bridge_state", "data": n.Data})
		// Account states are part of the network list, so refresh it too.
		s.broadcast(map[string]any{"type": "networks", "networks": s.svc.ListNetworks(ctx)})
	default:
		return errors.New("unknown notification type")
	}
	return nil
}
