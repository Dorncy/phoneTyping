//go:build windows

package tray

import (
	"log"
	"runtime"
	"sync"
	"syscall"
	"unsafe"

	"golang.org/x/sys/windows"
)

const (
	wmAppTray       = 0x8000 + 1
	wmDestroy       = 0x0002
	wmClose         = 0x0010
	wmNull          = 0x0000
	wmCommand       = 0x0111
	wmLButtonDblClk = 0x0203
	wmRButtonUp     = 0x0205

	nimAdd    = 0x00000000
	nimModify = 0x00000001
	nimDelete = 0x00000002

	nifMessage = 0x00000001
	nifIcon    = 0x00000002
	nifTip     = 0x00000004

	mfString    = 0x00000000
	mfSeparator = 0x00000800
	mfChecked   = 0x00000008
	mfUnchecked = 0x00000000

	tpmRightButton = 0x0002
	tpmNonotify    = 0x0080
	tpmReturnCmd   = 0x0100

	idiApplication = 32512

	menuOpenUI        = 1001
	menuOpenFolder    = 1002
	menuToggleUSBOnly = 1003
	menuRefreshADB    = 1004
	menuToggleAuto    = 1005
	menuCheckUpdate   = 1006
	menuExit          = 1007
)

var (
	user32                  = windows.NewLazySystemDLL("user32.dll")
	shell32                 = windows.NewLazySystemDLL("shell32.dll")
	kernel32                = windows.NewLazySystemDLL("kernel32.dll")
	procGetModuleHandleW    = kernel32.NewProc("GetModuleHandleW")
	procRegisterClassExW    = user32.NewProc("RegisterClassExW")
	procCreateWindowExW     = user32.NewProc("CreateWindowExW")
	procDestroyWindow       = user32.NewProc("DestroyWindow")
	procDefWindowProcW      = user32.NewProc("DefWindowProcW")
	procGetMessageW         = user32.NewProc("GetMessageW")
	procTranslateMessage    = user32.NewProc("TranslateMessage")
	procDispatchMessageW    = user32.NewProc("DispatchMessageW")
	procPostQuitMessage     = user32.NewProc("PostQuitMessage")
	procPostMessageW        = user32.NewProc("PostMessageW")
	procLoadIconW           = user32.NewProc("LoadIconW")
	procCreatePopupMenu     = user32.NewProc("CreatePopupMenu")
	procAppendMenuW         = user32.NewProc("AppendMenuW")
	procDestroyMenu         = user32.NewProc("DestroyMenu")
	procTrackPopupMenu      = user32.NewProc("TrackPopupMenu")
	procSetForegroundWindow = user32.NewProc("SetForegroundWindow")
	procGetCursorPos        = user32.NewProc("GetCursorPos")
	procShellNotifyIconW    = shell32.NewProc("Shell_NotifyIconW")
)

type wndClassExW struct {
	CbSize        uint32
	Style         uint32
	LpfnWndProc   uintptr
	CbClsExtra    int32
	CbWndExtra    int32
	HInstance     uintptr
	HIcon         uintptr
	HCursor       uintptr
	HbrBackground uintptr
	LpszMenuName  *uint16
	LpszClassName *uint16
	HIconSm       uintptr
}

type point struct {
	X int32
	Y int32
}

type msg struct {
	HWnd    uintptr
	Message uint32
	WParam  uintptr
	LParam  uintptr
	Time    uint32
	Pt      point
}

type notifyIconDataW struct {
	CbSize           uint32
	HWnd             uintptr
	UID              uint32
	UFlags           uint32
	UCallbackMessage uint32
	HIcon            uintptr
	SzTip            [128]uint16
	DwState          uint32
	DwStateMask      uint32
	SzInfo           [256]uint16
	UVersion         uint32
	SzInfoTitle      [64]uint16
	DwInfoFlags      uint32
	GuidItem         windows.GUID
	HBalloonIcon     uintptr
}

/**
 * Callbacks defines the actions triggered by Windows System Tray interactions.
 */
type Callbacks struct {
	OnOpenUI        func()
	OnOpenFolder    func()
	OnToggleUSBOnly func()
	IsUSBOnly       func() bool
	OnRefreshADB    func()
	OnToggleAuto    func()
	IsAutostart     func() bool
	OnCheckUpdate   func()
	UpdateMenuLabel func() string
	OnExit          func()
}

/**
 * TrayIcon manages a pure-Go Windows notification area icon and popup menu.
 */
type TrayIcon struct {
	cb            Callbacks
	mu            sync.Mutex
	hwnd          uintptr
	nid           notifyIconDataW
	quitRequested bool
}

var (
	activeTrayMu sync.RWMutex
	activeTray   *TrayIcon
)

