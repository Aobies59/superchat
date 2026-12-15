package local

import (
	"bytes"
	"context"
	jsonv2 "encoding/json/v2"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"time"

	"go.mau.fi/util/random"
	"maunium.net/go/mautrix"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"
)

// Intent is what a bridge uses to act as one user (a ghost, the bridge bot, or the local user).
type Intent struct {
	c            *Connector
	mxid         id.UserID
	doublePuppet bool
}

var (
	_ bridgev2.MatrixAPI           = (*Intent)(nil)
	_ bridgev2.MarkAsDoneMatrixAPI = (*Intent)(nil)
)

func (in *Intent) store() *Store { return in.c.Store }

func (in *Intent) GetMXID() id.UserID   { return in.mxid }
func (in *Intent) IsDoublePuppet() bool { return in.doublePuppet }

func (in *Intent) SendMessage(ctx context.Context, roomID id.RoomID, eventType event.Type, content *event.Content, extra *bridgev2.MatrixSendExtra) (*mautrix.RespSendEvent, error) {
	if extra == nil {
		extra = &bridgev2.MatrixSendExtra{}
	}
	var ts int64
	if !extra.Timestamp.IsZero() {
		ts = extra.Timestamp.UnixMilli()
	}
	evtID := randomEventID()
	eventType.Class = event.MessageEventType
	changed, err := in.store().insertEvent(ctx, evtID, roomID, in.mxid, eventType, content, ts, extra.TransactionID, "sent")
	if err != nil {
		return nil, err
	}
	in.store().Hub.MessagesChanged(roomID, changed...)
	return &mautrix.RespSendEvent{EventID: evtID}, nil
}

func (in *Intent) SendState(ctx context.Context, roomID id.RoomID, eventType event.Type, stateKey string, content *event.Content, ts time.Time) (*mautrix.RespSendEvent, error) {
	var tsMS int64
	if !ts.IsZero() {
		tsMS = ts.UnixMilli()
	}
	eventType.Class = event.StateEventType
	if err := in.store().applyState(ctx, roomID, in.mxid, eventType, stateKey, content, tsMS); err != nil {
		return nil, err
	}
	return &mautrix.RespSendEvent{EventID: randomEventID()}, nil
}

func (in *Intent) MarkRead(ctx context.Context, roomID id.RoomID, eventID id.EventID, ts time.Time) error {
	var tsMS int64
	if !ts.IsZero() {
		tsMS = ts.UnixMilli()
	}
	return in.store().setReceipt(ctx, roomID, in.mxid, eventID, tsMS)
}

func (in *Intent) MarkUnread(ctx context.Context, roomID id.RoomID, unread bool) error {
	return in.store().setRoomField(ctx, roomID, "marked_unread", unread)
}

func (in *Intent) MarkTyping(ctx context.Context, roomID id.RoomID, typingType bridgev2.TypingType, timeout time.Duration) error {
	in.store().Hub.Send(Notification{Type: "typing", RoomID: roomID, Data: map[string]any{
		"user_id": in.mxid,
		"typing":  timeout > 0,
		// How long the indicator stays without another update.
		"timeout": int(timeout.Seconds()),
	}})
	return nil
}

func (in *Intent) MarkAsDone(ctx context.Context, roomID id.RoomID) error {
	return in.store().setRoomField(ctx, roomID, "archived", 1)
}

// --- media ---

func newMXC() (id.ContentURIString, string) {
	mediaID := random.String(32)
	return id.ContentURIString("mxc://" + ServerName + "/" + mediaID), mediaID
}

func (s *Store) saveMedia(ctx context.Context, mxc id.ContentURIString, path, mime, name string) error {
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	_, err = s.DB.Exec(ctx, `INSERT INTO media (mxc, path, mime, name, size) VALUES ($1, $2, $3, $4, $5)`,
		mxc, path, mime, name, info.Size())
	return err
}

// MediaPath returns the local file for an mxc:// URI, or "" if it isn't stored.
func (s *Store) MediaPath(ctx context.Context, mxc id.ContentURIString) string {
	var path string
	_ = s.DB.QueryRow(ctx, `SELECT path FROM media WHERE mxc=$1`, mxc).Scan(&path)
	return path
}

