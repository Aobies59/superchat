package service

import (
	"context"
	"encoding/json"
	"fmt"

	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/bridgev2/provisionutil"
	"maunium.net/go/mautrix/id"
)

// ResolveMedia asks the bridge to fetch media it left out when the message arrived, such as
// Instagram reels and posts shared in a chat during history sync. The bridge replaces the
// message (a preview image) with the full media through an edit, which reaches the app as an
// ordinary message update.
func (svc *Service) ResolveMedia(ctx context.Context, eventID id.EventID) error {
	evt, err := svc.Store.GetEvent(ctx, eventID)
	if err != nil {
		return err
	} else if evt == nil {
		return fmt.Errorf("message %s not found", eventID)
	}
	var content struct {
		Unresolved json.RawMessage `json:"com.beeper.unresolved_media"`
	}
	if err = json.Unmarshal(evt.Content, &content); err != nil || len(content.Unresolved) == 0 {
		return fmt.Errorf("message has no media to fetch")
	}
	net, err := svc.networkForRoom(ctx, evt.RoomID)
	if err != nil {
		return err
	}
	var loginID string
	if err = svc.Store.DB.QueryRow(ctx, `SELECT login_id FROM rooms WHERE room_id=$1`, evt.RoomID).Scan(&loginID); err != nil {
		return err
	}
	login, err := net.Bridge.GetExistingUserLoginByID(ctx, networkid.UserLoginID(loginID))
	if err != nil {
		return err
	} else if login == nil || login.Client == nil || !login.Client.IsLoggedIn() {
		return fmt.Errorf("%s account isn't connected", net.Name.DisplayName)
	}
	_, err = provisionutil.ResolveMedia(ctx, login, eventID, &provisionutil.ReqResolveMedia{UnresolvedMedia: content.Unresolved})
	return err
}
