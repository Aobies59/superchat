package service

import (
	"context"
	"reflect"
	"time"

	"maunium.net/go/mautrix/bridgev2/status"

	"superchat/core/local"
)

// SyncStatus summarises what the networks are doing, for the app's progress bar.
// Progress comes from each bridge's history-sync queue: one task per chat, done when the
// network has no older history or the queue has fetched as much as it's allowed to.
type SyncStatus struct {
	Syncing  bool              `json:"syncing"`
	Total    int               `json:"total"` // chats with a history task
	Done     int               `json:"done"`  // chats whose history sync finished
	Networks []NetworkSyncInfo `json:"networks"`
}

type NetworkSyncInfo struct {
	Network    string `json:"network"`
	Name       string `json:"name"`
	Connecting bool   `json:"connecting"`
	Total      int    `json:"total"`
	Done       int    `json:"done"`
	// Waiting counts chats whose history fetch failed and that the bridge will retry later
	// (an hour later for most bridges). They count as done so the bar doesn't look stuck.
	Waiting int `json:"waiting"`
}

// retryPause is how far in the future a chat's next history fetch must be scheduled for it
// to count as waiting for a retry rather than in progress (normal batches are seconds apart).
const retryPause = time.Minute

func (svc *Service) SyncStatus(ctx context.Context) *SyncStatus {
	out := &SyncStatus{Networks: []NetworkSyncInfo{}}
	for _, net := range svc.Networks {
		if !net.started || net.Bridge == nil {
			continue
		}
		user, _ := net.Bridge.GetExistingUserByMXID(ctx, local.Me)
		if user == nil || len(user.GetUserLogins()) == 0 {
			continue
		}
		info := NetworkSyncInfo{Network: net.ID, Name: net.Name.DisplayName}
		for _, ul := range user.GetUserLogins() {
			switch ul.BridgeState.GetPrev().StateEvent {
			case "", status.StateStarting, status.StateConnecting, status.StateBackfilling:
				info.Connecting = true
			}
		}
		// next_dispatch_min_ts is in nanoseconds.
		retryAfter := time.Now().Add(retryPause).UnixNano()
		_ = net.Bridge.DB.QueryRow(ctx, `
			SELECT COUNT(*),
				COALESCE(SUM(CASE WHEN is_done OR queue_done THEN 1 ELSE 0 END), 0),
				COALESCE(SUM(CASE WHEN NOT (is_done OR queue_done) AND next_dispatch_min_ts > $2 THEN 1 ELSE 0 END), 0)
			FROM backfill_task WHERE bridge_id=$1`, net.Bridge.ID, retryAfter).Scan(&info.Total, &info.Done, &info.Waiting)
		info.Done += info.Waiting
		if info.Connecting || info.Done < info.Total {
			out.Syncing = true
			out.Networks = append(out.Networks, info)
		}
		out.Total += info.Total
		out.Done += info.Done
	}
	return out
}

// syncLoop pushes the sync status every second while it changes.
func (s *Server) syncLoop(ctx context.Context) {
	var last *SyncStatus
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			st := s.svc.SyncStatus(ctx)
			if last == nil || !reflect.DeepEqual(st, last) {
				s.broadcast(map[string]any{"type": "sync", "sync": st})
				last = st
			}
		}
	}
}
