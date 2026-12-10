package desktop

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	qrcode "github.com/skip2/go-qrcode"
	wailsruntime "github.com/wailsapp/wails/v2/pkg/runtime"

	"phonetyping/pc-agent/internal/adb"
	"phonetyping/pc-agent/internal/auth"
	"phonetyping/pc-agent/internal/config"
	"phonetyping/pc-agent/internal/discovery"
	"phonetyping/pc-agent/internal/protocol"
	"phonetyping/pc-agent/internal/server"
	"phonetyping/pc-agent/internal/transfer"
	"phonetyping/pc-agent/internal/tray"
	"phonetyping/pc-agent/internal/updater"
	"phonetyping/pc-agent/internal/version"
)

/**
 * DashboardState aggregates all live desktop UI state returned to the Wails frontend.
 */
type DashboardState struct {
	ServerVersion   string                  `json:"server_version"`
	Theme           string                  `json:"theme"`
	USBOnly         bool                    `json:"usb_only"`
	Autostart       bool                    `json:"autostart"`
	DiscoveryPort   int                     `json:"discovery_port"`
	Pairing         protocol.PairingQRPayload `json:"pairing"`
	QRDataURL       string                  `json:"qr_data_url"`
	ActiveClients   []server.ActiveClient   `json:"active_clients"`
	TrustedDevices  []auth.TrustedDevice    `json:"trusted_devices"`
	ADB             adb.Snapshot            `json:"adb"`
	LastInjectError string                  `json:"last_inject_error"`
	Update          updater.Status          `json:"update"`
	TransferPolicy  transfer.Policy         `json:"transfer_policy"`
	TransferItems   []transfer.TransferItem `json:"transfer_items"`
	PhoneAcceptsPC  bool                    `json:"phone_accepts_pc"`
}

/**
 * DropResultEvent reports the outcome of a native desktop drag-and-drop transfer attempt.
 */
type DropResultEvent struct {
	OK      bool   `json:"ok"`
	Count   int    `json:"count"`
	Message string `json:"message"`
}

/**
 * App is the Wails v2 backend controller bound directly to the standalone desktop window.
 */
type App struct {
	mu                sync.RWMutex
	wailsCtx          context.Context
	appCtx            context.Context
	quitting          bool
	startHidden       bool
	onStarted         func()
	cfgPath           string
	defaultReceiveDir string
	cfg               config.AgentConfig

	authMgr     *auth.Manager
	wss         *server.WSSServer
	adbMon      *adb.Monitor
	discover    *discovery.Responder
	updChecker  *updater.Checker
	transferMgr *transfer.Manager

	emitMu         sync.Mutex
	lastEmitAt     time.Time
	emitPending    bool
	qrCacheKey     string
	qrCacheDataURL string
}

/**
 * NewApp creates a standalone desktop App controller wired to all pc-agent services.
 */
func NewApp(
	appCtx context.Context,
	cfgPath string,
	defaultReceiveDir string,
	cfg config.AgentConfig,
	authMgr *auth.Manager,
	wss *server.WSSServer,
	adbMon *adb.Monitor,
	disc *discovery.Responder,
	upd *updater.Checker,
	transferMgr *transfer.Manager,
) *App {
	return &App{
		appCtx:            appCtx,
		cfgPath:           cfgPath,
		defaultReceiveDir: defaultReceiveDir,
		cfg:               cfg,
		authMgr:           authMgr,
		wss:               wss,
		adbMon:            adbMon,
		discover:          disc,
		updChecker:        upd,
		transferMgr:       transferMgr,
	}
}

/**
 * SetStartHidden configures whether the window starts hidden in the system tray.
 * Default is false so normal desktop launches always appear in the foreground.
 */
func (a *App) SetStartHidden(hidden bool) {
	a.mu.Lock()
	a.startHidden = hidden
	a.mu.Unlock()
}

/**
 * SetOnStarted registers a hook invoked once inside Wails Startup after single-instance verification.
 */
func (a *App) SetOnStarted(fn func()) {
	a.mu.Lock()
	a.onStarted = fn
	a.mu.Unlock()
}

