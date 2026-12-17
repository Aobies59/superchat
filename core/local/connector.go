package local

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"errors"
	"strings"
	"sync"

	"github.com/rs/zerolog"
	"go.mau.fi/util/random"
	"maunium.net/go/mautrix"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/database"
	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/bridgev2/status"
	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"
)

// Connector implements bridgev2.MatrixConnector on top of the local Store.
// There is one Connector per network, all sharing the same Store.
type Connector struct {
	Network string
	Store   *Store
	Bridge  *bridgev2.Bridge
	Log     zerolog.Logger

	bot *Intent

	stateLock sync.Mutex
	states    map[networkid.UserLoginID]status.BridgeState
}

var (
	_ bridgev2.MatrixConnector                       = (*Connector)(nil)
	_ bridgev2.MatrixConnectorWithArbitraryRoomState = (*Connector)(nil)
)

var ErrNotSupported = errors.New("not supported by the local connector")

func NewConnector(network string, store *Store) *Connector {
	c := &Connector{
		Network: network,
		Store:   store,
		states:  make(map[networkid.UserLoginID]status.BridgeState),
	}
	c.bot = &Intent{c: c, mxid: id.NewUserID(network+"bot", ServerName)}
	return c
}

func (c *Connector) Init(br *bridgev2.Bridge) {
	c.Bridge = br
	c.Log = br.Log.With().Str("component", "local-matrix").Logger()
}

func (c *Connector) Start(ctx context.Context) error { return nil }
func (c *Connector) PreStop()                        {}
func (c *Connector) Stop()                           {}

func (c *Connector) GetCapabilities() *bridgev2.MatrixCapabilities {
	return &bridgev2.MatrixCapabilities{
		AutoJoinInvites:       true,
		BatchSending:          true,
		ArbitraryMemberChange: true,
		// Lets bridges keep phone numbers, usernames and other contact details on their
		// ghosts, which the contact panel shows. SetExtraProfileMeta itself has nothing to do.
		ExtraProfileMeta: true,
	}
}

func (c *Connector) ServerName() string { return ServerName }

func (c *Connector) ghostPrefix() string { return c.Network + "_" }

func (c *Connector) FormatGhostMXID(userID networkid.UserID) id.UserID {
	return id.NewUserID(c.ghostPrefix()+id.EncodeUserLocalpart(string(userID)), ServerName)
}

func (c *Connector) ParseGhostMXID(userID id.UserID) (networkid.UserID, bool) {
	localpart, server, err := userID.Parse()
	if err != nil || server != ServerName || !strings.HasPrefix(localpart, c.ghostPrefix()) {
		return "", false
	}
	decoded, err := id.DecodeUserLocalpart(strings.TrimPrefix(localpart, c.ghostPrefix()))
	if err != nil {
		return "", false
	}
	return networkid.UserID(decoded), true
}

func (c *Connector) GhostIntent(userID networkid.UserID) bridgev2.MatrixAPI {
	return &Intent{c: c, mxid: c.FormatGhostMXID(userID)}
}

// NewUserIntent returns the "double puppet" intent for the local user, so messages the user
// sent from their phone show up as theirs.
func (c *Connector) NewUserIntent(ctx context.Context, userID id.UserID, accessToken string) (bridgev2.MatrixAPI, string, error) {
	if userID != Me {
		return nil, accessToken, ErrNotSupported
	}
	return &Intent{c: c, mxid: Me, doublePuppet: true}, accessToken, nil
}

func (c *Connector) BotIntent() bridgev2.MatrixAPI { return c.bot }

// BridgeStates returns the latest known state of every login of this network.
func (c *Connector) BridgeStates() map[networkid.UserLoginID]status.BridgeState {
	c.stateLock.Lock()
	defer c.stateLock.Unlock()
	out := make(map[networkid.UserLoginID]status.BridgeState, len(c.states))
	for k, v := range c.states {
		out[k] = v
	}
	return out
}

func (c *Connector) SendBridgeStatus(ctx context.Context, state *status.BridgeState) error {
	c.stateLock.Lock()
	c.states[state.RemoteID] = *state
	c.stateLock.Unlock()
	c.Store.Hub.Send(Notification{Type: "bridge_state", Data: map[string]any{
		"network": c.Network,
		"state":   state,
	}})
	return nil
}

