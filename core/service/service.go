// Package service runs all the bridges on top of the local store and serves the app's API.
package service

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync"

	"github.com/rs/zerolog"
	"go.mau.fi/util/dbutil"
	"go.mau.fi/util/random"
	"gopkg.in/yaml.v3"
	"maunium.net/go/mautrix/bridgev2"
	"maunium.net/go/mautrix/bridgev2/commands"
	"maunium.net/go/mautrix/bridgev2/networkid"
	"maunium.net/go/mautrix/id"

	"superchat/core/local"
)

// NetworkDef is one chat network the core can run.
type NetworkDef struct {
	ID  string
	New func() bridgev2.NetworkConnector
}

// Network is a running (or failed) bridge for one chat network.
type Network struct {
	ID        string
	Name      bridgev2.BridgeName
	Connector bridgev2.NetworkConnector
	Matrix    *local.Connector
	Bridge    *bridgev2.Bridge
	Err       error // set when the network couldn't start (e.g. missing config)

	newConnector func() bridgev2.NetworkConnector
	started      bool
}

type Service struct {
	DataDir  string
	Log      zerolog.Logger
	Store    *local.Store
	Networks []*Network
	byID     map[string]*Network

	loginLock sync.Mutex
	logins    map[string]*loginProcess

	netLock       sync.Mutex // held while a network is being reconfigured
	backgroundCtx context.Context
}

type loginProcess struct {
	network *Network
	process bridgev2.LoginProcess
	step    *bridgev2.LoginStep
}

func New(dataDir string, log zerolog.Logger, defs []NetworkDef) (*Service, error) {
	if err := os.MkdirAll(filepath.Join(dataDir, "bridges"), 0o700); err != nil {
		return nil, err
	}
	store, err := local.OpenStore(dataDir)
	if err != nil {
		return nil, fmt.Errorf("failed to open store: %w", err)
	}
	userCfg, err := loadUserConfig(dataDir)
	if err != nil {
		return nil, err
	}
	svc := &Service{
		DataDir: dataDir,
		Log:     log,
		Store:   store,
		byID:    make(map[string]*Network),
		logins:  make(map[string]*loginProcess),
	}
	for _, def := range defs {
		net := &Network{ID: def.ID, Connector: def.New(), newConnector: def.New}
		net.Name = net.Connector.GetName()
		svc.Networks = append(svc.Networks, net)
		svc.byID[def.ID] = net
		override := userCfg.Networks[def.ID]
		if err := svc.initNetwork(net, &override); err != nil {
			net.Err = err
			log.Warn().Err(err).Str("network", def.ID).Msg("Network unavailable")
		}
	}
	return svc, nil
}

func (svc *Service) initNetwork(net *Network, override *yaml.Node) error {
	if err := loadNetworkConfig(net.ID, net.Connector, override); err != nil {
		return err
	}
	if v, ok := net.Connector.(bridgev2.ConfigValidatingNetwork); ok {
		if err := v.ValidateConfig(); err != nil {
			return err
		}
	}
	cfg, err := bridgeConfig(net.Name)
	if err != nil {
		return err
	}
	dbPath := filepath.Join(svc.DataDir, "bridges", net.ID+".db")
	db, err := dbutil.NewWithDialect(fmt.Sprintf("file:%s?_txlock=immediate", dbPath), "sqlite3-fk-wal")
	if err != nil {
		return err
	}
	db.Owner = "megabridge/" + net.ID
	log := svc.Log.With().Str("network", net.ID).Logger()
	db.Log = dbutil.ZeroLogger(log.With().Str("db_section", "main").Logger())
	net.Matrix = local.NewConnector(net.ID, svc.Store)
	net.Bridge = bridgev2.NewBridge(networkid.BridgeID(net.ID), db, log, cfg, net.Matrix, net.Connector, commands.NewProcessor)
	return nil
}