/**
 * ShouldShowOnReady reports whether the desktop window should be surfaced on DomReady.
 */
func (a *App) ShouldShowOnReady() bool {
	a.mu.RLock()
	defer a.mu.RUnlock()
	return !a.startHidden && !a.quitting
}

/**
 * ShouldHideOnClose reports whether closing the window should hide to tray instead of terminating.
 */
func (a *App) ShouldHideOnClose() bool {
	a.mu.RLock()
	defer a.mu.RUnlock()
	return !a.quitting
}

/**
 * Startup is invoked by Wails when the desktop runtime initializes.
 */
func (a *App) Startup(ctx context.Context) {
	a.mu.Lock()
	a.wailsCtx = ctx
	quitting := a.quitting
	onStarted := a.onStarted
	a.onStarted = nil
	a.mu.Unlock()
	if quitting {
		wailsruntime.Quit(ctx)
		return
	}
	if onStarted != nil {
		onStarted()
		if !a.ShouldHideOnClose() {
			return
		}
	}

	if a.transferMgr != nil {
		a.transferMgr.SetEventListener(func(item transfer.TransferItem) {
			if item.State == transfer.StateTransferring {
				a.emitStateChangedThrottled()
			} else {
				a.emitStateChanged()
			}
		})
	}
	if a.wss != nil {
		a.wss.SetOnStateChange(func() {
			a.emitStateChanged()
		})
	}

	wailsruntime.OnFileDrop(ctx, func(_ int, _ int, paths []string) {
		if len(paths) == 0 {
			return
		}
		copied := append([]string(nil), paths...)
		go func() {
			count, err := a.SendFilePathsToPhone("", copied)
			if err != nil {
				a.emitDropResult(DropResultEvent{
					OK:      false,
					Message: formatTransferErrorZh(err),
				})
				return
			}
			a.emitDropResult(DropResultEvent{
				OK:      true,
				Count:   count,
				Message: fmt.Sprintf("已傳送 %d 個檔案請求至手機", count),
			})
		}()
	})
}

/**
 * DomReady ensures the desktop window is centered and shown in the foreground unless started hidden.
 */
func (a *App) DomReady(ctx context.Context) {
	a.mu.Lock()
	a.wailsCtx = ctx
	a.mu.Unlock()
	if a.ShouldShowOnReady() && ctx != nil {
		wailsruntime.WindowCenter(ctx)
		a.bringToFront(ctx)
	}
}

/**
 * BeforeClose hides the window to the Windows system tray unless full shutdown was requested.
 */
func (a *App) BeforeClose(ctx context.Context) bool {
	if !a.ShouldHideOnClose() {
		return false
	}
	if ctx != nil {
		wailsruntime.WindowHide(ctx)
	}
	return true
}

/**
 * RequestQuit marks the app as shutting down and asks Wails to terminate the window loop.
 */
func (a *App) RequestQuit() {
	a.mu.Lock()
	a.quitting = true
	ctx := a.wailsCtx
	a.mu.Unlock()
	if ctx != nil {
		wailsruntime.Quit(ctx)
	}
}

/**
 * ShowWindow restores and brings the standalone desktop window to the foreground.
 */
func (a *App) ShowWindow() {
	a.mu.RLock()
	ctx := a.wailsCtx
	a.mu.RUnlock()
	if ctx != nil {
		a.bringToFront(ctx)
	}
}

/**
 * MinimizeWindow minimizes the standalone window to the Windows taskbar without hiding it in the tray.
 */
func (a *App) MinimizeWindow() {
	a.mu.RLock()
	ctx := a.wailsCtx
	a.mu.RUnlock()
	if ctx != nil {
		wailsruntime.WindowMinimise(ctx)
	}
}

/**
 * ToggleMaximiseWindow toggles between maximized and restored window states and returns the resulting state.
 */
func (a *App) ToggleMaximiseWindow() bool {
	a.mu.RLock()
	ctx := a.wailsCtx
	a.mu.RUnlock()
	if ctx == nil {
		return false
	}
	wailsruntime.WindowToggleMaximise(ctx)
	return wailsruntime.WindowIsMaximised(ctx)
}

/**
 * IsWindowMaximised reports whether the standalone desktop window is currently maximized.
 */