func (c *Connector) SendMessageStatus(ctx context.Context, ms *bridgev2.MessageStatus, info *bridgev2.MessageStatusEventInfo) {
	if info == nil || info.SourceEventID == "" {
		return
	}
	newStatus := "sent"
	errMsg := ""
	switch ms.Status {
	case event.MessageStatusSuccess:
	case event.MessageStatusPending:
		newStatus = "pending"
	default:
		newStatus = "failed"
		errMsg = ms.Message
		if errMsg == "" && ms.InternalError != nil {
			errMsg = ms.InternalError.Error()
		}
	}
	if err := c.Store.setEventStatus(ctx, info.SourceEventID, newStatus, errMsg); err != nil {
		c.Log.Err(err).Msg("Failed to save message status")
	}
	e, _ := c.Store.GetEvent(ctx, info.SourceEventID)
	if e != nil && e.RelatesTo != "" {
		// The message it acts on, or for a removed reaction, the message that was reacted to.
		target := e.RelatesTo
		if t, _ := c.Store.GetEvent(ctx, target); t != nil && t.RelatesTo != "" {
			target = t.RelatesTo
		}
		c.Store.Hub.MessagesChanged(info.RoomID, target)
	} else {
		c.Store.Hub.MessagesChanged(info.RoomID, info.SourceEventID)
	}
}

// Direct media (lazy downloads) isn't used yet: bridges upload all media when it arrives.
func (c *Connector) GenerateContentURI(ctx context.Context, mediaID networkid.MediaID) (id.ContentURIString, error) {
	return "", ErrNotSupported
}

func (c *Connector) ParseContentURI(ctx context.Context, uri id.ContentURIString) (networkid.MediaID, error) {
	return nil, ErrNotSupported
}

func (c *Connector) GetPowerLevels(ctx context.Context, roomID id.RoomID) (*event.PowerLevelsEventContent, error) {
	evt, err := c.Store.getState(ctx, roomID, event.StatePowerLevels, "")
	if err != nil {
		return nil, err
	}
	if evt != nil {
		if pl, ok := evt.Content.Parsed.(*event.PowerLevelsEventContent); ok {
			return pl, nil
		}
	}
	return &event.PowerLevelsEventContent{}, nil
}

func (c *Connector) GetStateEvent(ctx context.Context, roomID id.RoomID, eventType event.Type, stateKey string) (*event.Event, error) {
	return c.Store.getState(ctx, roomID, eventType, stateKey)
}

func (c *Connector) GetMembers(ctx context.Context, roomID id.RoomID) (map[id.UserID]*event.MemberEventContent, error) {
	return c.Store.getMembers(ctx, roomID)
}

func (c *Connector) GetMemberInfo(ctx context.Context, roomID id.RoomID, userID id.UserID) (*event.MemberEventContent, error) {
	members, err := c.Store.getMembers(ctx, roomID)
	if err != nil {
		return nil, err
	}
	return members[userID], nil
}

// BatchSend inserts history (backfill) with the original timestamps.
func (c *Connector) BatchSend(ctx context.Context, roomID id.RoomID, req *mautrix.ReqBeeperBatchSend, extras []*bridgev2.MatrixSendExtra) (*mautrix.RespBeeperBatchSend, error) {
	resp := &mautrix.RespBeeperBatchSend{EventIDs: make([]id.EventID, len(req.Events))}
	var lastID id.EventID
	var lastTS int64
	for i, evt := range req.Events {
		evtID := evt.ID
		if evtID == "" {
			evtID = randomEventID()
		}
		evtType := evt.Type
		evtType.Class = event.MessageEventType
		if _, err := c.Store.insertEvent(ctx, evtID, roomID, evt.Sender, evtType, &evt.Content, evt.Timestamp, "", "sent"); err != nil {
			return nil, err
		}
		resp.EventIDs[i] = evtID
		if isTimelineType(evtType) && evt.Timestamp >= lastTS {
			lastID, lastTS = evtID, evt.Timestamp
		}
	}
	if req.MarkReadBy == Me && lastID != "" {
		_ = c.Store.setReceipt(ctx, roomID, Me, lastID, lastTS)
	}
	c.Store.Hub.TimelineReset(roomID)
	return resp, nil
}

func (c *Connector) GenerateDeterministicRoomID(key networkid.PortalKey) id.RoomID {
	raw := base64.RawURLEncoding.EncodeToString([]byte(string(key.ID) + "\x00" + string(key.Receiver)))
	return id.RoomID("!" + c.Network + "_" + raw + ":" + ServerName)
}

func (c *Connector) GenerateDeterministicEventID(roomID id.RoomID, _ networkid.PortalKey, messageID networkid.MessageID, partID networkid.PartID) id.EventID {
	hash := sha256.Sum256([]byte(string(roomID) + "\x00" + string(messageID) + "\x00" + string(partID)))
	return id.EventID("$" + base64.RawURLEncoding.EncodeToString(hash[:]) + ":" + ServerName)
}

func (c *Connector) GenerateReactionEventID(roomID id.RoomID, _ *database.Message, _ networkid.UserID, _ networkid.EmojiID) id.EventID {
	return randomEventID()
}

func randomEventID() id.EventID {
	return id.EventID("$" + random.String(32) + ":" + ServerName)
}

// NewEventID returns a fresh event ID for events the app creates.
func NewEventID() id.EventID { return randomEventID() }
