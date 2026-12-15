package service

import (
	"context"

	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"

	"superchat/core/local"
)

// Receipt is how far another member of a chat has read, for networks that report it
// (WhatsApp, Signal, Telegram, Instagram; not Discord or Slack).
type Receipt struct {
	UserID  id.UserID  `json:"user_id"`
	Name    string     `json:"name"`
	Avatar  string     `json:"avatar,omitempty"`
	EventID id.EventID `json:"event_id"`
	TS      int64      `json:"ts"`
}

// Receipts lists the other members' read positions in a chat.
func (svc *Service) Receipts(ctx context.Context, roomID id.RoomID) ([]Receipt, error) {
	rows, err := svc.Store.DB.Query(ctx,
		`SELECT user_id, event_id, ts FROM receipts WHERE room_id=$1 AND user_id<>$2 ORDER BY ts`, roomID, local.Me)
	if err != nil {
		return nil, err
	}
	out := []Receipt{}
	for rows.Next() {
		var r Receipt
		if err = rows.Scan(&r.UserID, &r.EventID, &r.TS); err != nil {
			rows.Close()
			return nil, err
		}
		out = append(out, r)
	}
	rows.Close()
	names := svc.newNameCache()
	for i := range out {
		out[i].Name, out[i].Avatar = names.get(ctx, roomID, out[i].UserID)
	}
	return out, nil
}

// SetTyping tells the network whether the user is typing in a chat. The bridge keeps
// repeating it as the network needs while typing continues, and drops it on its own if
// updates stop for a while.
func (svc *Service) SetTyping(ctx context.Context, roomID id.RoomID, typing bool) error {
	net, err := svc.networkForRoom(ctx, roomID)
	if err != nil {
		return err
	}
	userIDs := []id.UserID{}
	if typing {
		userIDs = append(userIDs, local.Me)
	}
	evt := &event.Event{
		Type:    event.EphemeralEventTyping,
		RoomID:  roomID,
		Mautrix: event.MautrixInfo{EventSource: event.SourceEphemeral},
		Content: event.Content{Parsed: &event.TypingEventContent{UserIDs: userIDs}},
	}
	go net.Bridge.QueueMatrixEvent(net.Bridge.BackgroundCtx, evt)
	return nil
}