func (a *App) IsWindowMaximised() bool {
	a.mu.RLock()
	ctx := a.wailsCtx
	a.mu.RUnlock()
	if ctx == nil {
		return false
	}
	return wailsruntime.WindowIsMaximised(ctx)
}

/**
 * HideToTray hides the standalone window into the Windows system tray.
 */
func (a *App) HideToTray() {
	a.mu.RLock()
	ctx := a.wailsCtx
	a.mu.RUnlock()
	if ctx != nil {
		wailsruntime.WindowHide(ctx)
	}
}

func (a *App) bringToFront(ctx context.Context) {
	if wailsruntime.WindowIsMinimised(ctx) {
		wailsruntime.WindowUnminimise(ctx)
	}
	wailsruntime.WindowShow(ctx)
	wailsruntime.WindowSetAlwaysOnTop(ctx, true)
	wailsruntime.WindowSetAlwaysOnTop(ctx, false)
}

/**
 * IsUSBOnlyMode reports whether the server is currently in USB-only mode.
 */
func (a *App) IsUSBOnlyMode() bool {
	a.mu.RLock()
	defer a.mu.RUnlock()
	return a.cfg.USBOnly
}

/**
 * GetDashboardState builds the complete desktop state snapshot for the Wails UI.
 */
func (a *App) GetDashboardState() DashboardState {
	a.mu.RLock()
	cfg := a.cfg
	a.mu.RUnlock()

	ips, _ := discovery.ListLANIPv4s()
	if ips == nil {
		ips = []string{}
	}
	pairing := protocol.PairingQRPayload{
		Version:    1,
		DeviceID:   a.authMgr.DeviceID(),
		PCName:     a.authMgr.PCName(),
		Port:       cfg.WSSPort,
		Token:      a.authMgr.PairingToken(),
		CertSHA256: a.authMgr.CertSHA256(),
		IPs:        ips,
	}
	qrDataURL := a.cachedQRDataURL(pairing)

	var adbSnap adb.Snapshot
	if a.adbMon != nil {
		adbSnap = a.adbMon.Snapshot()
	}

	var activeClients []server.ActiveClient
	lastInjectErr := ""
	if a.wss != nil {
		activeClients = a.wss.ActiveClients()
		lastInjectErr = a.wss.LastInjectError()
	}
	if activeClients == nil {
		activeClients = []server.ActiveClient{}
	}

	phoneAccepts := false
	for _, c := range activeClients {
		if c.AllowReceiveFromPC {
			phoneAccepts = true
			break
		}
	}

	var updStatus updater.Status
	if a.updChecker != nil {
		updStatus = a.updChecker.Status()
	} else {
		updStatus = updater.Status{
			CurrentVersion: version.Version,
			ReleaseURL:     version.ReleasesPageURL,
		}
	}

	var tp transfer.Policy
	var items []transfer.TransferItem
	if a.transferMgr != nil {
		tp = a.transferMgr.Policy()
		items = a.transferMgr.ListItems()
	}
	if items == nil {
		items = []transfer.TransferItem{}
	}

	autostartEnabled, err := tray.IsAutostartEnabled()
	if err != nil {
		autostartEnabled = false
	}

	return DashboardState{
		ServerVersion:   version.Version,
		Theme:           cfg.Theme,
		USBOnly:         cfg.USBOnly,
		Autostart:       autostartEnabled,
		DiscoveryPort:   cfg.DiscoveryPort,
		Pairing:         pairing,
		QRDataURL:       qrDataURL,
		ActiveClients:   activeClients,
		TrustedDevices:  a.authMgr.ListTrustedDevices(),
		ADB:             adbSnap,
		LastInjectError: lastInjectErr,
		Update:          updStatus,
		TransferPolicy:  tp,
		TransferItems:   items,
		PhoneAcceptsPC:  phoneAccepts,
	}
}

/**
 * SetTheme persists the desktop UI theme ("light" or "dark") atomically.
 */