// Start starts every available network. Networks start in parallel; one failing doesn't stop the others.
func (svc *Service) Start(ctx context.Context) {
	svc.backgroundCtx = ctx
	var wg sync.WaitGroup
	for _, net := range svc.Networks {
		if net.Bridge == nil {
			continue
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			svc.startNetwork(ctx, net)
		}()
	}
	wg.Wait()
}

func (svc *Service) startNetwork(ctx context.Context, net *Network) {
	if err := net.Bridge.Start(ctx); err != nil {
		net.Err = err
		svc.Log.Err(err).Str("network", net.ID).Msg("Failed to start network")
		return
	}
	net.started = true
}

func (svc *Service) Stop() {
	var wg sync.WaitGroup
	for _, net := range svc.Networks {
		if !net.started {
			continue
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			net.Bridge.Stop()
		}()
	}
	wg.Wait()
}

func (svc *Service) network(netID string) (*Network, error) {
	net, ok := svc.byID[netID]
	if !ok {
		return nil, fmt.Errorf("unknown network %q", netID)
	} else if net.Bridge == nil || net.Err != nil {
		return nil, fmt.Errorf("%s is unavailable: %w", net.Name.DisplayName, net.Err)
	}
	return net, nil
}

func (svc *Service) networkForRoom(ctx context.Context, roomID id.RoomID) (*Network, error) {
	var netID string
	if err := svc.Store.DB.QueryRow(ctx, `SELECT network FROM rooms WHERE room_id=$1`, roomID).Scan(&netID); err != nil {
		return nil, fmt.Errorf("unknown room %s", roomID)
	}
	return svc.network(netID)
}

// --- logins ---

type NetworkInfo struct {
	ID         string               `json:"id"`
	Name       string               `json:"name"`
	URL        string               `json:"url"`
	Available  bool                 `json:"available"`
	Error      string               `json:"error,omitempty"`
	NeedsSetup bool                 `json:"needs_setup"`
	Setup      *NetworkSetup        `json:"setup,omitempty"`
	Flows      []bridgev2.LoginFlow `json:"flows"`
	Accounts   []AccountInfo        `json:"accounts"`
}

type AccountInfo struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	State   string `json:"state"`
	Message string `json:"message,omitempty"`
}

func (svc *Service) ListNetworks(ctx context.Context) []NetworkInfo {
	out := make([]NetworkInfo, 0, len(svc.Networks))
	for _, net := range svc.Networks {
		info := NetworkInfo{ID: net.ID, Name: net.Name.DisplayName, URL: net.Name.NetworkURL, Available: net.Err == nil && net.Bridge != nil, Accounts: []AccountInfo{}}
		if net.Err != nil {
			info.Error = net.Err.Error()
		}
		if setup := networkSetups[net.ID]; setup != nil {
			info.Setup = setup
			// A network with setup fields that failed config validation is waiting for setup.
			info.NeedsSetup = net.Bridge == nil && net.Err != nil
		}
		if info.Available {
			info.Flows = net.Connector.GetLoginFlows()
			if user, err := net.Bridge.GetExistingUserByMXID(ctx, local.Me); err == nil && user != nil {
				for _, ul := range user.GetUserLogins() {
					state := ul.BridgeState.GetPrev()
					info.Accounts = append(info.Accounts, AccountInfo{
						ID: string(ul.ID), Name: ul.RemoteName,
						State: string(state.StateEvent), Message: state.Message,
					})
				}
			}
		}
		out = append(out, info)
	}
	return out
}

type LoginResult struct {
	ProcessID string              `json:"process_id"`
	Step      *bridgev2.LoginStep `json:"step"`
}