/**
 * NewTrayIcon creates a TrayIcon instance wired to the provided Callbacks.
 */
func NewTrayIcon(cb Callbacks) *TrayIcon {
	return &TrayIcon{cb: cb}
}

/**
 * Run starts the Win32 message loop on a locked OS thread until Quit is invoked.
 */
func (t *TrayIcon) Run() error {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	activeTrayMu.Lock()
	activeTray = t
	activeTrayMu.Unlock()

	defer func() {
		activeTrayMu.Lock()
		if activeTray == t {
			activeTray = nil
		}
		activeTrayMu.Unlock()
	}()

	t.mu.Lock()
	if t.quitRequested {
		t.mu.Unlock()
		return nil
	}
	t.mu.Unlock()

	hInst, _, _ := procGetModuleHandleW.Call(0)
	className, _ := syscall.UTF16PtrFromString("phoneTypingTrayWindowClass")
	winTitle, _ := syscall.UTF16PtrFromString("phoneTyping")

	wc := wndClassExW{
		CbSize:        uint32(unsafe.Sizeof(wndClassExW{})),
		LpfnWndProc:   syscall.NewCallback(trayWndProc),
		HInstance:     hInst,
		LpszClassName: className,
	}
	procRegisterClassExW.Call(uintptr(unsafe.Pointer(&wc)))

	hwnd, _, err := procCreateWindowExW.Call(
		0,
		uintptr(unsafe.Pointer(className)),
		uintptr(unsafe.Pointer(winTitle)),
		0, 0, 0, 0, 0,
		0, 0, hInst, 0,
	)
	if hwnd == 0 {
		return err
	}

	hIcon, customIcon := loadEmbeddedTrayIcon()
	if !customIcon {
		hIcon, _, _ = procLoadIconW.Call(0, uintptr(idiApplication))
	} else {
		defer procDestroyIcon.Call(hIcon)
	}
	var nid notifyIconDataW
	nid.CbSize = uint32(unsafe.Sizeof(nid))
	nid.HWnd = hwnd
	nid.UID = 1
	nid.UFlags = nifMessage | nifIcon | nifTip
	nid.UCallbackMessage = wmAppTray
	nid.HIcon = hIcon
	tip, _ := syscall.UTF16FromString("phoneTyping｜待命中（點擊右鍵開啟設定）")
	copy(nid.SzTip[:], tip)

	t.mu.Lock()
	if t.quitRequested {
		t.mu.Unlock()
		procDestroyWindow.Call(hwnd)
		return nil
	}
	t.hwnd = hwnd
	t.nid = nid
	t.mu.Unlock()

	if ret, _, err := procShellNotifyIconW.Call(nimAdd, uintptr(unsafe.Pointer(&nid))); ret == 0 {
		log.Printf("Shell_NotifyIconW(NIM_ADD) failed: %v", err)
	}
	defer func() {
		t.mu.Lock()
		t.hwnd = 0
		t.mu.Unlock()
		procShellNotifyIconW.Call(nimDelete, uintptr(unsafe.Pointer(&nid)))
	}()

	log.Printf("windows system tray initialized")

	var m msg
	for {
		ret, _, _ := procGetMessageW.Call(uintptr(unsafe.Pointer(&m)), 0, 0, 0)
		if int32(ret) <= 0 {
			break
		}
		procTranslateMessage.Call(uintptr(unsafe.Pointer(&m)))
		procDispatchMessageW.Call(uintptr(unsafe.Pointer(&m)))
	}
	return nil
}

/**
 * UpdateTooltip updates the live hover tooltip text of the Windows system tray icon.
 */
func (t *TrayIcon) UpdateTooltip(text string) {
	t.mu.Lock()
	if t.hwnd == 0 {
		t.mu.Unlock()
		return
	}
	nid := t.nid
	nid.UFlags = nifTip
	for i := range nid.SzTip {
		nid.SzTip[i] = 0
	}
	if utf16Tip, err := syscall.UTF16FromString(text); err == nil {
		maxCopy := len(nid.SzTip) - 1
		if len(utf16Tip) < maxCopy {
			copy(nid.SzTip[:], utf16Tip)
		} else {
			copy(nid.SzTip[:maxCopy], utf16Tip[:maxCopy])
		}
	}
	t.nid.SzTip = nid.SzTip
	t.mu.Unlock()
	procShellNotifyIconW.Call(nimModify, uintptr(unsafe.Pointer(&nid)))
}

/**
 * Quit closes the tray icon window and exits the Win32 message loop.
 */
func (t *TrayIcon) Quit() {
	t.mu.Lock()
	t.quitRequested = true
	hwnd := t.hwnd
	t.mu.Unlock()
	if hwnd != 0 {
		procPostMessageW.Call(hwnd, wmClose, 0, 0)
	}
}

