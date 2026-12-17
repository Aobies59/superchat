// Package local replaces the Matrix homeserver that mautrix bridges normally talk to.
// Rooms, events, members and media are kept in a local SQLite database, and every change
// is pushed to the app through a Hub.
package local

import (
	"context"
	"database/sql"
	"encoding/json"
	jsonv2 "encoding/json/v2"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"go.mau.fi/util/dbutil"
	_ "go.mau.fi/util/dbutil/litestream" // registers the sqlite3-fk-wal driver
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"
)

const ServerName = "superchat.local"

// Me is the single local user. Every bridge sees the same user.
var Me = id.NewUserID("me", ServerName)

// columnUpgrades add columns to databases created before they existed. Each fails harmlessly
// with "duplicate column" once applied.
var columnUpgrades = []string{
	// Position of a pinned chat among the pinned ones (lower first).
	`ALTER TABLE rooms ADD COLUMN pin_order REAL NOT NULL DEFAULT 0`,
}

var schema = []string{`
CREATE TABLE IF NOT EXISTS rooms (
	room_id       TEXT PRIMARY KEY,
	network       TEXT NOT NULL,
	creator       TEXT NOT NULL DEFAULT '',
	is_space      INTEGER NOT NULL DEFAULT 0,
	is_dm         INTEGER NOT NULL DEFAULT 0,
	is_portal     INTEGER NOT NULL DEFAULT 0,
	login_id      TEXT NOT NULL DEFAULT '',
	name          TEXT NOT NULL DEFAULT '',
	topic         TEXT NOT NULL DEFAULT '',
	avatar_url    TEXT NOT NULL DEFAULT '',
	created_ts    INTEGER NOT NULL DEFAULT 0,
	last_ts       INTEGER NOT NULL DEFAULT 0,
	read_ts       INTEGER NOT NULL DEFAULT 0,
	marked_unread INTEGER NOT NULL DEFAULT 0,
	tags          TEXT NOT NULL DEFAULT '[]',
	muted_until   INTEGER NOT NULL DEFAULT 0,
	archived      INTEGER NOT NULL DEFAULT 0,
	deleted       INTEGER NOT NULL DEFAULT 0
)`, `
CREATE TABLE IF NOT EXISTS state (
	room_id   TEXT NOT NULL,
	type      TEXT NOT NULL,
	state_key TEXT NOT NULL,
	sender    TEXT NOT NULL,
	content   TEXT NOT NULL,
	ts        INTEGER NOT NULL,
	PRIMARY KEY (room_id, type, state_key)
)`, `
CREATE TABLE IF NOT EXISTS members (
	room_id     TEXT NOT NULL,
	user_id     TEXT NOT NULL,
	membership  TEXT NOT NULL,
	displayname TEXT NOT NULL DEFAULT '',
	avatar_url  TEXT NOT NULL DEFAULT '',
	PRIMARY KEY (room_id, user_id)
)`, `
CREATE TABLE IF NOT EXISTS profiles (
	user_id     TEXT PRIMARY KEY,
	displayname TEXT NOT NULL DEFAULT '',
	avatar_url  TEXT NOT NULL DEFAULT ''
)`, `
CREATE TABLE IF NOT EXISTS events (
	rowid        INTEGER PRIMARY KEY AUTOINCREMENT,
	event_id     TEXT NOT NULL UNIQUE,
	room_id      TEXT NOT NULL,
	sender       TEXT NOT NULL,
	type         TEXT NOT NULL,
	content      TEXT NOT NULL,
	ts           INTEGER NOT NULL,
	txn_id       TEXT NOT NULL DEFAULT '',
	rel_type     TEXT NOT NULL DEFAULT '',
	relates_to   TEXT NOT NULL DEFAULT '',
	status       TEXT NOT NULL DEFAULT 'sent',
	status_error TEXT NOT NULL DEFAULT '',
	redacted     INTEGER NOT NULL DEFAULT 0
)`,
	`CREATE INDEX IF NOT EXISTS events_room_ts ON events (room_id, ts)`,
	`CREATE INDEX IF NOT EXISTS events_relates ON events (relates_to)`, `
CREATE TABLE IF NOT EXISTS receipts (
	room_id  TEXT NOT NULL,
	user_id  TEXT NOT NULL,
	event_id TEXT NOT NULL,
	ts       INTEGER NOT NULL,
	PRIMARY KEY (room_id, user_id)
)`, `
CREATE TABLE IF NOT EXISTS media (
	mxc       TEXT PRIMARY KEY,
	path      TEXT NOT NULL,
	mime      TEXT NOT NULL DEFAULT '',
	name      TEXT NOT NULL DEFAULT '',
	size      INTEGER NOT NULL DEFAULT 0
)`,
}