func (a *App) SetTheme(theme string) error {
	norm := config.ThemeLight
	if strings.EqualFold(strings.TrimSpace(theme), config.ThemeDark) {
		norm = config.ThemeDark
	}
	a.mu.Lock()
	a.cfg.Theme = norm
	cfgCopy := a.cfg
	a.mu.Unlock()
	if err := config.SaveAtomic(a.cfgPath, cfgCopy); err != nil {
		return err
	}
	a.emitStateChanged()
	return nil
}

/**
 * SetUSBOnly switches between USB-only loopback mode and Dual USB+Wi-Fi mode.
 */
func (a *App) SetUSBOnly(usbOnly bool) error {
	ctx, cancel := context.WithTimeout(a.baseContext(), 5*time.Second)
	defer cancel()
	if a.wss != nil {
		if err := a.wss.SetUSBOnly(ctx, usbOnly); err != nil {
			return err
		}
	}
	a.mu.Lock()
	a.cfg.USBOnly = usbOnly
	cfgCopy := a.cfg
	a.mu.Unlock()

	if a.discover != nil {
		a.discover.SetEnabled(!usbOnly)
	}
	if err := config.SaveAtomic(a.cfgPath, cfgCopy); err != nil {
		return err
	}
	log.Printf("mode updated: usb_only=%v", usbOnly)
	a.emitStateChanged()
	return nil
}

/**
 * SetAutostart enables or disables Windows startup autostart.
 */
func (a *App) SetAutostart(enabled bool) error {
	if err := tray.SetAutostartEnabled(enabled); err != nil {
		return err
	}
	a.emitStateChanged()
	return nil
}

/**
 * RotatePairingToken generates a new high-entropy pairing token and refreshes the QR code.
 */
func (a *App) RotatePairingToken() (string, error) {
	tok, err := a.authMgr.RotatePairingToken()
	if err != nil {
		return "", err
	}
	a.emitStateChanged()
	return tok, nil
}

/**
 * RevokeDevice revokes a trusted mobile client and terminates its active session.
 */
func (a *App) RevokeDevice(clientID string) error {
	if strings.TrimSpace(clientID) == "" {
		return errors.New("invalid_client_id")
	}
	if _, err := a.authMgr.RevokeDevice(clientID); err != nil {
		return err
	}
	if a.wss != nil {
		a.wss.DisconnectClient(clientID)
	}
	a.emitStateChanged()
	return nil
}

/**
 * RefreshADB triggers an immediate USB ADB device re-scan.
 */
func (a *App) RefreshADB() {
	if a.adbMon != nil {
		a.adbMon.TriggerRefresh()
	}
}

/**
 * CheckUpdateNow queries the GitHub Releases API immediately and returns the updated status.
 */
func (a *App) CheckUpdateNow() updater.Status {
	if a.updChecker == nil {
		return updater.Status{
			CurrentVersion: version.Version,
			ReleaseURL:     version.ReleasesPageURL,
		}
	}
	ctx, cancel := context.WithTimeout(a.baseContext(), 10*time.Second)
	defer cancel()
	st, _ := a.updChecker.CheckNow(ctx)
	a.emitStateChanged()
	return st
}

/**
 * OpenReleaseURL validates an official GitHub Releases page URL before launching the browser.
 */
func (a *App) OpenReleaseURL(rawURL string) error {
	target := strings.TrimSpace(rawURL)
	if !updater.IsAllowedReleasePageURL(target) {
		target = version.ReleasesPageURL
	}
	a.mu.RLock()
	ctx := a.wailsCtx
	a.mu.RUnlock()
	if ctx != nil {
		wailsruntime.BrowserOpenURL(ctx, target)
		return nil
	}
	cmd := exec.Command("rundll32", "url.dll,FileProtocolHandler", target)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	return cmd.Start()
}

/**
 * SetReceiveDir persists a user-customized receive directory permanently across upgrades
 * and synchronizes the updated path to all connected Android phones immediately.
 */
