package service

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"gopkg.in/yaml.v3"

	"superchat/core/local"
)

// NetworkSetup describes settings a network needs before anyone can log in
// (for example Telegram's per-developer API ID and hash).
type NetworkSetup struct {
	Title       string       `json:"title"`
	Description string       `json:"description"`
	URL         string       `json:"url,omitempty"`
	Fields      []SetupField `json:"fields"`
}

type SetupField struct {
	ID          string `json:"id"`
	Name        string `json:"name"`
	Description string `json:"description,omitempty"`
	Type        string `json:"type"` // "text" or "number"
	Secret      bool   `json:"secret,omitempty"`
}

var networkSetups = map[string]*NetworkSetup{
	"telegram": {
		Title:       "Telegram app credentials",
		Description: "Telegram needs an app ID for every client. Sign in at my.telegram.org, open “API development tools”, create an app (any name, platform Desktop) and copy its api_id and api_hash here.",
		URL:         "https://my.telegram.org/apps",
		Fields: []SetupField{
			{ID: "api_id", Name: "App api_id", Type: "number", Description: "A number, e.g. 1234567"},
			{ID: "api_hash", Name: "App api_hash", Type: "text", Secret: true, Description: "32 hexadecimal characters"},
		},
	},
}

// Configure saves a network's setup values to config.yaml and (re)starts the network with them.
func (svc *Service) Configure(ctx context.Context, netID string, values map[string]string) error {
	net, ok := svc.byID[netID]
	if !ok {
		return fmt.Errorf("unknown network %q", netID)
	}
	setup := networkSetups[netID]
	if setup == nil {
		return errors.New("this network has no settings")
	}
	clean := make(map[string]any, len(setup.Fields))
	for _, f := range setup.Fields {
		v := strings.TrimSpace(values[f.ID])
		if v == "" {
			return fmt.Errorf("%s is required", f.Name)
		}
		if f.Type == "number" {
			n, err := strconv.Atoi(v)
			if err != nil {
				return fmt.Errorf("%s must be a number", f.Name)
			}
			clean[f.ID] = n
		} else {
			clean[f.ID] = v
		}
	}
	if err := svc.saveNetworkConfig(netID, clean); err != nil {
		return err
	}

	svc.netLock.Lock()
	defer svc.netLock.Unlock()
	if net.started {
		net.Bridge.Stop()
		net.started = false
	}
	if net.Bridge != nil && net.Bridge.DB != nil {
		_ = net.Bridge.DB.Close()
	}
	net.Connector = net.newConnector()
	net.Bridge, net.Matrix, net.Err = nil, nil, nil
	userCfg, err := loadUserConfig(svc.DataDir)
	if err != nil {
		return err
	}
	override := userCfg.Networks[netID]
	if err = svc.initNetwork(net, &override); err != nil {
		net.Err = err
		svc.notifyNetworks()
		return err
	}
	svc.startNetwork(svc.backgroundCtx, net)
	svc.notifyNetworks()
	return net.Err
}

func (svc *Service) notifyNetworks() {
	svc.Store.Hub.Send(local.Notification{Type: "networks"})
}

// saveNetworkConfig merges values into networks.<id> in config.yaml (readable only by this user).
func (svc *Service) saveNetworkConfig(netID string, values map[string]any) error {
	path := filepath.Join(svc.DataDir, "config.yaml")
	doc := map[string]any{}
	if data, err := os.ReadFile(path); err == nil {
		if err = yaml.Unmarshal(data, &doc); err != nil {
			return fmt.Errorf("config.yaml: %w", err)
		}
	} else if !os.IsNotExist(err) {
		return err
	}
	if doc == nil {
		doc = map[string]any{}
	}
	networks, _ := doc["networks"].(map[string]any)
	if networks == nil {
		networks = map[string]any{}
	}
	section, _ := networks[netID].(map[string]any)
	if section == nil {
		section = map[string]any{}
	}
	for k, v := range values {
		section[k] = v
	}
	networks[netID] = section
	doc["networks"] = networks
	data, err := yaml.Marshal(doc)
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err = os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}
