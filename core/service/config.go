package service

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"text/template"

	"gopkg.in/yaml.v3"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/bridgeconfig"
	"maunium.net/go/mautrix/bridgev2/matrix/mxmain"
)

// UserConfig is the optional config.yaml in the data folder. It holds per-network overrides,
// for example Telegram's API ID and hash:
//
//	networks:
//	  telegram:
//	    api_id: 12345
//	    api_hash: 0123456789abcdef
type UserConfig struct {
	Networks map[string]yaml.Node `yaml:"networks"`
}

func loadUserConfig(dataDir string) (*UserConfig, error) {
	cfg := &UserConfig{}
	data, err := os.ReadFile(filepath.Join(dataDir, "config.yaml"))
	if os.IsNotExist(err) {
		return cfg, nil
	} else if err != nil {
		return nil, err
	}
	if err = yaml.Unmarshal(data, cfg); err != nil {
		return nil, fmt.Errorf("config.yaml: %w", err)
	}
	return cfg, nil
}

// networkDefaults are Superchat's own settings for each network, applied over the bridge's
// example config and under the user's config.yaml.
var networkDefaults = map[string]string{
	// Contact names without the bridge's " (WA)" suffix; the network badge already says it.
	"whatsapp": `displayname_template: '{{or .BusinessName .PushName .Phone .RedactedPhone "Unknown user"}}'`,
}

// loadNetworkConfig fills the connector's config from its own example config, then applies overrides.
func loadNetworkConfig(netID string, conn bridgev2.NetworkConnector, override *yaml.Node) error {
	example, data, _ := conn.GetConfig()
	if data == nil {
		return nil
	}
	if err := yaml.Unmarshal([]byte(example), data); err != nil {
		return fmt.Errorf("failed to parse example network config: %w", err)
	}
	if def, ok := networkDefaults[netID]; ok {
		if err := yaml.Unmarshal([]byte(def), data); err != nil {
			return fmt.Errorf("failed to apply default network config: %w", err)
		}
	}
	if override != nil && override.Kind != 0 {
		if err := override.Decode(data); err != nil {
			return fmt.Errorf("failed to apply network config: %w", err)
		}
	}
	return nil
}

// bridgeConfig builds the bridge section of a normal mautrix config, tuned for one local user.
func bridgeConfig(name bridgev2.BridgeName) (*bridgeconfig.BridgeConfig, error) {
	tpl, err := template.New("config").Delims("$<<", ">>").Parse(mxmain.MatrixExampleConfigBase)
	if err != nil {
		return nil, err
	}
	var buf strings.Builder
	if err = tpl.Execute(&buf, name); err != nil {
		return nil, err
	}
	var cfg bridgeconfig.Config
	if err = yaml.Unmarshal([]byte(buf.String()), &cfg); err != nil {
		return nil, fmt.Errorf("failed to parse base config: %w", err)
	}
	b := &cfg.Bridge
	b.Backfill = cfg.Backfill
	b.PersonalFilteringSpaces = false
	b.PrivateChatPortalMeta = true
	b.BridgeStatusNotices = "none"
	b.BridgeNotices = false
	// Keep pins, archives, mutes and read state in sync with the phone all the time,
	// not just when a chat is first created.
	b.TagOnlyOnCreate = false
	b.MuteOnlyOnCreate = false
	b.BridgeMute = true
	b.OnlyBridgeTags = nil
	b.Relay.Enabled = false
	// Keep contacts' phone numbers for the contact panel; everything stays on this Mac.
	b.PhoneNumbersInProfile = true
	b.Permissions = bridgeconfig.PermissionConfig{}
	if err = yaml.Unmarshal([]byte(`{"superchat.local": "admin"}`), &b.Permissions); err != nil {
		return nil, err
	}
	b.Backfill.Enabled = true
	b.Backfill.MaxInitialMessages = 50
	b.Backfill.MaxCatchupMessages = 500
	b.Backfill.Queue.Enabled = true
	b.Backfill.Queue.BatchSize = 100
	b.Backfill.Queue.BatchDelay = 5
	b.Backfill.Queue.MaxBatches = 5
	// Logging out removes the account's chats from Superchat.
	b.CleanupOnLogout.Enabled = true
	b.CleanupOnLogout.Manual.Private = bridgeconfig.CleanupActionDelete
	b.CleanupOnLogout.Manual.Relayed = bridgeconfig.CleanupActionDelete
	b.CleanupOnLogout.Manual.SharedNoUsers = bridgeconfig.CleanupActionDelete
	b.CleanupOnLogout.Manual.SharedHasUsers = bridgeconfig.CleanupActionDelete
	return b, nil
}