func (a *App) SetReceiveDir(dir string) (string, error) {
	a.mu.Lock()
	nextCfg := a.cfg
	if err := nextCfg.SetCustomReceiveDir(dir); err != nil {
		a.mu.Unlock()
		return "", err
	}
	if err := config.SaveAtomic(a.cfgPath, nextCfg); err != nil {
		a.mu.Unlock()
		return "", err
	}
	a.cfg = nextCfg
	a.mu.Unlock()

	if a.transferMgr != nil {
		_, _ = a.transferMgr.UpdatePolicy(
			nextCfg.MediaReceiveDir,
			nextCfg.MediaReceiveDirCustomized,
			nextCfg.MediaOrganizeByType,
			nextCfg.AllowPCToPhone,
		)
	}
	if a.wss != nil {
		a.wss.BroadcastTransferPolicy()
	}
	a.emitStateChanged()
	return nextCfg.MediaReceiveDir, nil
}

/**
 * ChooseReceiveDir opens the native Windows folder picker and saves the chosen directory permanently.
 */
func (a *App) ChooseReceiveDir() (string, error) {
	a.mu.RLock()
	ctx := a.wailsCtx
	curDir := a.cfg.EffectiveReceiveDir(a.defaultReceiveDir)
	a.mu.RUnlock()
	if ctx == nil {
		return "", errors.New("desktop_window_not_ready")
	}

	opts := wailsruntime.OpenDialogOptions{
		Title: "選擇媒體與檔案接收資料夾",
	}
	if st, err := os.Stat(curDir); err == nil && st.IsDir() {
		opts.DefaultDirectory = curDir
	}
	selected, err := wailsruntime.OpenDirectoryDialog(ctx, opts)
	if err != nil {
		return "", err
	}
	if strings.TrimSpace(selected) == "" {
		return curDir, nil
	}
	return a.SetReceiveDir(selected)
}

/**
 * OpenReceiveDir opens Windows Explorer at the configured receive directory without resetting custom paths.
 */
func (a *App) OpenReceiveDir() error {
	a.mu.RLock()
	dir := a.cfg.EffectiveReceiveDir(a.defaultReceiveDir)
	customized := a.cfg.MediaReceiveDirCustomized
	a.mu.RUnlock()

	if strings.TrimSpace(dir) == "" {
		return transfer.ErrReceiveDirUnavailable
	}
	st, err := os.Stat(dir)
	if err != nil {
		if !customized {
			if mkErr := os.MkdirAll(dir, 0o755); mkErr != nil {
				return transfer.ErrReceiveDirUnavailable
			}
		} else {
			return transfer.ErrReceiveDirUnavailable
		}
	} else if !st.IsDir() {
		return transfer.ErrReceiveDirUnavailable
	}
	cmd := exec.Command("explorer.exe", dir)
	return cmd.Start()
}

/**
 * RevealFileInExplorer highlights a completed transfer file in Windows Explorer by verified transfer ID.
 */
func (a *App) RevealFileInExplorer(transferID string) error {
	if a.transferMgr == nil || strings.TrimSpace(transferID) == "" {
		return transfer.ErrTransferNotFound
	}
	for _, it := range a.transferMgr.ListItems() {
		if it.TransferID == transferID && strings.TrimSpace(it.SavedPath) != "" {
			if _, err := os.Stat(it.SavedPath); err != nil {
				return errors.New("file_not_found")
			}
			cmd := exec.Command("explorer.exe", "/select,"+filepath.Clean(it.SavedPath))
			return cmd.Start()
		}
	}
	return transfer.ErrTransferNotFound
}

/**
 * SetOrganizeByType toggles optional Photos/Videos/Files subfolder organization (default false).
 */
func (a *App) SetOrganizeByType(enabled bool) error {
	a.mu.Lock()
	nextCfg := a.cfg
	nextCfg.MediaOrganizeByType = enabled
	if err := config.SaveAtomic(a.cfgPath, nextCfg); err != nil {
		a.mu.Unlock()
		return err
	}
	a.cfg = nextCfg
	a.mu.Unlock()

	if a.transferMgr != nil {
		_, _ = a.transferMgr.UpdatePolicy(
			nextCfg.MediaReceiveDir,
			nextCfg.MediaReceiveDirCustomized,
			nextCfg.MediaOrganizeByType,
			nextCfg.AllowPCToPhone,
		)
	}
	if a.wss != nil {
		a.wss.BroadcastTransferPolicy()
	}
	a.emitStateChanged()
	return nil
}

