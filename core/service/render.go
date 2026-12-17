package service

import (
	"context"
	"encoding/json"
	jsonv2 "encoding/json/v2"
	"strconv"
	"strings"
	"time"

	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"

	"superchat/core/local"
)

// Room is a chat as shown in the inbox.
type Room struct {
	ID           id.RoomID `json:"id"`
	Network      string    `json:"network"`
	AccountID    string    `json:"account_id"`
	Name         string    `json:"name"`
	Avatar       string    `json:"avatar,omitempty"` // local file path
	IsDM         bool      `json:"is_dm"`
	LastTS       int64     `json:"last_ts"`
	Preview      *Preview  `json:"preview,omitempty"`
	Unread       int       `json:"unread"`
	MarkedUnread bool      `json:"marked_unread"`
	Pinned       bool      `json:"pinned"`
	PinOrder     float64   `json:"pin_order"`
	LowPriority  bool      `json:"low_priority"`
	Archived     bool      `json:"archived"`
	Muted        bool      `json:"muted"`
	Tags         []string  `json:"tags"`
	Deleted      bool      `json:"deleted,omitempty"`
}

type Preview struct {
	SenderName string `json:"sender_name"`
	IsMine     bool   `json:"is_mine"`
	Text       string `json:"text"`
}

// Message is one message as shown in a chat, with edits, reactions and status applied.
type Message struct {
	ID           id.EventID `json:"id"`
	RoomID       id.RoomID  `json:"room_id"`
	Sender       id.UserID  `json:"sender"`
	SenderName   string     `json:"sender_name"`
	SenderAvatar string     `json:"sender_avatar,omitempty"`
	IsMine       bool       `json:"is_mine"`
	TS           int64      `json:"ts"`
	Row          int64      `json:"row"`
	MsgType      string     `json:"msgtype"`
	Body         string     `json:"body"`
	HTML         string     `json:"html,omitempty"`
	Media        *Media     `json:"media,omitempty"`
	// Unresolved is set when the network left the media out (e.g. an Instagram reel from
	// history sync shows only a preview image): "video", "image" or "media". The app asks
	// for it with message.resolve_media.
	Unresolved string `json:"unresolved,omitempty"`
	// ExternalURL links to the original post, for shared reels and posts.
	ExternalURL string     `json:"external_url,omitempty"`
	ReplyTo     id.EventID `json:"reply_to,omitempty"`
	Edited      bool       `json:"edited"`
	Deleted     bool       `json:"deleted"`
	Reactions   []Reaction `json:"reactions"`
	Status      string     `json:"status"`
	Error       string     `json:"error,omitempty"`
	// What the network lets you still do to your own message. The deadlines are in
	// milliseconds since the epoch, 0 when there is none.
	CanEdit        bool  `json:"can_edit,omitempty"`
	EditDeadline   int64 `json:"edit_deadline,omitempty"`
	CanDelete      bool  `json:"can_delete,omitempty"`
	DeleteDeadline int64 `json:"delete_deadline,omitempty"`
	// Why your last edit or delete of this message failed, if it did.
	ActionError string `json:"action_error,omitempty"`
}

type Media struct {
	Path     string `json:"path,omitempty"`
	Mime     string `json:"mime,omitempty"`
	Name     string `json:"name,omitempty"`
	Size     int    `json:"size,omitempty"`
	Width    int    `json:"width,omitempty"`
	Height   int    `json:"height,omitempty"`
	Duration int    `json:"duration,omitempty"`
	Thumb    string `json:"thumb,omitempty"`
}

type Reaction struct {
	Key   string `json:"key"`
	Count int    `json:"count"`
	Mine  bool   `json:"mine"`
}

type nameCache struct {
	svc      *Service
	names    map[id.UserID][2]string
	features map[id.RoomID]*event.RoomFeatures
}

// roomFeatures returns what the network supports in a room (nil if it hasn't said).
func (nc *nameCache) roomFeatures(ctx context.Context, roomID id.RoomID) *event.RoomFeatures {
	if f, ok := nc.features[roomID]; ok {
		return f
	}
	var raw string
	var f *event.RoomFeatures
	if nc.svc.Store.DB.QueryRow(ctx, `SELECT content FROM state WHERE room_id=$1 AND type=$2 LIMIT 1`,
		roomID, event.StateBeeperRoomFeatures.Type).Scan(&raw) == nil {
		f = &event.RoomFeatures{}
		if json.Unmarshal([]byte(raw), f) != nil {
			f = nil
		}
	}
	nc.features[roomID] = f
	return f
}

