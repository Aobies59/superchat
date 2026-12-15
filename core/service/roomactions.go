package service

import (
	"context"
	jsonv2 "encoding/json/v2"
	"time"

	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"

	"superchat/core/local"
)

// queueAccountData hands a per-chat setting to the room's bridge, the way a Matrix client's
// room account data would reach it, so the network applies it too where it can.
func (svc *Service) queueAccountData(ctx context.Context, roomID id.RoomID, evtType event.Type, parsed any) error {
	net, err := svc.networkForRoom(ctx, roomID)
	if err != nil {
		return err
	}
	evtType.Class = event.AccountDataEventType
	raw, err := jsonv2.Marshal(&event.Content{Parsed: parsed})
	if err != nil {
		return err
	}
	evt := &event.Event{
		ID:        local.NewEventID(),
		RoomID:    roomID,
		Sender:    local.Me,
		Type:      evtType,
		Timestamp: time.Now().UnixMilli(),
		Content:   event.Content{VeryRaw: raw},
	}
	if err = evt.Content.ParseRaw(evtType); err != nil {
		return err
	}
	go net.Bridge.QueueMatrixEvent(net.Bridge.BackgroundCtx, evt)
	return nil
}

// MarkUnread puts the unread mark on a chat. It stays until the chat is read.
func (svc *Service) MarkUnread(ctx context.Context, roomID id.RoomID) error {
	if err := svc.Store.SetMarkedUnread(ctx, roomID, true); err != nil {
		return err
	}
	return svc.queueAccountData(ctx, roomID, event.AccountDataMarkedUnread, &event.MarkedUnreadEventContent{Unread: true})
}

// SetArchived moves a chat to or from the archive. Superchat keeps this itself (the bridges
// can't archive on the network); a new incoming message brings the chat back to the inbox.
func (svc *Service) SetArchived(ctx context.Context, roomID id.RoomID, archived bool) error {
	return svc.Store.SetArchived(ctx, roomID, archived)
}

// SetLowPriority moves a chat to or from low priority. Low priority chats stay there until
// moved back, and are muted (on the network too, where it supports muting).
func (svc *Service) SetLowPriority(ctx context.Context, roomID id.RoomID, on bool) error {
	if err := svc.Store.SetTag(ctx, roomID, string(event.RoomTagLowPriority), on); err != nil {
		return err
	}
	var mutedUntil int64
	mute := &event.BeeperMuteEventContent{}
	if on {
		mutedUntil = local.MutedForever
		mute.MutedUntil = -1
	}
	if err := svc.Store.SetMutedUntil(ctx, roomID, mutedUntil); err != nil {
		return err
	}
	_ = svc.queueTags(ctx, roomID)
	return svc.queueAccountData(ctx, roomID, event.AccountDataBeeperMute, mute)
}

// SetPinned pins or unpins a chat. Pinned chats are listed first. Networks that support
// pinning (WhatsApp, Telegram) pin it there too.
func (svc *Service) SetPinned(ctx context.Context, roomID id.RoomID, pinned bool) error {
	if pinned {
		if err := svc.Store.PlaceNewPin(ctx, roomID); err != nil {
			return err
		}
	}
	if err := svc.Store.SetTag(ctx, roomID, string(event.RoomTagFavourite), pinned); err != nil {
		return err
	}
	return svc.queueTags(ctx, roomID)
}

// queueTags sends the chat's full tag set to its bridge.
func (svc *Service) queueTags(ctx context.Context, roomID id.RoomID) error {
	tags, _, err := svc.Store.RoomFlags(ctx, roomID)
	if err != nil {
		return err
	}
	content := &event.TagEventContent{Tags: event.Tags{}}
	for _, t := range tags {
		content.Tags[event.RoomTag(t)] = event.TagMetadata{}
	}
	return svc.queueAccountData(ctx, roomID, event.AccountDataRoomTags, content)
}