// ImportMedia copies a local file into the media store (used when the app sends a file).
func (s *Store) ImportMedia(ctx context.Context, srcPath, mime, name string) (id.ContentURIString, error) {
	mxc, mediaID := newMXC()
	dst := filepath.Join(s.MediaDir, mediaID)
	src, err := os.Open(srcPath)
	if err != nil {
		return "", err
	}
	defer src.Close()
	out, err := os.Create(dst)
	if err != nil {
		return "", err
	}
	if _, err = io.Copy(out, src); err != nil {
		out.Close()
		return "", err
	}
	if err = out.Close(); err != nil {
		return "", err
	}
	return mxc, s.saveMedia(ctx, mxc, dst, mime, name)
}

func (in *Intent) UploadMedia(ctx context.Context, roomID id.RoomID, data []byte, fileName, mimeType string) (id.ContentURIString, *event.EncryptedFileInfo, error) {
	mxc, mediaID := newMXC()
	path := filepath.Join(in.store().MediaDir, mediaID)
	if err := os.WriteFile(path, data, 0o600); err != nil {
		return "", nil, err
	}
	return mxc, nil, in.store().saveMedia(ctx, mxc, path, mimeType, fileName)
}

func (in *Intent) UploadMediaStream(ctx context.Context, roomID id.RoomID, size int64, requireFile bool, cb bridgev2.FileStreamCallback) (id.ContentURIString, *event.EncryptedFileInfo, error) {
	mxc, mediaID := newMXC()
	path := filepath.Join(in.store().MediaDir, mediaID)
	file, err := os.Create(path)
	if err != nil {
		return "", nil, err
	}
	res, err := cb(file)
	closeErr := file.Close()
	if err != nil {
		_ = os.Remove(path)
		return "", nil, err
	} else if closeErr != nil {
		return "", nil, closeErr
	}
	if res.ReplacementFile != "" {
		if err = os.Rename(res.ReplacementFile, path); err != nil {
			return "", nil, fmt.Errorf("failed to move replacement file: %w", err)
		}
	}
	return mxc, nil, in.store().saveMedia(ctx, mxc, path, res.MimeType, res.FileName)
}

func (in *Intent) DownloadMedia(ctx context.Context, uri id.ContentURIString, file *event.EncryptedFileInfo) ([]byte, error) {
	path := in.store().MediaPath(ctx, uri)
	if path == "" {
		return nil, fmt.Errorf("media %s not found", uri)
	}
	return os.ReadFile(path)
}

