package service

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"slices"
	"strings"
	"time"

	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/id"

	"superchat/core/local"
)

// RoomInfo is what the contact panel shows for a chat: the other person in a 1:1 chat,
// or the group and its members.
type RoomInfo struct {
	RoomID  id.RoomID `json:"room_id"`
	Network string    `json:"network"`
	Account string    `json:"account"` // which of the user's accounts the chat belongs to
	Name    string    `json:"name"`
	Avatar  string    `json:"avatar,omitempty"`
	IsDM    bool      `json:"is_dm"`
	Topic   string    `json:"topic,omitempty"`
	// Contact is set for 1:1 chats.
	Contact *Contact  `json:"contact,omitempty"`
	Members []*Member `json:"members"`
}

type Contact struct {
	ID     string `json:"id"` // the network's own user ID
	Name   string `json:"name"`
	Avatar string `json:"avatar,omitempty"`
	IsBot  bool   `json:"is_bot"`
	// Details are what the network tells about the person, ready to show: phone number,
	// username, time zone.
	Details []Detail `json:"details"`
}

type Detail struct {
	Kind  string `json:"kind"` // phone, username, email, timezone
	Label string `json:"label"`
	Value string `json:"value"`
}

type Member struct {
	UserID id.UserID `json:"user_id"`
	Name   string    `json:"name"`
	Avatar string    `json:"avatar,omitempty"`
	IsMe   bool      `json:"is_me"`
}

// RoomInfo returns what is known about a chat. With refresh, it first asks the network for
// the other person's current profile (1:1 chats only).
func (svc *Service) RoomInfo(ctx context.Context, roomID id.RoomID, refresh bool) (*RoomInfo, error) {
	rooms, err := svc.RenderRooms(ctx, []id.RoomID{roomID})
	if err != nil {
		return nil, err
	} else if len(rooms) == 0 {
		return nil, errUnknownRoom(roomID)
	}
	r := rooms[0]
	info := &RoomInfo{RoomID: roomID, Network: r.Network, Name: r.Name, Avatar: r.Avatar, IsDM: r.IsDM, Members: []*Member{}}
	_ = svc.Store.DB.QueryRow(ctx, `SELECT topic FROM rooms WHERE room_id=$1`, roomID).Scan(&info.Topic)

	net, netErr := svc.network(r.Network)
	var login *bridgev2.UserLogin
	if netErr == nil && r.AccountID != "" {
		login, _ = net.Bridge.GetExistingUserLoginByID(ctx, networkid.UserLoginID(r.AccountID))
	}
	if login != nil {
		info.Account = login.RemoteName
	}

	names := svc.newNameCache()
	rows, err := svc.Store.DB.Query(ctx, `SELECT user_id FROM members WHERE room_id=$1 AND membership='join'`, roomID)
	if err != nil {
		return nil, err
	}
	var userIDs []id.UserID
	for rows.Next() {
		var u string
		if rows.Scan(&u) == nil {
			userIDs = append(userIDs, id.UserID(u))
		}
	}
	rows.Close()
	for _, u := range userIDs {
		if u.Localpart() == r.Network+"bot" {
			continue // the bridge's own bot
		}
		m := &Member{UserID: u, IsMe: u == local.Me}
		m.Name, m.Avatar = names.get(ctx, roomID, u)
		info.Members = append(info.Members, m)
	}
	slices.SortFunc(info.Members, func(a, b *Member) int {
		if a.IsMe != b.IsMe {
			if a.IsMe {
				return 1
			}
			return -1
		}
		return strings.Compare(strings.ToLower(a.Name), strings.ToLower(b.Name))
	})

	if !r.IsDM || netErr != nil {
		return info, nil
	}
	ghost := svc.dmGhost(ctx, net, roomID, info.Members)
	if ghost == nil {
		return info, nil
	}
	if refresh && login != nil && login.Client != nil {
		fetchCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
		if ui, err := login.Client.GetUserInfo(fetchCtx, ghost); err == nil && ui != nil {
			ghost.UpdateInfo(fetchCtx, ui)
		} else if err != nil {
			svc.Log.Debug().Err(err).Str("network", net.ID).Msg("Failed to refresh contact info")
		}
		cancel()
		names = svc.newNameCache()
	}
	c := &Contact{ID: string(ghost.ID), IsBot: ghost.IsBot}
	c.Name, c.Avatar = names.get(ctx, roomID, net.Matrix.FormatGhostMXID(ghost.ID))
	if c.Avatar == "" {
		c.Avatar = info.Avatar
	}
	c.Details = contactDetails(net.ID, ghost)
	info.Contact = c
	return info, nil
}

