package service

import (
	"context"
	jsonv2 "encoding/json/v2"
	"errors"
	"time"

	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"

	"superchat/core/local"
)

// sendAsMe stores an event from the local user (shown as pending) and hands it to the bridge.
func (svc *Service) sendAsMe(ctx context.Context, roomID id.RoomID, evtType event.Type, parsed any) (id.EventID, error) {
	net, err := svc.networkForRoom(ctx, roomID)
	if err != nil {
		return "", err
	}
	evtType.Class = event.MessageEventType
	evt := &event.Event{
		ID:        local.NewEventID(),
		RoomID:    roomID,
		Sender:    local.Me,
		Type:      evtType,
		Timestamp: time.Now().UnixMilli(),
		Content:   event.Content{Parsed: parsed},
	}
	if r, ok := parsed.(*event.RedactionEventContent); ok {
		evt.Redacts = r.Redacts
	}
	// Round-trip through JSON so the event looks exactly like one from a homeserver (Raw and Parsed both set).
	raw, err := jsonv2.Marshal(&evt.Content)
	if err != nil {
		return "", err
	}
	evt.Content = event.Content{VeryRaw: raw}
	if err = evt.Content.ParseRaw(evtType); err != nil {
		return "", err
	}
	status := "pending"
	if evtType == event.EventRedaction {
		status = "sent"
	}
	changed, err := svc.Store.InsertLocalEvent(ctx, evt, status)
	if err != nil {
		return "", err
	}
	svc.Store.Hub.MessagesChanged(roomID, changed...)
	go net.Bridge.QueueMatrixEvent(net.Bridge.BackgroundCtx, evt)
	return evt.ID, nil
}

// RetrySend hands a message that failed to send back to the bridge.
func (svc *Service) RetrySend(ctx context.Context, evtID id.EventID) error {
	stored, err := svc.Store.GetEvent(ctx, evtID)
	if err != nil {
		return err
	} else if stored == nil {
		return local.ErrNotFailed
	}
	net, err := svc.networkForRoom(ctx, stored.RoomID)
	if err != nil {
		return err
	}
	evt, err := svc.Store.PrepareRetry(ctx, evtID)
	if err != nil {
		return err
	}
	go net.Bridge.QueueMatrixEvent(net.Bridge.BackgroundCtx, evt)
	return nil
}

type SendParams struct {
	RoomID  id.RoomID  `json:"room_id"`
	Text    string     `json:"text"`
	ReplyTo id.EventID `json:"reply_to,omitempty"`
}

func (svc *Service) SendText(ctx context.Context, p SendParams) (id.EventID, error) {
	if p.Text == "" {
		return "", errors.New("empty message")
	}
	content := &event.MessageEventContent{MsgType: event.MsgText, Body: p.Text}
	if p.ReplyTo != "" {
		content.RelatesTo = (&event.RelatesTo{}).SetReplyTo(p.ReplyTo)
	}
	return svc.sendAsMe(ctx, p.RoomID, event.EventMessage, content)
}

func (svc *Service) Edit(ctx context.Context, roomID id.RoomID, target id.EventID, text string) (id.EventID, error) {
	content := &event.MessageEventContent{MsgType: event.MsgText, Body: "* " + text}
	content.SetEdit(target)
	content.NewContent = &event.MessageEventContent{MsgType: event.MsgText, Body: text}
	return svc.sendAsMe(ctx, roomID, event.EventMessage, content)
}

func (svc *Service) React(ctx context.Context, roomID id.RoomID, target id.EventID, key string) (id.EventID, error) {
	content := &event.ReactionEventContent{RelatesTo: event.RelatesTo{Type: event.RelAnnotation, EventID: target, Key: key}}
	return svc.sendAsMe(ctx, roomID, event.EventReaction, content)
}

func (svc *Service) Unreact(ctx context.Context, roomID id.RoomID, target id.EventID, key string) error {
	related, err := svc.Store.Related(ctx, []id.EventID{target})
	if err != nil {
		return err
	}
	for _, r := range related {
		if r.RelType == string(event.RelAnnotation) && r.Sender == local.Me {
			var rc event.ReactionEventContent
			if err = jsonUnmarshal(r.Content, &rc); err == nil && rc.RelatesTo.Key == key {
				_, err = svc.Redact(ctx, roomID, r.ID)
				return err
			}
		}
	}
	return errors.New("reaction not found")
}

func (svc *Service) Redact(ctx context.Context, roomID id.RoomID, target id.EventID) (id.EventID, error) {
	return svc.sendAsMe(ctx, roomID, event.EventRedaction, &event.RedactionEventContent{Redacts: target})
}

// MarkRead marks everything in a room as read, locally and on the network.
func (svc *Service) MarkRead(ctx context.Context, roomID id.RoomID) error {
	if _, markedUnread, _ := svc.Store.RoomFlags(ctx, roomID); markedUnread {
		_ = svc.Store.SetMarkedUnread(ctx, roomID, false)
		_ = svc.queueAccountData(ctx, roomID, event.AccountDataMarkedUnread, &event.MarkedUnreadEventContent{Unread: false})
	}
	last, err := svc.Store.Timeline(ctx, roomID, 0, 0, 1)
	if err != nil || len(last) == 0 {
		return err
	}
	target := last[0]
	if err = svc.Store.SetMyReceipt(ctx, roomID, target.ID, target.TS); err != nil {
		return err
	}
	net, err := svc.networkForRoom(ctx, roomID)
	if err != nil {
		return err
	}
	evt := &event.Event{
		Type:   event.EphemeralEventReceipt,
		RoomID: roomID,
		// The bridge routes receipts by this flag; without it they're treated as normal events.
		Mautrix: event.MautrixInfo{EventSource: event.SourceEphemeral},
		Content: event.Content{Parsed: &event.ReceiptEventContent{
			target.ID: {event.ReceiptTypeRead: {local.Me: {Timestamp: time.Now()}}},
		}},
	}
	go net.Bridge.QueueMatrixEvent(net.Bridge.BackgroundCtx, evt)
	return nil
}

type MessagesParams struct {
	RoomID    id.RoomID `json:"room_id"`
	BeforeTS  int64     `json:"before_ts,omitempty"`
	BeforeRow int64     `json:"before_row,omitempty"`
	Limit     int       `json:"limit,omitempty"`
}

// Messages returns a page of messages, oldest first.
func (svc *Service) Messages(ctx context.Context, p MessagesParams) ([]*Message, error) {
	if p.Limit <= 0 || p.Limit > 200 {
		p.Limit = 50
	}
	events, err := svc.Store.Timeline(ctx, p.RoomID, p.BeforeTS, p.BeforeRow, p.Limit)
	if err != nil {
		return nil, err
	}
	for i, j := 0, len(events)-1; i < j; i, j = i+1, j-1 {
		events[i], events[j] = events[j], events[i]
	}
	return svc.RenderMessages(ctx, events)
}

// MessagesByID renders specific messages (used for live updates).
func (svc *Service) MessagesByID(ctx context.Context, ids []id.EventID) ([]*Message, error) {
	var events []*local.StoredEvent
	for _, evtID := range ids {
		e, err := svc.Store.GetEvent(ctx, evtID)
		if err != nil {
			return nil, err
		}
		if e != nil && e.RelType == "" && (e.Type == event.EventMessage || e.Type == event.EventSticker) {
			events = append(events, e)
		}
	}
	return svc.RenderMessages(ctx, events)
}