func (t *TrayIcon) dispatchMenuCommand(cmdID uint32) {
	switch cmdID {
	case menuOpenUI:
		if t.cb.OnOpenUI != nil {
			go t.cb.OnOpenUI()
		}
	case menuOpenFolder:
		if t.cb.OnOpenFolder != nil {
			go t.cb.OnOpenFolder()
		}
	case menuToggleUSBOnly:
		if t.cb.OnToggleUSBOnly != nil {
			go t.cb.OnToggleUSBOnly()
		}
	case menuRefreshADB:
		if t.cb.OnRefreshADB != nil {
			go t.cb.OnRefreshADB()
		}
	case menuToggleAuto:
		if t.cb.OnToggleAuto != nil {
			go t.cb.OnToggleAuto()
		}
	case menuCheckUpdate:
		if t.cb.OnCheckUpdate != nil {
			go t.cb.OnCheckUpdate()
		}
	case menuExit:
		if t.cb.OnExit != nil {
			go t.cb.OnExit()
		}
		t.Quit()
	}
}

func (t *TrayIcon) showContextMenu(hwnd uintptr) {
	hMenu, _, _ := procCreatePopupMenu.Call()
	if hMenu == 0 {
		return
	}
	defer procDestroyMenu.Call(hMenu)

	appendMenuItem(hMenu, mfString, menuOpenUI, "開啟 phoneTyping 主視窗")
	appendMenuItem(hMenu, mfString, menuOpenFolder, "開啟媒體接收資料夾")
	appendMenuItem(hMenu, mfSeparator, 0, "")

	usbOnly := t.cb.IsUSBOnly != nil && t.cb.IsUSBOnly()
	usbLabel := "僅 USB 有線模式（關閉區域網）"
	usbFlags := uint32(mfString)
	if usbOnly {
		usbFlags |= mfChecked
	}
	appendMenuItem(hMenu, usbFlags, menuToggleUSBOnly, usbLabel)
	appendMenuItem(hMenu, mfString, menuRefreshADB, "立即重新偵測 USB（ADB）")

	autoFlags := uint32(mfString)
	if t.cb.IsAutostart != nil && t.cb.IsAutostart() {
		autoFlags |= mfChecked
	}
	appendMenuItem(hMenu, autoFlags, menuToggleAuto, "開機自動啟動")
	updateLabel := "檢查軟體更新"
	if t.cb.UpdateMenuLabel != nil {
		if custom := t.cb.UpdateMenuLabel(); custom != "" {
			updateLabel = custom
		}
	}
	appendMenuItem(hMenu, mfString, menuCheckUpdate, updateLabel)
	appendMenuItem(hMenu, mfSeparator, 0, "")
	appendMenuItem(hMenu, mfString, menuExit, "結束 phoneTyping")

	var pt point
	procGetCursorPos.Call(uintptr(unsafe.Pointer(&pt)))
	procSetForegroundWindow.Call(hwnd)
	cmd, _, _ := procTrackPopupMenu.Call(
		hMenu,
		tpmRightButton|tpmReturnCmd|tpmNonotify,
		uintptr(pt.X),
		uintptr(pt.Y),
		0,
		hwnd,
		0,
	)
	procPostMessageW.Call(hwnd, wmNull, 0, 0)
	if cmd != 0 {
		t.dispatchMenuCommand(uint32(cmd))
	}
}

func appendMenuItem(hMenu uintptr, flags, id uint32, label string) {
	if flags == mfSeparator {
		procAppendMenuW.Call(hMenu, uintptr(flags), 0, 0)
		return
	}
	ptr, _ := syscall.UTF16PtrFromString(label)
	procAppendMenuW.Call(hMenu, uintptr(flags), uintptr(id), uintptr(unsafe.Pointer(ptr)))
}

func trayWndProc(hwnd uintptr, uMsg uint32, wParam, lParam uintptr) uintptr {
	activeTrayMu.RLock()
	t := activeTray
	activeTrayMu.RUnlock()

	switch uMsg {
	case wmAppTray:
		if t != nil {
			switch uint32(lParam) {
			case wmRButtonUp:
				t.showContextMenu(hwnd)
			case wmLButtonDblClk:
				t.dispatchMenuCommand(menuOpenUI)
			}
		}
		return 0
	case wmCommand:
		if t != nil {
			t.dispatchMenuCommand(uint32(wParam & 0xFFFF))
		}
		return 0
	case wmClose:
		procDestroyWindow.Call(hwnd)
		return 0
	case wmDestroy:
		procPostQuitMessage.Call(0)
		return 0
	}
	ret, _, _ := procDefWindowProcW.Call(hwnd, uintptr(uMsg), wParam, lParam)
	return ret
}