/**
 * SetAllowPCToPhone toggles PC-to-Phone file transfer (default false) and broadcasts to connected phones.
 */
func (a *App) SetAllowPCToPhone(enabled bool) error {
	a.mu.Lock()
	nextCfg := a.cfg
	nextCfg.AllowPCToPhone = enabled
	if err := config.SaveAtomic(a.cfgPath, nextCfg); err != nil {
		a.mu.Unlock()
		return err
	}
	a.cfg = nextCfg
	a.mu.Unlock()

	var revoked []transfer.RevokedDownload
	if a.transferMgr != nil {
		_, revoked = a.transferMgr.UpdatePolicy(
			nextCfg.MediaReceiveDir,
			nextCfg.MediaReceiveDirCustomized,
			nextCfg.MediaOrganizeByType,
			nextCfg.AllowPCToPhone,
		)
	}
	if a.wss != nil {
		for _, r := range revoked {
			a.wss.SendTransferStatus(r.ClientID, protocol.TransferStatusPayload{
				TransferID: r.TransferID,
				Direction:  transfer.DirectionPCToPhone,
				State:      transfer.StateCancelled,
				ErrorCode:  transfer.ErrPCToPhoneDisabled.Error(),
			})
		}
		a.wss.BroadcastTransferPolicy()
	}
	a.emitStateChanged()
	return nil
}

/**
 * PickAndSendFilesToPhone opens the native Windows multi-file dialog and offers selected files to the phone.
 */
func (a *App) PickAndSendFilesToPhone(clientID string) (int, error) {
	a.mu.RLock()
	ctx := a.wailsCtx
	allowed := a.cfg.AllowPCToPhone
	a.mu.RUnlock()
	if !allowed {
		return 0, transfer.ErrPCToPhoneDisabled
	}
	if ctx == nil {
		return 0, errors.New("desktop_window_not_ready")
	}
	paths, err := wailsruntime.OpenMultipleFilesDialog(ctx, wailsruntime.OpenDialogOptions{
		Title: "選擇要傳送到手機的照片、影片或檔案",
	})
	if err != nil {
		return 0, err
	}
	if len(paths) == 0 {
		return 0, nil
	}
	return a.SendFilePathsToPhone(clientID, paths)
}

/**
 * SendFilePathsToPhone registers whitelisted local file paths (zero-copy) and notifies the connected phone.
 */
func (a *App) SendFilePathsToPhone(clientID string, paths []string) (int, error) {
	if a.transferMgr == nil || a.wss == nil {
		return 0, errors.New("transfer_service_not_ready")
	}
	if !a.transferMgr.Policy().AllowPCToPhone {
		return 0, transfer.ErrPCToPhoneDisabled
	}

	clients := a.wss.ActiveClients()
	if len(clients) == 0 {
		return 0, errors.New("no_connected_phone")
	}
	var target *server.ActiveClient
	for i := range clients {
		if clientID == "" || clients[i].ClientID == clientID {
			target = &clients[i]
			break
		}
	}
	if target == nil {
		return 0, errors.New("target_phone_not_connected")
	}
	if !target.AllowReceiveFromPC {
		return 0, errors.New("phone_receive_disabled")
	}

	offer, err := a.transferMgr.CreateDownloadOffer(target.ClientID, paths)
	if err != nil {
		return 0, err
	}
	if err := a.wss.SendTransferOffer(target.ClientID, offer); err != nil {
		for _, it := range offer.Items {
			a.transferMgr.CancelTransfer(it.TransferID)
		}
		return 0, err
	}
	a.emitStateChanged()
	return len(offer.Items), nil
}

/**
 * CancelTransfer cancels an active transfer and notifies the remote phone if applicable.
 */
func (a *App) CancelTransfer(transferID string) bool {
	if a.transferMgr == nil {
		return false
	}
	var targetClient string
	for _, it := range a.transferMgr.ListItems() {
		if it.TransferID == transferID {
			targetClient = it.ClientID
			break
		}
	}
	ok := a.transferMgr.CancelTransfer(transferID)
	if ok && a.wss != nil && targetClient != "" {
		a.wss.SendTransferStatus(targetClient, protocol.TransferStatusPayload{
			TransferID: transferID,
			State:      transfer.StateCancelled,
		})
	}
	if ok {
		a.emitStateChanged()
	}
	return ok
}