// Store is the local "homeserver" database shared by all bridges.
type Store struct {
	DB       *dbutil.Database
	MediaDir string
	Hub      *Hub
}

func OpenStore(dataDir string) (*Store, error) {
	mediaDir := filepath.Join(dataDir, "media")
	if err := os.MkdirAll(mediaDir, 0o700); err != nil {
		return nil, err
	}
	db, err := dbutil.NewWithDialect(fmt.Sprintf("file:%s?_txlock=immediate", filepath.Join(dataDir, "superchat.db")), "sqlite3-fk-wal")
	if err != nil {
		return nil, err
	}
	db.RawDB.SetMaxOpenConns(1)
	ctx := context.Background()
	for _, q := range schema {
		if _, err = db.Exec(ctx, q); err != nil {
			return nil, fmt.Errorf("failed to create schema: %w", err)
		}
	}
	// Columns added after the first release: add them to existing databases.
	for _, q := range columnUpgrades {
		if _, err = db.Exec(ctx, q); err != nil && !strings.Contains(err.Error(), "duplicate column") {
			return nil, fmt.Errorf("failed to upgrade schema: %w", err)
		}
	}
	return &Store{DB: db, MediaDir: mediaDir, Hub: NewHub()}, nil
}

func nowMS() int64 { return time.Now().UnixMilli() }

// --- rooms ---

func (s *Store) createRoom(ctx context.Context, roomID id.RoomID, network string, creator id.UserID, isDM, isSpace bool, name, topic string) error {
	_, err := s.DB.Exec(ctx, `
		INSERT INTO rooms (room_id, network, creator, is_dm, is_space, name, topic, created_ts, last_ts)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $8)
		ON CONFLICT (room_id) DO UPDATE SET deleted=0`,
		roomID, network, creator, isDM, isSpace, name, topic, nowMS())
	return err
}

func (s *Store) roomExists(ctx context.Context, roomID id.RoomID) bool {
	var n int
	_ = s.DB.QueryRow(ctx, `SELECT COUNT(*) FROM rooms WHERE room_id=$1 AND deleted=0`, roomID).Scan(&n)
	return n > 0
}

func (s *Store) setRoomField(ctx context.Context, roomID id.RoomID, field string, value any) error {
	// field is always a constant from this package, never user input.
	_, err := s.DB.Exec(ctx, `UPDATE rooms SET `+field+`=$2 WHERE room_id=$1`, roomID, value)
	if err == nil {
		s.Hub.RoomChanged(roomID)
	}
	return err
}

func (s *Store) bumpRoom(ctx context.Context, roomID id.RoomID, ts int64) {
	_, _ = s.DB.Exec(ctx, `UPDATE rooms SET last_ts=MAX(last_ts, $2) WHERE room_id=$1`, roomID, ts)
}

func (s *Store) setTag(ctx context.Context, roomID id.RoomID, tag string, on bool) error {
	var raw string
	if err := s.DB.QueryRow(ctx, `SELECT tags FROM rooms WHERE room_id=$1`, roomID).Scan(&raw); err != nil {
		return err
	}
	var tags []string
	_ = json.Unmarshal([]byte(raw), &tags)
	out := tags[:0]
	for _, t := range tags {
		if t != tag {
			out = append(out, t)
		}
	}
	if on {
		out = append(out, tag)
	}
	data, _ := json.Marshal(out)
	return s.setRoomField(ctx, roomID, "tags", string(data))
}

// --- state ---

