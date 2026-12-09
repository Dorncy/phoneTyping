package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"sync"
	"syscall"
	"time"

	"phonetyping/pc-agent/internal/adb"
	"phonetyping/pc-agent/internal/auth"
	"phonetyping/pc-agent/internal/discovery"
	"phonetyping/pc-agent/internal/injector"
	"phonetyping/pc-agent/internal/protocol"
	"phonetyping/pc-agent/internal/server"
	"phonetyping/pc-agent/internal/tray"
	"phonetyping/pc-agent/internal/updater"
	"phonetyping/pc-agent/internal/version"
)

type agentConfig struct {
	USBOnly       bool   `json:"usb_only"`
	WSSPort       int    `json:"wss_port"`
	DiscoveryPort int    `json:"discovery_port"`
	UIPort        int    `json:"ui_port"`
	ADBPath       string `json:"adb_path,omitempty"`
}

type appController struct {
	mu       sync.RWMutex
	cfgPath  string
	cfg      agentConfig
	wss      *server.WSSServer
	discover *discovery.Responder
}

func (c *appController) IsUSBOnlyMode() bool {
	c.mu.RLock()
	defer c.mu.RUnlock()
	return c.cfg.USBOnly
}

func (c *appController) SetUSBOnlyMode(ctx context.Context, usbOnly bool) error {
	if err := c.wss.SetUSBOnly(ctx, usbOnly); err != nil {
		return err
	}
	c.mu.Lock()
	c.cfg.USBOnly = usbOnly
	err := saveConfig(c.cfgPath, c.cfg)
	c.mu.Unlock()
	if c.discover != nil {
		c.discover.SetEnabled(!usbOnly)
	}
	log.Printf("mode updated: usb_only=%v", usbOnly)
	return err
}

func loadConfig(path string) agentConfig {
	cfg := agentConfig{
		USBOnly:       false,
		WSSPort:       protocol.DefaultWSSPort,
		DiscoveryPort: protocol.DefaultDiscoveryPort,
		UIPort:        protocol.DefaultLocalUIPort,
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return cfg
	}
	var parsed agentConfig
	if err := json.Unmarshal(data, &parsed); err != nil {
		return cfg
	}
	if parsed.WSSPort > 0 {
		cfg.WSSPort = parsed.WSSPort
	}
	if parsed.DiscoveryPort > 0 {
		cfg.DiscoveryPort = parsed.DiscoveryPort
	}
	if parsed.UIPort > 0 {
		cfg.UIPort = parsed.UIPort
	}
	cfg.USBOnly = parsed.USBOnly
	cfg.ADBPath = parsed.ADBPath
	return cfg
}

func saveConfig(path string, cfg agentConfig) error {
	data, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o600)
}

func openBrowser(url string) {
	cmd := exec.Command("rundll32", "url.dll,FileProtocolHandler", url)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	if err := cmd.Start(); err != nil {
		log.Printf("failed to open browser %s: %v", url, err)
	}
}

/**
 * Entry point for the phoneTyping Windows PC agent.
 */
