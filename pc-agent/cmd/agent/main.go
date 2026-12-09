package main

import (
	"context"
	"embed"
	"flag"
	"fmt"
	"io/fs"
	"log"
	"os"
	"os/signal"
	"path/filepath"
	"sync"
	"syscall"
	"time"

	"github.com/wailsapp/wails/v2"
	"github.com/wailsapp/wails/v2/pkg/options"
	"github.com/wailsapp/wails/v2/pkg/options/assetserver"
	"github.com/wailsapp/wails/v2/pkg/options/windows"

	"phonetyping/pc-agent/internal/adb"
	"phonetyping/pc-agent/internal/auth"
	"phonetyping/pc-agent/internal/config"
	"phonetyping/pc-agent/internal/desktop"
	"phonetyping/pc-agent/internal/discovery"
	"phonetyping/pc-agent/internal/injector"
	"phonetyping/pc-agent/internal/protocol"
	"phonetyping/pc-agent/internal/server"
	"phonetyping/pc-agent/internal/transfer"
	"phonetyping/pc-agent/internal/tray"
	"phonetyping/pc-agent/internal/updater"
	"phonetyping/pc-agent/internal/version"
)

//go:embed all:frontend/dist
var desktopAssets embed.FS

/**
 * Entry point for the phoneTyping v3.0.0 standalone Windows desktop application.
 */