// dmGhost finds the other person of a 1:1 chat.
func (svc *Service) dmGhost(ctx context.Context, net *Network, roomID id.RoomID, members []*Member) *bridgev2.Ghost {
	if portal, err := net.Bridge.GetPortalByMXID(ctx, roomID); err == nil && portal != nil && portal.OtherUserID != "" {
		if g, err := net.Bridge.GetExistingGhostByID(ctx, portal.OtherUserID); err == nil && g != nil {
			return g
		}
	}
	for _, m := range members {
		if userID, ok := net.Matrix.ParseGhostMXID(m.UserID); ok {
			if g, err := net.Bridge.GetExistingGhostByID(ctx, userID); err == nil && g != nil {
				return g
			}
		}
	}
	return nil
}

// contactDetails turns the bridge's identifiers ("tel:+1…", "instagram:name") and extra
// profile fields into labelled rows.
func contactDetails(network string, ghost *bridgev2.Ghost) []Detail {
	out := []Detail{}
	seen := map[string]bool{}
	add := func(d Detail) {
		if d.Value == "" || seen[d.Kind+d.Value] {
			return
		}
		seen[d.Kind+d.Value] = true
		out = append(out, d)
	}
	for _, ident := range ghost.Identifiers {
		scheme, value, ok := strings.Cut(ident, ":")
		if !ok {
			continue
		}
		switch scheme {
		case "tel":
			add(Detail{Kind: "phone", Label: "Phone", Value: value})
		case "mailto", "email":
			add(Detail{Kind: "email", Label: "Email", Value: value})
		case "slack-internal":
			// An internal ID, not something a person would recognise.
		default:
			add(Detail{Kind: "username", Label: "Username", Value: usernameForm(scheme, value)})
		}
	}
	// WhatsApp phone contacts have the number as their ID even when it isn't an identifier.
	if network == "whatsapp" && !hasKind(out, "phone") {
		if user, server, ok := strings.Cut(string(ghost.ID), "@"); ok && server == "s.whatsapp.net" && user != "" {
			add(Detail{Kind: "phone", Label: "Phone", Value: "+" + user})
		}
	}
	// Some bridges keep the username only in their own metadata (Signal, Instagram).
	if !hasKind(out, "username") {
		var meta struct {
			Username string `json:"username"`
		}
		if data, err := json.Marshal(ghost.Metadata); err == nil && json.Unmarshal(data, &meta) == nil && meta.Username != "" {
			add(Detail{Kind: "username", Label: "Username", Value: usernameForm(network, meta.Username)})
		}
	}
	if raw, ok := ghost.ExtraProfile["m.tz"]; ok {
		var tz string
		if json.Unmarshal(raw, &tz) == nil {
			add(Detail{Kind: "timezone", Label: "Time zone", Value: tz})
		}
	}
	return out
}

func hasKind(details []Detail, kind string) bool {
	return slices.ContainsFunc(details, func(d Detail) bool { return d.Kind == kind })
}

func usernameForm(scheme, value string) string {
	switch scheme {
	case "instagram", "telegram", "signal", "twitter":
		if !strings.HasPrefix(value, "@") {
			return "@" + value
		}
	}
	return value
}