func (svc *Service) newNameCache() *nameCache {
	return &nameCache{svc: svc, names: make(map[id.UserID][2]string), features: make(map[id.RoomID]*event.RoomFeatures)}
}

// get returns a user's display name and avatar path in a room.
func (nc *nameCache) get(ctx context.Context, roomID id.RoomID, userID id.UserID) (string, string) {
	if v, ok := nc.names[userID]; ok {
		return v[0], v[1]
	}
	var name, avatar string
	_ = nc.svc.Store.DB.QueryRow(ctx, `
		SELECT COALESCE(NULLIF(m.displayname,''), p.displayname, ''), COALESCE(NULLIF(m.avatar_url,''), p.avatar_url, '')
		FROM (SELECT $2 AS user_id) u
		LEFT JOIN members m ON m.room_id=$1 AND m.user_id=u.user_id
		LEFT JOIN profiles p ON p.user_id=u.user_id`, roomID, userID).Scan(&name, &avatar)
	if userID == local.Me {
		name = "You"
	} else if name == "" {
		name = userID.Localpart()
	}
	avatarPath := nc.svc.Store.MediaPath(ctx, id.ContentURIString(avatar))
	nc.names[userID] = [2]string{name, avatarPath}
	return name, avatarPath
}

// RenderRooms returns inbox entries. With no IDs it returns every chat.
func (svc *Service) RenderRooms(ctx context.Context, roomIDs []id.RoomID) ([]*Room, error) {
	query := `SELECT room_id, network, login_id, name, avatar_url, is_dm, last_ts, read_ts, marked_unread,
		tags, muted_until, archived, deleted, pin_order FROM rooms WHERE is_portal=1 AND is_space=0`
	var args []any
	if roomIDs != nil {
		if len(roomIDs) == 0 {
			return nil, nil
		}
		marks := make([]string, len(roomIDs))
		for i, roomID := range roomIDs {
			args = append(args, roomID)
			marks[i] = "$" + strconv.Itoa(i+1)
		}
		query += ` AND room_id IN (` + strings.Join(marks, ",") + `)`
	} else {
		query += ` AND deleted=0`
	}
	rows, err := svc.Store.DB.Query(ctx, query+` ORDER BY last_ts DESC`, args...)
	if err != nil {
		return nil, err
	}
	var rooms []*Room
	var readTS []int64
	for rows.Next() {
		var r Room
		var avatar, tags string
		var read, mutedUntil int64
		if err = rows.Scan(&r.ID, &r.Network, &r.AccountID, &r.Name, &avatar, &r.IsDM, &r.LastTS, &read,
			&r.MarkedUnread, &tags, &mutedUntil, &r.Archived, &r.Deleted, &r.PinOrder); err != nil {
			rows.Close()
			return nil, err
		}
		r.Avatar = avatar // resolved below, after the rows are closed
		_ = json.Unmarshal([]byte(tags), &r.Tags)
		if r.Tags == nil {
			r.Tags = []string{}
		}
		for _, t := range r.Tags {
			switch t {
			case string(event.RoomTagFavourite):
				r.Pinned = true
			case string(event.RoomTagLowPriority):
				r.LowPriority = true
			}
		}
		// Low priority chats are always muted, even if the network reports them unmuted.
		r.Muted = mutedUntil > time.Now().UnixMilli() || r.LowPriority
		rooms = append(rooms, &r)
		readTS = append(readTS, read)
	}
	rows.Close()
	names := svc.newNameCache()
	for i, r := range rooms {
		if r.Deleted {
			continue
		}
		r.Avatar = svc.Store.MediaPath(ctx, id.ContentURIString(r.Avatar))
		_ = svc.Store.DB.QueryRow(ctx, `SELECT COUNT(*) FROM events WHERE room_id=$1 AND rel_type='' AND redacted=0
			AND type IN ('m.room.message','m.sticker') AND sender<>$2 AND ts>$3`, r.ID, local.Me, readTS[i]).Scan(&r.Unread)
		last, _ := svc.Store.Timeline(ctx, r.ID, 0, 0, 1)
		if len(last) > 0 {
			msg := svc.renderMessage(ctx, last[0], names, nil)
			r.Preview = &Preview{SenderName: msg.SenderName, IsMine: msg.IsMine, Text: previewText(msg)}
		}
		if r.Name == "" && r.IsDM {
			r.Name = svc.dmFallbackName(ctx, r.ID, names)
		}
	}
	return rooms, nil
}