/**
 * ClearCompletedTransfers clears finished, failed, or cancelled transfers from the desktop list.
 */
func (a *App) ClearCompletedTransfers() {
	if a.transferMgr != nil {
		a.transferMgr.ClearCompleted()
		a.emitStateChanged()
	}
}

func (a *App) baseContext() context.Context {
	if a.appCtx != nil {
		return a.appCtx
	}
	return context.Background()
}

func (a *App) emitStateChanged() {
	a.mu.RLock()
	ctx := a.wailsCtx
	a.mu.RUnlock()
	if ctx != nil {
		a.emitMu.Lock()
		a.lastEmitAt = time.Now()
		a.emitPending = false
		a.emitMu.Unlock()
		wailsruntime.EventsEmit(ctx, "desktop:state-changed")
	}
}

func (a *App) emitStateChangedThrottled() {
	const minInterval = 200 * time.Millisecond
	a.emitMu.Lock()
	elapsed := time.Since(a.lastEmitAt)
	if elapsed >= minInterval {
		a.lastEmitAt = time.Now()
		a.emitPending = false
		a.emitMu.Unlock()
		a.mu.RLock()
		ctx := a.wailsCtx
		a.mu.RUnlock()
		if ctx != nil {
			wailsruntime.EventsEmit(ctx, "desktop:state-changed")
		}
		return
	}
	if a.emitPending {
		a.emitMu.Unlock()
		return
	}
	a.emitPending = true
	wait := minInterval - elapsed
	a.emitMu.Unlock()

	time.AfterFunc(wait, func() {
		a.emitMu.Lock()
		pending := a.emitPending
		a.emitPending = false
		a.lastEmitAt = time.Now()
		a.emitMu.Unlock()
		if pending {
			a.mu.RLock()
			ctx := a.wailsCtx
			a.mu.RUnlock()
			if ctx != nil {
				wailsruntime.EventsEmit(ctx, "desktop:state-changed")
			}
		}
	})
}

func (a *App) cachedQRDataURL(payload protocol.PairingQRPayload) string {
	raw, err := json.Marshal(payload)
	if err != nil {
		return ""
	}
	key := string(raw)
	a.mu.RLock()
	if a.qrCacheKey == key && a.qrCacheDataURL != "" {
		cached := a.qrCacheDataURL
		a.mu.RUnlock()
		return cached
	}
	a.mu.RUnlock()

	dataURL := buildQRDataURL(payload)
	if dataURL != "" {
		a.mu.Lock()
		a.qrCacheKey = key
		a.qrCacheDataURL = dataURL
		a.mu.Unlock()
	}
	return dataURL
}

func (a *App) emitDropResult(ev DropResultEvent) {
	a.mu.RLock()
	ctx := a.wailsCtx
	a.mu.RUnlock()
	if ctx != nil {
		wailsruntime.EventsEmit(ctx, "desktop:drop-result", ev)
	}
}

func buildQRDataURL(payload protocol.PairingQRPayload) string {
	raw, err := json.Marshal(payload)
	if err != nil {
		return ""
	}
	png, err := qrcode.Encode(string(raw), qrcode.Medium, 260)
	if err != nil {
		return ""
	}
	return "data:image/png;base64," + base64.StdEncoding.EncodeToString(png)
}

func formatTransferErrorZh(err error) string {
	switch {
	case errors.Is(err, transfer.ErrPCToPhoneDisabled):
		return "電腦傳送至手機預設為關閉，請先至「設定與更新」啟用"
	case strings.Contains(err.Error(), "phone_receive_disabled"):
		return "手機端尚未在設定開啟「允許接收來自電腦的檔案」"
	case strings.Contains(err.Error(), "no_connected_phone"):
		return "目前沒有已連線的手機"
	case errors.Is(err, transfer.ErrFileTooLarge):
		return "檔案大小超過上限（4 GB）"
	default:
		return "無法建立傳送任務，請確認檔案與連線狀態"
	}
}