// --- shared media, files and links ---

type SharedParams struct {
	RoomID    id.RoomID `json:"room_id"`
	Kind      string    `json:"kind"` // media, files or links
	BeforeTS  int64     `json:"before_ts,omitempty"`
	BeforeRow int64     `json:"before_row,omitempty"`
	Limit     int       `json:"limit,omitempty"`
}

type SharedLink struct {
	URL        string     `json:"url"`
	MessageID  id.EventID `json:"message_id"`
	TS         int64      `json:"ts"`
	Row        int64      `json:"row"`
	SenderName string     `json:"sender_name"`
	Text       string     `json:"text"` // the message the link was in
}

// SharedPage is one page of shared items, newest first. Next is the cursor for the next
// page, or nil at the end.
type SharedPage struct {
	Messages []*Message   `json:"messages,omitempty"`
	Links    []SharedLink `json:"links,omitempty"`
	Next     *Cursor      `json:"next,omitempty"`
}

type Cursor struct {
	TS  int64 `json:"ts"`
	Row int64 `json:"row"`
}

var errBadKind = errors.New("kind must be media, files or links")

func errUnknownRoom(roomID id.RoomID) error { return fmt.Errorf("unknown room %s", roomID) }

var linkPattern = regexp.MustCompile(`(?i)\b(?:https?://|www\.)[^\s<>"'` + "`" + `]+`)

// Shared returns a page of the photos and videos, files, or links sent in a chat.
func (svc *Service) Shared(ctx context.Context, p SharedParams) (*SharedPage, error) {
	if p.Limit <= 0 || p.Limit > 300 {
		p.Limit = 120
	}
	if p.BeforeTS == 0 {
		p.BeforeTS = 1 << 62
	}
	var filter string
	switch p.Kind {
	case "media":
		// Shared reels and posts start as previews and get their video in a later edit.
		filter = `(json_extract(content,'$.msgtype') IN ('m.image','m.video') OR content LIKE '%com.beeper.unresolved_media%')`
	case "files":
		filter = `json_extract(content,'$.msgtype') IN ('m.file','m.audio')`
	case "links":
		filter = `type='m.room.message' AND (content LIKE '%http%' OR content LIKE '%www.%')`
	default:
		return nil, errBadKind
	}
	events, err := svc.Store.QueryTimeline(ctx, p.RoomID, filter, p.BeforeTS, p.BeforeRow, p.Limit)
	if err != nil {
		return nil, err
	}
	msgs, err := svc.RenderMessages(ctx, events)
	if err != nil {
		return nil, err
	}
	page := &SharedPage{}
	if len(events) == p.Limit {
		last := events[len(events)-1]
		page.Next = &Cursor{TS: last.TS, Row: last.Row}
	}
	for _, m := range msgs {
		if m.Deleted {
			continue
		}
		switch p.Kind {
		case "media":
			if m.Media != nil && (strings.HasPrefix(m.Media.Mime, "image/") || strings.HasPrefix(m.Media.Mime, "video/") ||
				m.MsgType == "m.image" || m.MsgType == "m.video") {
				page.Messages = append(page.Messages, m)
			}
		case "files":
			if m.Media != nil {
				page.Messages = append(page.Messages, m)
			}
		case "links":
			seen := map[string]bool{}
			urls := linkPattern.FindAllString(m.Body, -1)
			if m.ExternalURL != "" {
				urls = append([]string{m.ExternalURL}, urls...)
			}
			for _, u := range urls {
				u = strings.TrimRight(u, ".,;:!?)]}")
				if !strings.Contains(strings.ToLower(u), "://") {
					u = "https://" + u
				}
				if seen[u] {
					continue
				}
				seen[u] = true
				page.Links = append(page.Links, SharedLink{URL: u, MessageID: m.ID, TS: m.TS, Row: m.Row, SenderName: m.SenderName, Text: m.Body})
			}
		}
	}
	return page, nil
}