func (svc *Service) dmFallbackName(ctx context.Context, roomID id.RoomID, names *nameCache) string {
	var other string
	_ = svc.Store.DB.QueryRow(ctx, `SELECT user_id FROM members WHERE room_id=$1 AND user_id<>$2 AND user_id NOT LIKE '@%bot:%' LIMIT 1`, roomID, local.Me).Scan(&other)
	if other == "" {
		return "Unknown"
	}
	name, _ := names.get(ctx, roomID, id.UserID(other))
	return name
}

func previewText(m *Message) string {
	if m.Deleted {
		return "Message deleted"
	}
	switch m.MsgType {
	case string(event.MsgImage):
		return "📷 Photo"
	case string(event.MsgVideo):
		return "🎥 Video"
	case string(event.MsgAudio):
		return "🎤 Audio"
	case string(event.MsgFile):
		return "📎 " + m.Body
	case "m.sticker":
		return "Sticker"
	case string(event.MsgLocation):
		return "📍 Location"
	}
	return m.Body
}

// RenderMessages renders the given stored events (top-level messages only) with edits and reactions applied.
func (svc *Service) RenderMessages(ctx context.Context, events []*local.StoredEvent) ([]*Message, error) {
	ids := make([]id.EventID, len(events))
	for i, e := range events {
		ids[i] = e.ID
	}
	related, err := svc.Store.Related(ctx, ids)
	if err != nil {
		return nil, err
	}
	byTarget := make(map[id.EventID][]*local.StoredEvent)
	for _, r := range related {
		byTarget[r.RelatesTo] = append(byTarget[r.RelatesTo], r)
	}
	names := svc.newNameCache()
	out := make([]*Message, len(events))
	for i, e := range events {
		out[i] = svc.renderMessage(ctx, e, names, byTarget[e.ID])
	}
	return out, nil
}