func (in *Intent) DownloadMediaToFile(ctx context.Context, uri id.ContentURIString, file *event.EncryptedFileInfo, writable bool, callback func(*os.File) error) error {
	path := in.store().MediaPath(ctx, uri)
	if path == "" {
		return fmt.Errorf("media %s not found", uri)
	}
	if !writable {
		f, err := os.Open(path)
		if err != nil {
			return err
		}
		defer f.Close()
		return callback(f)
	}
	// The callback may modify the file, so give it a copy.
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp("", "superchat-media-*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	defer tmp.Close()
	if _, err = io.Copy(tmp, bytes.NewReader(data)); err != nil {
		return err
	}
	if _, err = tmp.Seek(0, io.SeekStart); err != nil {
		return err
	}
	return callback(tmp)
}

// --- profile ---

func (in *Intent) SetDisplayName(ctx context.Context, name string) error {
	err := in.store().setProfile(ctx, in.mxid, &name, nil)
	in.store().Hub.RoomChanged("") // profiles affect room list rendering (DM names)
	return err
}

func (in *Intent) SetAvatarURL(ctx context.Context, avatarURL id.ContentURIString) error {
	avatar := string(avatarURL)
	return in.store().setProfile(ctx, in.mxid, nil, &avatar)
}

func (in *Intent) SetExtraProfileMeta(ctx context.Context, data any) error { return nil }
func (in *Intent) SetProfile(ctx context.Context, data any) error          { return nil }

// --- rooms ---

func (in *Intent) CreateRoom(ctx context.Context, req *mautrix.ReqCreateRoom) (id.RoomID, error) {
	roomID := req.BeeperLocalRoomID
	if roomID == "" {
		roomID = id.RoomID("!" + random.String(24) + ":" + ServerName)
	}
	isSpace := req.CreationContent["type"] == event.RoomTypeSpace || req.CreationContent["type"] == string(event.RoomTypeSpace)
	s := in.store()
	if err := s.createRoom(ctx, roomID, in.c.Network, in.mxid, req.IsDirect, isSpace, req.Name, req.Topic); err != nil {
		return "", err
	}
	if err := s.ensureMembership(ctx, roomID, in.mxid, event.MembershipJoin); err != nil {
		return "", err
	}
	if req.PowerLevelOverride != nil {
		content := &event.Content{Parsed: req.PowerLevelOverride}
		if err := s.applyState(ctx, roomID, in.mxid, event.StatePowerLevels, "", content, 0); err != nil {
			return "", err
		}
	}
	for _, evt := range req.InitialState {
		stateKey := ""
		if evt.StateKey != nil {
			stateKey = *evt.StateKey
		}
		if err := s.applyState(ctx, roomID, in.mxid, evt.Type, stateKey, &evt.Content, 0); err != nil {
			return "", err
		}
	}
	if req.Name != "" {
		_ = s.applyState(ctx, roomID, in.mxid, event.StateRoomName, "", &event.Content{Parsed: &event.RoomNameEventContent{Name: req.Name}}, 0)
	}
	if req.Topic != "" {
		_ = s.applyState(ctx, roomID, in.mxid, event.StateTopic, "", &event.Content{Parsed: &event.TopicEventContent{Topic: req.Topic}}, 0)
	}
	// AutoJoinInvites: everyone invited at creation is joined straight away.
	for _, userID := range append(req.Invite, req.BeeperInitialMembers...) {
		if err := s.ensureMembership(ctx, roomID, userID, event.MembershipJoin); err != nil {
			return "", err
		}
	}
	s.Hub.RoomChanged(roomID)
	return roomID, nil
}

func (in *Intent) DeleteRoom(ctx context.Context, roomID id.RoomID, puppetsOnly bool) error {
	return in.store().setRoomField(ctx, roomID, "deleted", 1)
}

func (in *Intent) EnsureJoined(ctx context.Context, roomID id.RoomID, params ...bridgev2.EnsureJoinedParams) error {
	return in.store().ensureMembership(ctx, roomID, in.mxid, event.MembershipJoin)
}

func (in *Intent) EnsureInvited(ctx context.Context, roomID id.RoomID, userID id.UserID) error {
	return in.store().ensureMembership(ctx, roomID, userID, event.MembershipInvite)
}

func (in *Intent) TagRoom(ctx context.Context, roomID id.RoomID, tag event.RoomTag, isTagged bool) error {
	return in.store().setTag(ctx, roomID, string(tag), isTagged)
}

func (in *Intent) MuteRoom(ctx context.Context, roomID id.RoomID, until time.Time) error {
	var ms int64
	if !until.IsZero() && until.After(time.Now()) {
		ms = until.UnixMilli()
		if until.Year() > 9000 { // "muted forever"
			ms = MutedForever
		}
	}
	return in.store().setRoomField(ctx, roomID, "muted_until", ms)
}

func (in *Intent) GetEvent(ctx context.Context, roomID id.RoomID, eventID id.EventID) (*event.Event, error) {
	e, err := in.store().GetEvent(ctx, eventID)
	if err != nil || e == nil {
		if err == nil {
			err = mautrix.MNotFound
		}
		return nil, err
	}
	evt := &event.Event{ID: e.ID, RoomID: e.RoomID, Sender: e.Sender, Type: e.Type, Timestamp: e.TS}
	if err = jsonv2.Unmarshal(e.Content, &evt.Content); err != nil {
		return nil, err
	}
	_ = evt.Content.ParseRaw(evt.Type)
	return evt, nil
}