func main() {
	headless := flag.Bool("headless", false, "run without desktop window or system tray (for CLI/testing)")
	startHidden := flag.Bool("hidden", false, "start minimized in the Windows system tray")
	dataDirFlag := flag.String("data-dir", "", "override persistent config directory")
	usbOnlyFlag := flag.Bool("usb-only", false, "force USB-only loopback mode on startup")
	wssPortFlag := flag.Int("wss-port", 0, "override WSS and HTTPS transfer port")
	discoveryPortFlag := flag.Int("discovery-port", 0, "override UDP LAN discovery port")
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

	defaultReceiveDir := config.DefaultReceiveDir()
	cfgPath := filepath.Join(dataDir, "config.json")
	cfg, existed, loadErr := config.Load(cfgPath, defaultReceiveDir)
	if loadErr != nil {
		log.Printf("config load warning (original preserved): %v", loadErr)
	}
	configModified := false
	if *usbOnlyFlag && !cfg.USBOnly {
		cfg.USBOnly = true
		configModified = true
	}
	if *wssPortFlag > 0 && cfg.WSSPort != *wssPortFlag {
		cfg.WSSPort = *wssPortFlag
		configModified = true
	}
	if *discoveryPortFlag > 0 && cfg.DiscoveryPort != *discoveryPortFlag {
		cfg.DiscoveryPort = *discoveryPortFlag
		configModified = true
	}
	// Never blindly overwrite an existing/corrupted config file on startup.
	if (!existed && loadErr == nil) || (configModified && loadErr == nil) {
		if err := config.SaveAtomic(cfgPath, cfg); err != nil {
			log.Printf("failed to persist initial config: %v", err)
		}
	}

	authMgr, err := auth.NewManager(dataDir, "", nil, nil)
	if err != nil {
		log.Fatalf("failed to initialize auth manager: %v", err)
	}

	inj := injector.New(injector.NewWindowsBackend())
	dedup := protocol.NewDedupCache(protocol.DefaultDedupCapacity, protocol.DefaultDedupTTL, nil)
	wssSrv := server.NewWSSServer(authMgr, inj, dedup, cfg.WSSPort, cfg.USBOnly)

	transferMgr := transfer.NewManager(transfer.Policy{
		PhoneToPC:            true,
		AllowPCToPhone:       cfg.AllowPCToPhone,
		ReceiveDir:           cfg.EffectiveReceiveDir(defaultReceiveDir),
		ReceiveDirCustomized: cfg.MediaReceiveDirCustomized,
		OrganizeByType:       cfg.MediaOrganizeByType,
	}, nil, nil, nil)
	wssSrv.SetTransferManager(transferMgr)

	if err := wssSrv.Start(); err != nil {
		log.Fatalf("failed to start WSS/HTTPS server: %v", err)
	}

	adbPath := adb.DetectDefaultADBPath(cfg.ADBPath)
	adbMon := adb.NewMonitor(cfg.WSSPort, adbPath, nil)

	disc := discovery.NewResponder(cfg.DiscoveryPort, discovery.ServerIdentity{
		DeviceID:   authMgr.DeviceID(),
		PCName:     authMgr.PCName(),
		Port:       cfg.WSSPort,
		CertSHA256: authMgr.CertSHA256(),
	}, !cfg.USBOnly)

	updChecker := updater.NewChecker(version.Version, "", nil, nil)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	go transferMgr.CleanupStalePartFiles()
	go func() {
		pruneTicker := time.NewTicker(5 * time.Minute)
		defer pruneTicker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case <-pruneTicker.C:
				transferMgr.PruneExpiredSessions()
			}
		}
	}()
	updChecker.StartBackgroundCheck(ctx, 3*time.Second)
	go adbMon.Run(ctx)
	go func() {
		if err := disc.Run(ctx); err != nil {
			log.Printf("discovery responder stopped with error: %v", err)
		}
	}()

	fmt.Printf("[OK] phoneTyping pc-agent %s started\n", version.Version)
	fmt.Printf("[OK] WSS/Transfer Server: %s (usb_only=%v)\n", wssSrv.Addr(), cfg.USBOnly)
	fmt.Printf("[OK] Media Receive Dir: %s\n", transferMgr.Policy().ReceiveDir)
	fmt.Printf("[OK] Cert SHA-256: %s\n", authMgr.CertSHA256())

	desktopApp := desktop.NewApp(
		ctx,
		cfgPath,
		defaultReceiveDir,
		cfg,
		authMgr,
		wssSrv,
		adbMon,
		disc,
		updChecker,
		transferMgr,
	)

	var shutdownOnce sync.Once
	shutdown := func() {
		shutdownOnce.Do(func() {
			cancel()
			shutCtx, shutCancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer shutCancel()
			_ = wssSrv.Stop(shutCtx)
			transferMgr.Close()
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
			desktopApp.ShowWindow()
		},
		OnOpenFolder: func() {
			if err := desktopApp.OpenReceiveDir(); err != nil {
				log.Printf("open receive folder failed: %v", err)
			}
		},
		OnToggleUSBOnly: func() {
			if err := desktopApp.SetUSBOnly(!desktopApp.IsUSBOnlyMode()); err != nil {
				log.Printf("toggle usb_only error: %v", err)
			}
		},
		IsUSBOnly: func() bool {
			return desktopApp.IsUSBOnlyMode()
		},
		OnRefreshADB: func() {
			adbMon.TriggerRefresh()
		},
		OnToggleAuto: func() {
			cur, _ := tray.IsAutostartEnabled()
			if err := desktopApp.SetAutostart(!cur); err != nil {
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
				_ = desktopApp.OpenReleaseURL(st.ReleaseURL)
				return
			}
			next := desktopApp.CheckUpdateNow()
			if next.UpdateAvailable && updater.IsAllowedReleasePageURL(next.ReleaseURL) {
				_ = desktopApp.OpenReleaseURL(next.ReleaseURL)
				return
			}
			desktopApp.ShowWindow()
		},
		OnExit: func() {
			desktopApp.RequestQuit()
			shutdown()
		},
	})

	go func() {
		if err := trayIcon.Run(); err != nil {
			log.Printf("system tray exited with error: %v", err)
		}
	}()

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
				} else if desktopApp.IsUSBOnlyMode() {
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
		desktopApp.RequestQuit()
	}()

	distFS, err := fs.Sub(desktopAssets, "frontend/dist")
	if err != nil {
		log.Fatalf("failed to load embedded desktop assets: %v", err)
	}

	if err := wails.Run(&options.App{
		Title:            "phoneTyping",
		Width:            980,
		Height:           660,
		MinWidth:         820,
		MinHeight:        560,
		StartHidden:      *startHidden,
		BackgroundColour: &options.RGBA{R: 245, G: 240, B: 230, A: 255},
		AssetServer: &assetserver.Options{
			Assets: distFS,
		},
		DragAndDrop: &options.DragAndDrop{
			EnableFileDrop:     true,
			DisableWebViewDrop: true,
			CSSDropProperty:    "--wails-drop-target",
			CSSDropValue:       "drop",
		},
		OnStartup:     desktopApp.Startup,
		OnBeforeClose: desktopApp.BeforeClose,
		Bind: []any{
			desktopApp,
		},
		Windows: &windows.Options{
			WebviewIsTransparent: false,
			WindowIsTranslucent:  false,
			Theme:                windows.SystemDefault,
		},
	}); err != nil {
		log.Printf("desktop window exited with error: %v", err)
	}

	trayIcon.Quit()
	shutdown()
}