func (svc *Service) LoginStart(ctx context.Context, netID, flowID string) (*LoginResult, error) {
	net, err := svc.network(netID)
	if err != nil {
		return nil, err
	}
	if flowID == "" {
		flows := net.Connector.GetLoginFlows()
		if len(flows) == 0 {
			return nil, errors.New("network has no login flows")
		}
		flowID = flows[0].ID
	}
	user, err := net.Bridge.GetUserByMXID(ctx, local.Me)
	if err != nil {
		return nil, err
	}
	process, err := net.Connector.CreateLogin(net.Bridge.BackgroundCtx, user, flowID)
	if err != nil {
		return nil, err
	}
	step, err := process.Start(net.Bridge.BackgroundCtx)
	if err != nil {
		process.Cancel()
		return nil, err
	}
	processID := random.String(16)
	svc.loginLock.Lock()
	svc.logins[processID] = &loginProcess{network: net, process: process, step: step}
	svc.loginLock.Unlock()
	return svc.afterStep(processID, step), nil
}

func (svc *Service) afterStep(processID string, step *bridgev2.LoginStep) *LoginResult {
	svc.loginLock.Lock()
	defer svc.loginLock.Unlock()
	if step.Type == bridgev2.LoginStepTypeComplete {
		delete(svc.logins, processID)
	} else if lp := svc.logins[processID]; lp != nil {
		lp.step = step
	}
	return &LoginResult{ProcessID: processID, Step: step}
}

func (svc *Service) getLogin(processID string) (*loginProcess, error) {
	svc.loginLock.Lock()
	defer svc.loginLock.Unlock()
	lp, ok := svc.logins[processID]
	if !ok {
		return nil, errors.New("login process not found (it may have expired)")
	}
	return lp, nil
}

// LoginSubmit answers the current step: user input fields, or cookies from a web sign-in.
func (svc *Service) LoginSubmit(ctx context.Context, processID string, fields map[string]string) (*LoginResult, error) {
	lp, err := svc.getLogin(processID)
	if err != nil {
		return nil, err
	}
	bgCtx := lp.network.Bridge.BackgroundCtx
	var step *bridgev2.LoginStep
	switch lp.step.Type {
	case bridgev2.LoginStepTypeUserInput:
		p, ok := lp.process.(bridgev2.LoginProcessUserInput)
		if !ok {
			return nil, errors.New("login process doesn't accept input")
		}
		step, err = p.SubmitUserInput(bgCtx, fields)
	case bridgev2.LoginStepTypeCookies:
		p, ok := lp.process.(bridgev2.LoginProcessCookies)
		if !ok {
			return nil, errors.New("login process doesn't accept cookies")
		}
		step, err = p.SubmitCookies(bgCtx, fields)
	default:
		return nil, fmt.Errorf("current step is %s, nothing to submit", lp.step.Type)
	}
	if err != nil {
		return nil, err
	}
	return svc.afterStep(processID, step), nil
}

// LoginWait blocks until a display-and-wait step (QR code, approve on phone) moves on.
func (svc *Service) LoginWait(ctx context.Context, processID string) (*LoginResult, error) {
	lp, err := svc.getLogin(processID)
	if err != nil {
		return nil, err
	}
	p, ok := lp.process.(bridgev2.LoginProcessDisplayAndWait)
	if !ok || lp.step.Type != bridgev2.LoginStepTypeDisplayAndWait {
		return nil, errors.New("current step isn't a display-and-wait step")
	}
	step, err := p.Wait(lp.network.Bridge.BackgroundCtx)
	if err != nil {
		svc.LoginCancel(processID)
		return nil, err
	}
	return svc.afterStep(processID, step), nil
}

func (svc *Service) LoginCancel(processID string) {
	svc.loginLock.Lock()
	lp := svc.logins[processID]
	delete(svc.logins, processID)
	svc.loginLock.Unlock()
	if lp != nil {
		lp.process.Cancel()
	}
}

func (svc *Service) Logout(ctx context.Context, netID, accountID string) error {
	net, err := svc.network(netID)
	if err != nil {
		return err
	}
	ul, err := net.Bridge.GetExistingUserLoginByID(ctx, networkid.UserLoginID(accountID))
	if err != nil {
		return err
	} else if ul == nil {
		return errors.New("account not found")
	}
	ul.Logout(ctx)
	return nil
}