func (svc *Service) renderMessage(ctx context.Context, e *local.StoredEvent, names *nameCache, related []*local.StoredEvent) *Message {
	m := &Message{
		ID: e.ID, RoomID: e.RoomID, Sender: e.Sender, IsMine: e.Sender == local.Me,
		TS: e.TS, Row: e.Row, Status: e.Status, Error: e.StatusError, Deleted: e.Redacted,
		Reactions: []Reaction{},
	}
	m.SenderName, m.SenderAvatar = names.get(ctx, e.RoomID, e.Sender)
	if e.Redacted {
		return m
	}
	var content event.MessageEventContent
	_ = jsonv2.Unmarshal(e.Content, &content)
	// Fields the standard content type drops.
	var extra map[string]json.RawMessage
	_ = json.Unmarshal(e.Content, &extra)
	if e.Type == event.EventSticker {
		content.MsgType = "m.sticker"
	}
	if content.RelatesTo != nil && content.RelatesTo.InReplyTo != nil {
		m.ReplyTo = content.RelatesTo.InReplyTo.EventID
	}
	reactions := make(map[string]*Reaction)
	var order []string
	edits := 0
	for _, r := range related {
		switch r.RelType {
		case "redaction":
			// Only failed deletes are listed (a successful one deletes the message).
			if r.Sender == local.Me && r.Status == "failed" {
				m.ActionError = "Couldn't delete: " + r.StatusError
			}
		case string(event.RelReplace):
			if r.Sender != e.Sender {
				continue
			}
			if r.Sender == local.Me {
				if r.Status == "failed" {
					m.ActionError = "Couldn't edit: " + r.StatusError
					continue
				}
				m.ActionError = ""
				edits++
			}
			var edit event.MessageEventContent
			if jsonv2.Unmarshal(r.Content, &edit) == nil && edit.NewContent != nil {
				if edit.NewContent.URL != "" || edit.NewContent.File != nil {
					// An edit that brings media (fetched reels and posts) replaces the whole
					// message, keeping what it replied to.
					replyTo := content.RelatesTo
					content = *edit.NewContent
					content.RelatesTo = replyTo
					extra = map[string]json.RawMessage{}
					var raw struct {
						NewContent map[string]json.RawMessage `json:"m.new_content"`
					}
					if json.Unmarshal(r.Content, &raw) == nil && raw.NewContent != nil {
						extra = raw.NewContent
					}
				} else {
					content.Body, content.FormattedBody, content.Format = edit.NewContent.Body, edit.NewContent.FormattedBody, edit.NewContent.Format
				}
				var flags struct {
					DontRenderEdited bool `json:"com.beeper.dont_render_edited"`
				}
				_ = json.Unmarshal(r.Content, &flags)
				m.Edited = m.Edited || !flags.DontRenderEdited
			}
		case string(event.RelAnnotation):
			var rc event.ReactionEventContent
			if jsonv2.Unmarshal(r.Content, &rc) != nil {
				continue
			}
			key := rc.RelatesTo.Key
			if reactions[key] == nil {
				reactions[key] = &Reaction{Key: key}
				order = append(order, key)
			}
			reactions[key].Count++
			if r.Sender == local.Me {
				reactions[key].Mine = true
			}
		}
	}
	for _, key := range order {
		m.Reactions = append(m.Reactions, *reactions[key])
	}
	if m.IsMine && e.Status == "sent" {
		svc.setAllowedActions(ctx, m, e, &content, edits, names)
	}
	m.MsgType = string(content.MsgType)
	m.Body = content.Body
	if raw, ok := extra["com.beeper.unresolved_media"]; ok {
		var um struct {
			MediaType string `json:"media_type"`
		}
		_ = json.Unmarshal(raw, &um)
		m.Unresolved = um.MediaType
		if m.Unresolved == "" {
			m.Unresolved = "media"
		}
	}
	if raw, ok := extra["external_url"]; ok {
		_ = json.Unmarshal(raw, &m.ExternalURL)
	}
	if content.Format == event.FormatHTML {
		m.HTML = content.FormattedBody
	}
	if content.URL != "" || content.File != nil {
		uri := content.URL
		if content.File != nil {
			uri = content.File.URL
		}
		media := &Media{Path: svc.Store.MediaPath(ctx, uri), Name: content.FileName}
		if media.Name == "" {
			media.Name = content.Body
		}
		if content.Info != nil {
			media.Mime = content.Info.MimeType
			media.Size = content.Info.Size
			media.Width = content.Info.Width
			media.Height = content.Info.Height
			media.Duration = content.Info.Duration
			if content.Info.ThumbnailURL != "" {
				media.Thumb = svc.Store.MediaPath(ctx, content.Info.ThumbnailURL)
			}
		}
		m.Media = media
		// The body of a media message is its file name unless a separate caption is set.
		if content.FileName == "" || content.FileName == content.Body {
			m.Body = ""
		}
	}
	return m
}

// setAllowedActions fills in whether your own sent message can still be edited or deleted,
// going by what the network says it supports in that chat. Only plain text can be edited.
func (svc *Service) setAllowedActions(ctx context.Context, m *Message, e *local.StoredEvent,
	content *event.MessageEventContent, edits int, names *nameCache) {
	f := names.roomFeatures(ctx, e.RoomID)
	if f == nil {
		return
	}
	isText := content.URL == "" && content.File == nil && e.Type == event.EventMessage &&
		(content.MsgType == event.MsgText || content.MsgType == event.MsgNotice || content.MsgType == event.MsgEmote)
	if f.Edit >= event.CapLevelPartialSupport && isText && (f.EditMaxCount == 0 || edits < f.EditMaxCount) {
		m.CanEdit = true
		if age := f.EditMaxAge.Get(); age > 0 {
			m.EditDeadline = e.TS + age.Milliseconds()
		}
	}
	if f.Delete >= event.CapLevelPartialSupport {
		m.CanDelete = true
		if age := f.DeleteMaxAge.Get(); age > 0 {
			m.DeleteDeadline = e.TS + age.Milliseconds()
		}
	}
}
