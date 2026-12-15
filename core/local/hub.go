package local

import (
	"sync"
	"time"

	"maunium.net/go/mautrix/id"
)

// Notification is a change the app should know about. Room and message changes are
// coalesced (flushed every 100 ms) so a burst of bridge events becomes one update.
type Notification struct {
	Type     string // "rooms", "messages", "timeline_reset", "typing", "receipts", "bridge_state"
	RoomIDs  []id.RoomID
	RoomID   id.RoomID
	EventIDs []id.EventID
	Data     any
}

type Hub struct {
	lock     sync.Mutex
	subs     map[chan Notification]struct{}
	rooms    map[id.RoomID]struct{}
	messages map[id.RoomID]map[id.EventID]struct{}
	resets   map[id.RoomID]struct{}
}

func NewHub() *Hub {
	h := &Hub{
		subs:     make(map[chan Notification]struct{}),
		rooms:    make(map[id.RoomID]struct{}),
		messages: make(map[id.RoomID]map[id.EventID]struct{}),
		resets:   make(map[id.RoomID]struct{}),
	}
	go h.flushLoop()
	return h
}

func (h *Hub) Subscribe() chan Notification {
	ch := make(chan Notification, 256)
	h.lock.Lock()
	h.subs[ch] = struct{}{}
	h.lock.Unlock()
	return ch
}

func (h *Hub) Unsubscribe(ch chan Notification) {
	h.lock.Lock()
	delete(h.subs, ch)
	h.lock.Unlock()
}

func (h *Hub) RoomChanged(roomID id.RoomID) {
	h.lock.Lock()
	h.rooms[roomID] = struct{}{}
	h.lock.Unlock()
}

func (h *Hub) MessagesChanged(roomID id.RoomID, evtIDs ...id.EventID) {
	h.lock.Lock()
	m, ok := h.messages[roomID]
	if !ok {
		m = make(map[id.EventID]struct{})
		h.messages[roomID] = m
	}
	for _, evtID := range evtIDs {
		m[evtID] = struct{}{}
	}
	h.rooms[roomID] = struct{}{}
	h.lock.Unlock()
}

// TimelineReset tells the app to reload a room's messages (used after history backfill).
func (h *Hub) TimelineReset(roomID id.RoomID) {
	h.lock.Lock()
	h.resets[roomID] = struct{}{}
	h.rooms[roomID] = struct{}{}
	h.lock.Unlock()
}

// Send delivers a notification right away, without coalescing.
func (h *Hub) Send(n Notification) {
	h.lock.Lock()
	defer h.lock.Unlock()
	h.sendLocked(n)
}

func (h *Hub) sendLocked(n Notification) {
	for ch := range h.subs {
		select {
		case ch <- n:
		default: // slow subscriber: drop rather than block the bridges
		}
	}
}

func (h *Hub) flushLoop() {
	for range time.Tick(100 * time.Millisecond) {
		h.lock.Lock()
		for roomID := range h.resets {
			h.sendLocked(Notification{Type: "timeline_reset", RoomID: roomID})
			delete(h.messages, roomID)
		}
		clear(h.resets)
		for roomID, evts := range h.messages {
			ids := make([]id.EventID, 0, len(evts))
			for evtID := range evts {
				ids = append(ids, evtID)
			}
			h.sendLocked(Notification{Type: "messages", RoomID: roomID, EventIDs: ids})
		}
		clear(h.messages)
		if len(h.rooms) > 0 {
			ids := make([]id.RoomID, 0, len(h.rooms))
			for roomID := range h.rooms {
				ids = append(ids, roomID)
			}
			h.sendLocked(Notification{Type: "rooms", RoomIDs: ids})
			clear(h.rooms)
		}
		h.lock.Unlock()
	}
}