func (s *Store) applyState(ctx context.Context, roomID id.RoomID, sender id.UserID, evtType event.Type, stateKey string, content *event.Content, ts int64) error {
	raw, err := jsonv2.Marshal(content)
	if err != nil {
		return err
	}
	if ts == 0 {
		ts = nowMS()
	}
	_, err = s.DB.Exec(ctx, `
		INSERT INTO state (room_id, type, state_key, sender, content, ts) VALUES ($1, $2, $3, $4, $5, $6)
		ON CONFLICT (room_id, type, state_key) DO UPDATE SET sender=excluded.sender, content=excluded.content, ts=excluded.ts`,
		roomID, evtType.Type, stateKey, sender, string(raw), ts)
	if err != nil {
		return err
	}
	// Keep the parsed content around for the derived columns below.
	if content.Parsed == nil {
		_ = content.ParseRaw(evtType)
	}
	switch evtType {
	case event.StateRoomName:
		if c, ok := content.Parsed.(*event.RoomNameEventContent); ok {
			return s.setRoomField(ctx, roomID, "name", c.Name)
		}
	case event.StateTopic:
		if c, ok := content.Parsed.(*event.TopicEventContent); ok {
			return s.setRoomField(ctx, roomID, "topic", c.Topic)
		}
	case event.StateRoomAvatar:
		if c, ok := content.Parsed.(*event.RoomAvatarEventContent); ok {
			return s.setRoomField(ctx, roomID, "avatar_url", string(c.URL))
		}
	case event.StateMember:
		if c, ok := content.Parsed.(*event.MemberEventContent); ok {
			return s.setMember(ctx, roomID, id.UserID(stateKey), c.Membership, c.Displayname, string(c.AvatarURL))
		}
	case event.StateBridge, event.StateHalfShotBridge:
		// Rooms with bridge info are real chats (portals), not management rooms.
		var info event.BridgeEventContent
		if jsonv2.Unmarshal(raw, &info) == nil && info.Channel.ID != "" {
			_ = s.setRoomField(ctx, roomID, "is_portal", 1)
			if info.Channel.Receiver != "" {
				_ = s.setRoomField(ctx, roomID, "login_id", info.Channel.Receiver)
			}
		}
	}
	return nil
}

func (s *Store) getState(ctx context.Context, roomID id.RoomID, evtType event.Type, stateKey string) (*event.Event, error) {
	var sender, content string
	var ts int64
	err := s.DB.QueryRow(ctx, `SELECT sender, content, ts FROM state WHERE room_id=$1 AND type=$2 AND state_key=$3`,
		roomID, evtType.Type, stateKey).Scan(&sender, &content, &ts)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	} else if err != nil {
		return nil, err
	}
	evt := &event.Event{Type: evtType, RoomID: roomID, Sender: id.UserID(sender), StateKey: &stateKey, Timestamp: ts}
	evt.Type.Class = event.StateEventType
	if err = jsonv2.Unmarshal([]byte(content), &evt.Content); err != nil {
		return nil, err
	}
	_ = evt.Content.ParseRaw(evt.Type)
	return evt, nil
}

// --- members and profiles ---

func (s *Store) setMember(ctx context.Context, roomID id.RoomID, userID id.UserID, membership event.Membership, name, avatar string) error {
	_, err := s.DB.Exec(ctx, `
		INSERT INTO members (room_id, user_id, membership, displayname, avatar_url) VALUES ($1, $2, $3, $4, $5)
		ON CONFLICT (room_id, user_id) DO UPDATE SET membership=excluded.membership,
			displayname=CASE WHEN excluded.displayname<>'' THEN excluded.displayname ELSE members.displayname END,
			avatar_url=CASE WHEN excluded.avatar_url<>'' THEN excluded.avatar_url ELSE members.avatar_url END`,
		roomID, userID, string(membership), name, avatar)
	return err
}