func main() {
	headless := flag.Bool("headless", false, "run without Windows system tray (for CLI/testing)")
	dataDirFlag := flag.String("data-dir", "", "override persistent config directory")
	usbOnlyFlag := flag.Bool("usb-only", false, "force USB-only loopback mode on startup")
	wssPortFlag := flag.Int("wss-port", 0, "override WSS port")
	uiPortFlag := flag.Int("ui-port", 0, "override localhost pairing UI port")
	discoveryPortFlag := flag.Int("discovery-port", 0, "override UDP LAN discovery port")
	openUIOnStart := flag.Bool("open-ui", false, "automatically open pairing dashboard on startup")
	flag.Parse()

	dataDir := *dataDirFlag
	if dataDir == "" {
		var err error
		dataDir, err = auth.DefaultDataDir()
		if err != nil {
			log.Fatalf("failed to resolve app data dir: %v", err)
		}
	}
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		log.Fatalf("failed to create app data dir: %v", err)
	}

	cfgPath := filepath.Join(dataDir, "config.json")
	cfg := loadConfig(cfgPath)
	if *usbOnlyFlag {
		cfg.USBOnly = true
	}
	if *wssPortFlag > 0 {
		cfg.WSSPort = *wssPortFlag
	}
	if *uiPortFlag > 0 {
		cfg.UIPort = *uiPortFlag
	}
	if *discoveryPortFlag > 0 {
		cfg.DiscoveryPort = *discoveryPortFlag
	}
	_ = saveConfig(cfgPath, cfg)

	authMgr, err := auth.NewManager(dataDir, "", nil, nil)
	if err != nil {
		log.Fatalf("failed to initialize auth manager: %v", err)
	}

	inj := injector.New(injector.NewWindowsBackend())
	dedup := protocol.NewDedupCache(protocol.DefaultDedupCapacity, protocol.DefaultDedupTTL, nil)
	wssSrv := server.NewWSSServer(authMgr, inj, dedup, cfg.WSSPort, cfg.USBOnly)
	if err := wssSrv.Start(); err != nil {
		log.Fatalf("failed to start WSS server: %v", err)
	}

	adbPath := adb.DetectDefaultADBPath(cfg.ADBPath)
	adbMon := adb.NewMonitor(cfg.WSSPort, adbPath, nil)

	disc := discovery.NewResponder(cfg.DiscoveryPort, discovery.ServerIdentity{
		DeviceID:   authMgr.DeviceID(),
		PCName:     authMgr.PCName(),
		Port:       cfg.WSSPort,
		CertSHA256: authMgr.CertSHA256(),
	}, !cfg.USBOnly)

	ctrl := &appController{
		cfgPath:  cfgPath,
		cfg:      cfg,
		wss:      wssSrv,
		discover: disc,
	}

	updChecker := updater.NewChecker(version.Version, "", nil, nil)

	uiSrv := server.NewLocalUIServer(cfg.UIPort, cfg.WSSPort, cfg.DiscoveryPort, authMgr, wssSrv, adbMon, ctrl)
	uiSrv.SetUpdater(updChecker)
	if err := uiSrv.Start(); err != nil {
		log.Fatalf("failed to start local pairing UI: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	updChecker.StartBackgroundCheck(ctx, 3*time.Second)

	go adbMon.Run(ctx)
	go func() {
		if err := disc.Run(ctx); err != nil {
			log.Printf("discovery responder stopped with error: %v", err)
		}
	}()

	fmt.Printf("[OK] phoneTyping pc-agent %s started\n", version.Version)
	fmt.Printf("[OK] Pairing UI: %s\n", uiSrv.URL())
	fmt.Printf("[OK] WSS Server: %s (usb_only=%v)\n", wssSrv.Addr(), cfg.USBOnly)
	fmt.Printf("[OK] Cert SHA-256: %s\n", authMgr.CertSHA256())

	if *openUIOnStart {
		openBrowser(uiSrv.URL())
	}

	var shutdownOnce sync.Once
	shutdown := func() {
		shutdownOnce.Do(func() {
			cancel()
			shutCtx, shutCancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer shutCancel()
			_ = uiSrv.Stop(shutCtx)
			_ = wssSrv.Stop(shutCtx)
			log.Printf("phoneTyping pc-agent shut down cleanly")
		})
	}

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, os.Interrupt, syscall.SIGTERM)

	if *headless {
		<-sigCh
		shutdown()
		return
	}

	trayIcon := tray.NewTrayIcon(tray.Callbacks{
		OnOpenUI: func() {
			openBrowser(uiSrv.URL())
		},
		OnToggleUSBOnly: func() {
			toggleCtx, toggleCancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer toggleCancel()
			if err := ctrl.SetUSBOnlyMode(toggleCtx, !ctrl.IsUSBOnlyMode()); err != nil {
				log.Printf("toggle usb_only error: %v", err)
			}
		},
		IsUSBOnly: func() bool {
			return ctrl.IsUSBOnlyMode()
		},
		OnRefreshADB: func() {
			adbMon.TriggerRefresh()
		},
		OnToggleAuto: func() {
			cur, _ := tray.IsAutostartEnabled()
			if err := tray.SetAutostartEnabled(!cur); err != nil {
				log.Printf("toggle autostart error: %v", err)
			}
		},
		IsAutostart: func() bool {
			enabled, err := tray.IsAutostartEnabled()
			return err == nil && enabled
		},
		UpdateMenuLabel: func() string {
			st := updChecker.Status()
			if st.UpdateAvailable && st.LatestVersion != "" {
				return fmt.Sprintf("發現新版本 v%s（前往更新）", st.LatestVersion)
			}
			return fmt.Sprintf("檢查更新（v%s）", version.Version)
		},
		OnCheckUpdate: func() {
			st := updChecker.Status()
			if st.UpdateAvailable && updater.IsAllowedReleasePageURL(st.ReleaseURL) {
				openBrowser(st.ReleaseURL)
				return
			}
			checkCtx, checkCancel := context.WithTimeout(ctx, 8*time.Second)
			defer checkCancel()
			if next, err := updChecker.CheckNow(checkCtx); err == nil && next.UpdateAvailable && updater.IsAllowedReleasePageURL(next.ReleaseURL) {
				openBrowser(next.ReleaseURL)
				return
			}
			openBrowser(uiSrv.URL())
		},
		OnExit: func() {
			shutdown()
		},
	})

	go func() {
		ticker := time.NewTicker(3 * time.Second)
		defer ticker.Stop()
		lastTip := ""
		for {
			select {
			case <-ctx.Done():
				return
			case <-ticker.C:
				clients := wssSrv.ActiveClients()
				var tip string
				if len(clients) > 0 {
					ch := "Wi-Fi"
					if clients[0].Channel == protocol.ChannelUSB {
						ch = "USB"
					}
					tip = fmt.Sprintf("phoneTyping｜已連線 %d 台（%s）", len(clients), ch)
				} else if ctrl.IsUSBOnlyMode() {
					tip = "phoneTyping｜待命中（僅 USB 模式）"
				} else {
					tip = "phoneTyping｜待命中（USB + Wi-Fi）"
				}
				if tip != lastTip {
					trayIcon.UpdateTooltip(tip)
					lastTip = tip
				}
			}
		}
	}()

	go func() {
		<-sigCh
		shutdown()
		trayIcon.Quit()
	}()

	if err := trayIcon.Run(); err != nil {
		log.Printf("system tray exited with error: %v", err)
	}
	shutdown()
}