func (s *Store) ensureMembership(ctx context.Context, roomID id.RoomID, userID id.UserID, membership event.Membership) error {
	if membership == event.MembershipInvite {
		// Don't downgrade a join to an invite.
		_, err := s.DB.Exec(ctx, `INSERT INTO members (room_id, user_id, membership) VALUES ($1, $2, 'invite') ON CONFLICT DO NOTHING`, roomID, userID)
		return err
	}
	return s.setMember(ctx, roomID, userID, membership, "", "")
}

func (s *Store) getMembers(ctx context.Context, roomID id.RoomID) (map[id.UserID]*event.MemberEventContent, error) {
	rows, err := s.DB.Query(ctx, `
		SELECT m.user_id, m.membership, COALESCE(NULLIF(m.displayname,''), p.displayname, ''), COALESCE(NULLIF(m.avatar_url,''), p.avatar_url, '')
		FROM members m LEFT JOIN profiles p ON p.user_id=m.user_id WHERE m.room_id=$1`, roomID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make(map[id.UserID]*event.MemberEventContent)
	for rows.Next() {
		var userID, membership, name, avatar string
		if err = rows.Scan(&userID, &membership, &name, &avatar); err != nil {
			return nil, err
		}
		out[id.UserID(userID)] = &event.MemberEventContent{Membership: event.Membership(membership), Displayname: name, AvatarURL: id.ContentURIString(avatar)}
	}
	return out, rows.Err()
}

func (s *Store) setProfile(ctx context.Context, userID id.UserID, name *string, avatar *string) error {
	_, err := s.DB.Exec(ctx, `INSERT INTO profiles (user_id) VALUES ($1) ON CONFLICT DO NOTHING`, userID)
	if err != nil {
		return err
	}
	if name != nil {
		_, err = s.DB.Exec(ctx, `UPDATE profiles SET displayname=$2 WHERE user_id=$1`, userID, *name)
	}
	if avatar != nil && err == nil {
		_, err = s.DB.Exec(ctx, `UPDATE profiles SET avatar_url=$2 WHERE user_id=$1`, userID, *avatar)
	}
	return err
}

// --- events ---

// StoredEvent is one timeline event as kept in the database.
type StoredEvent struct {
	Row         int64
	ID          id.EventID
	RoomID      id.RoomID
	Sender      id.UserID
	Type        event.Type
	Content     json.RawMessage
	TS          int64
	TxnID       string
	RelType     string
	RelatesTo   id.EventID
	Status      string
	StatusError string
	Redacted    bool
}

func relationOf(evtType event.Type, content *event.Content) (relType string, target id.EventID) {
	if evtType == event.EventRedaction {
		if c, ok := content.Parsed.(*event.RedactionEventContent); ok {
			return "redaction", c.Redacts
		}
		return "", ""
	}
	rel, ok := content.Parsed.(event.Relatable)
	if !ok || rel.OptionalGetRelatesTo() == nil {
		return "", ""
	}
	r := rel.OptionalGetRelatesTo()
	switch r.Type {
	case event.RelReplace, event.RelAnnotation:
		return string(r.Type), r.EventID
	}
	return "", ""
}

// insertEvent stores a timeline event and applies its side effects (redactions).
// It returns the IDs of the messages whose rendering changed.
func (s *Store) insertEvent(ctx context.Context, evtID id.EventID, roomID id.RoomID, sender id.UserID, evtType event.Type, content *event.Content, ts int64, txnID, status string) ([]id.EventID, error) {
	if content.Parsed == nil {
		_ = content.ParseRaw(evtType)
	}
	raw, err := jsonv2.Marshal(content)
	if err != nil {
		return nil, err
	}
	if ts == 0 {
		ts = nowMS()
	}
	relType, target := relationOf(evtType, content)
	_, err = s.DB.Exec(ctx, `
		INSERT INTO events (event_id, room_id, sender, type, content, ts, txn_id, rel_type, relates_to, status)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)
		ON CONFLICT (event_id) DO UPDATE SET content=excluded.content, status=excluded.status`,
		evtID, roomID, sender, evtType.Type, string(raw), ts, txnID, relType, target, status)
	if err != nil {
		return nil, err
	}
	changed := []id.EventID{evtID}
	switch relType {
	case "redaction":
		var targetType, targetRel, targetOf string
		_ = s.DB.QueryRow(ctx, `SELECT type, rel_type, relates_to FROM events WHERE event_id=$1`, target).Scan(&targetType, &targetRel, &targetOf)
		_, _ = s.DB.Exec(ctx, `UPDATE events SET redacted=1 WHERE event_id=$1`, target)
		if targetRel != "" {
			changed = []id.EventID{id.EventID(targetOf)}
		} else {
			changed = []id.EventID{target}
		}
	case string(event.RelReplace), string(event.RelAnnotation):
		changed = []id.EventID{target}
	default:
		if isTimelineType(evtType) {
			s.unarchiveOnNewMessage(ctx, roomID, sender, ts)
			s.bumpRoom(ctx, roomID, ts)
		}
	}
	return changed, nil
}

// unarchiveOnNewMessage brings an archived chat back to the inbox when someone else sends a
// new message in it. Old messages arriving through history sync don't count: the message has
// to be newer than everything in the chat and from the last day.
func (s *Store) unarchiveOnNewMessage(ctx context.Context, roomID id.RoomID, sender id.UserID, ts int64) {
	if sender == Me || ts < nowMS()-24*60*60*1000 {
		return
	}
	res, err := s.DB.Exec(ctx, `UPDATE rooms SET archived=0 WHERE room_id=$1 AND archived=1 AND last_ts < $2`, roomID, ts)
	if err != nil {
		return
	}
	if n, _ := res.RowsAffected(); n > 0 {
		s.Hub.RoomChanged(roomID)
	}
}

func isTimelineType(t event.Type) bool {
	return t == event.EventMessage || t == event.EventSticker || t == event.EventEncrypted
}

func (s *Store) setEventStatus(ctx context.Context, evtID id.EventID, status, errMsg string) error {
	_, err := s.DB.Exec(ctx, `UPDATE events SET status=$2, status_error=$3 WHERE event_id=$1`, evtID, status, errMsg)
	if err == nil && status == "failed" {
		// A delete the network refused: what it deleted (shown as deleted right away) comes back.
		_, err = s.DB.Exec(ctx, `UPDATE events SET redacted=0 WHERE event_id=(
			SELECT relates_to FROM events WHERE event_id=$1 AND rel_type='redaction')`, evtID)
	}
	return err
}

const eventColumns = `rowid, event_id, room_id, sender, type, content, ts, txn_id, rel_type, relates_to, status, status_error, redacted`

func scanEvent(row dbutil.Scannable) (*StoredEvent, error) {
	var e StoredEvent
	var evtType, content string
	err := row.Scan(&e.Row, &e.ID, &e.RoomID, &e.Sender, &evtType, &content, &e.TS, &e.TxnID, &e.RelType, &e.RelatesTo, &e.Status, &e.StatusError, &e.Redacted)
	if err != nil {
		return nil, err
	}
	e.Type = event.Type{Type: evtType, Class: event.MessageEventType}
	e.Content = json.RawMessage(content)
	return &e, nil
}

func (s *Store) GetEvent(ctx context.Context, evtID id.EventID) (*StoredEvent, error) {
	e, err := scanEvent(s.DB.QueryRow(ctx, `SELECT `+eventColumns+` FROM events WHERE event_id=$1`, evtID))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	return e, err
}

func (s *Store) queryEvents(ctx context.Context, query string, args ...any) ([]*StoredEvent, error) {
	rows, err := s.DB.Query(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []*StoredEvent
	for rows.Next() {
		e, err := scanEvent(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

// Timeline returns up to limit top-level messages in a room, newest first, older than beforeRow (0 = latest).
func (s *Store) Timeline(ctx context.Context, roomID id.RoomID, beforeTS int64, beforeRow int64, limit int) ([]*StoredEvent, error) {
	if beforeTS == 0 {
		beforeTS = 1 << 62
	}
	return s.queryEvents(ctx, `SELECT `+eventColumns+` FROM events
		WHERE room_id=$1 AND rel_type='' AND type IN ('m.room.message','m.sticker')
		  AND (ts < $2 OR (ts = $2 AND rowid < $3))
		ORDER BY ts DESC, rowid DESC LIMIT $4`, roomID, beforeTS, beforeRow, limit)
}

// QueryTimeline is Timeline with an extra SQL condition on the events (a constant from the
// service, never user input).
func (s *Store) QueryTimeline(ctx context.Context, roomID id.RoomID, filter string, beforeTS, beforeRow int64, limit int) ([]*StoredEvent, error) {
	return s.queryEvents(ctx, `SELECT `+eventColumns+` FROM events
		WHERE room_id=$1 AND rel_type='' AND type IN ('m.room.message','m.sticker') AND redacted=0 AND `+filter+`
		  AND (ts < $2 OR (ts = $2 AND rowid < $3))
		ORDER BY ts DESC, rowid DESC LIMIT $4`, roomID, beforeTS, beforeRow, limit)
}

// Related returns the edits and reactions that point at the given events.
func (s *Store) Related(ctx context.Context, ids []id.EventID) ([]*StoredEvent, error) {
	if len(ids) == 0 {
		return nil, nil
	}
	args := make([]any, len(ids))
	marks := make([]string, len(ids))
	for i, evtID := range ids {
		args[i] = evtID
		marks[i] = fmt.Sprintf("$%d", i+1)
	}
	return s.queryEvents(ctx, `SELECT `+eventColumns+` FROM events
		WHERE relates_to IN (`+strings.Join(marks, ",")+`) AND redacted=0
		AND (rel_type IN ('m.replace','m.annotation') OR (rel_type='redaction' AND status='failed'))
		ORDER BY ts ASC, rowid ASC`, args...)
}

// --- receipts ---

func (s *Store) setReceipt(ctx context.Context, roomID id.RoomID, userID id.UserID, evtID id.EventID, ts int64) error {
	if ts == 0 {
		if e, _ := s.GetEvent(ctx, evtID); e != nil {
			ts = e.TS
		} else {
			ts = nowMS()
		}
	}
	_, err := s.DB.Exec(ctx, `
		INSERT INTO receipts (room_id, user_id, event_id, ts) VALUES ($1, $2, $3, $4)
		ON CONFLICT (room_id, user_id) DO UPDATE SET event_id=excluded.event_id, ts=excluded.ts WHERE excluded.ts >= receipts.ts`,
		roomID, userID, evtID, ts)
	if err == nil && userID == Me {
		_, err = s.DB.Exec(ctx, `UPDATE rooms SET read_ts=MAX(read_ts, $2), marked_unread=0 WHERE room_id=$1`, roomID, ts)
		s.Hub.RoomChanged(roomID)
	} else if err == nil {
		s.Hub.Send(Notification{Type: "receipts", RoomID: roomID})
	}
	return err
}

// InsertLocalEvent stores an event the app created (as the local user).
func (s *Store) InsertLocalEvent(ctx context.Context, evt *event.Event, status string) ([]id.EventID, error) {
	return s.insertEvent(ctx, evt.ID, evt.RoomID, evt.Sender, evt.Type, &evt.Content, evt.Timestamp, "", status)
}

// SetMyReceipt marks a room as read up to an event.
func (s *Store) SetMyReceipt(ctx context.Context, roomID id.RoomID, evtID id.EventID, ts int64) error {
	return s.setReceipt(ctx, roomID, Me, evtID, ts)
}

// --- chat list state set by the app ---

// RoomFlags returns the app-controlled flags of a room.
func (s *Store) RoomFlags(ctx context.Context, roomID id.RoomID) (tags []string, markedUnread bool, err error) {
	var raw string
	err = s.DB.QueryRow(ctx, `SELECT tags, marked_unread FROM rooms WHERE room_id=$1`, roomID).Scan(&raw, &markedUnread)
	if err == nil {
		_ = json.Unmarshal([]byte(raw), &tags)
	}
	return
}

func (s *Store) SetMarkedUnread(ctx context.Context, roomID id.RoomID, unread bool) error {
	return s.setRoomField(ctx, roomID, "marked_unread", unread)
}

func (s *Store) SetArchived(ctx context.Context, roomID id.RoomID, archived bool) error {
	return s.setRoomField(ctx, roomID, "archived", archived)
}

func (s *Store) SetTag(ctx context.Context, roomID id.RoomID, tag string, on bool) error {
	return s.setTag(ctx, roomID, tag, on)
}

// MutedForever is the muted_until value for "muted with no end".
const MutedForever = 1<<62 - 1

func (s *Store) SetMutedUntil(ctx context.Context, roomID id.RoomID, ms int64) error {
	return s.setRoomField(ctx, roomID, "muted_until", ms)
}

// PlaceNewPin puts a newly pinned chat above the other pinned chats.
func (s *Store) PlaceNewPin(ctx context.Context, roomID id.RoomID) error {
	_, err := s.DB.Exec(ctx, `
		UPDATE rooms SET pin_order = (
			SELECT COALESCE(MIN(pin_order), 0) - 1 FROM rooms
			WHERE room_id <> $1 AND tags LIKE '%"m.favourite"%'
		) WHERE room_id=$1`, roomID)
	return err
}

// ReorderPins stores the order of pinned chats: the first ID goes on top.
func (s *Store) ReorderPins(ctx context.Context, roomIDs []id.RoomID) error {
	err := s.DB.DoTxn(ctx, nil, func(ctx context.Context) error {
		for i, roomID := range roomIDs {
			if _, err := s.DB.Exec(ctx, `UPDATE rooms SET pin_order=$2 WHERE room_id=$1`, roomID, i); err != nil {
				return err
			}
		}
		return nil
	})
	if err == nil {
		for _, roomID := range roomIDs {
			s.Hub.RoomChanged(roomID)
		}
	}
	return err
}

// ErrNotFailed is returned when retrying or cancelling a message that didn't fail.
var ErrNotFailed = errors.New("only messages that failed to send can be retried or cancelled")

// failedOwnEvent returns one of the local user's events that failed to send.
func (s *Store) failedOwnEvent(ctx context.Context, evtID id.EventID) (*StoredEvent, error) {
	evt, err := s.GetEvent(ctx, evtID)
	if err != nil {
		return nil, err
	} else if evt == nil || evt.Sender != Me || evt.Status != "failed" {
		return nil, ErrNotFailed
	}
	return evt, nil
}

// PrepareRetry marks a failed message as sending again and returns it, rebuilt as the event
// the bridge first received (same ID), so it can be handed to the bridge once more.
func (s *Store) PrepareRetry(ctx context.Context, evtID id.EventID) (*event.Event, error) {
	stored, err := s.failedOwnEvent(ctx, evtID)
	if err != nil {
		return nil, err
	}
	evtType := stored.Type
	evtType.Class = event.MessageEventType
	evt := &event.Event{
		ID:        stored.ID,
		RoomID:    stored.RoomID,
		Sender:    stored.Sender,
		Type:      evtType,
		Timestamp: stored.TS,
		Content:   event.Content{VeryRaw: stored.Content},
	}
	if err = evt.Content.ParseRaw(evtType); err != nil {
		return nil, err
	}
	if err = s.setEventStatus(ctx, evtID, "pending", ""); err != nil {
		return nil, err
	}
	s.Hub.MessagesChanged(stored.RoomID, evtID)
	return evt, nil
}

// CancelFailed deletes a message that failed to send. It never reached the network, so it
// only disappears here.
func (s *Store) CancelFailed(ctx context.Context, evtID id.EventID) error {
	stored, err := s.failedOwnEvent(ctx, evtID)
	if err != nil {
		return err
	}
	if _, err = s.DB.Exec(ctx, `DELETE FROM events WHERE event_id=$1`, evtID); err != nil {
		return err
	}
	// Recompute the chat's last activity without it, then have the app reload the chat.
	_, _ = s.DB.Exec(ctx, `UPDATE rooms SET last_ts=COALESCE((SELECT MAX(ts) FROM events WHERE room_id=$1
		AND type IN ('m.room.message', 'm.sticker', 'm.room.encrypted')), 0) WHERE room_id=$1`, stored.RoomID)
	s.Hub.TimelineReset(stored.RoomID)
	return nil
}
