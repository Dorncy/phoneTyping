import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/app_theme.dart';
import '../../core/connection_manager.dart';
import '../../core/models.dart';
import '../../core/storage_service.dart';
import '../../core/transfer_service.dart';
import '../../core/update_service.dart';
import '../../service/background_monitor.dart';
import '../pairing/pairing_page.dart';
import '../settings/settings_page.dart';
import '../transfer/transfer_page.dart';
import '../update/update_dialog.dart';

/**
 * Invisible zero-width space sentinel kept in an empty live-mode editor so Android
 * soft keyboards always emit a deletion event when Backspace is pressed on empty input.
 */
const String kLiveBackspaceSentinel = '\u200B';

/**
 * Removes live-mode backspace sentinel characters from raw editor text.
 */
String stripLiveSentinel(String raw) {
  return raw.replaceAll(kLiveBackspaceSentinel, '');
}

/**
 * Computed character diff between previously synchronized text and current editor text.
 */
class LiveInputDelta {
  /**
   * Creates a LiveInputDelta describing how many runes to delete and what text to append.
   */
  const LiveInputDelta({
    required this.backspaceCount,
    required this.insertedText,
  });

  final int backspaceCount;
  final String insertedText;

  /**
   * Returns true when neither deletions nor insertions are required.
   */
  bool get isEmpty => backspaceCount == 0 && insertedText.isEmpty;
}

/**
 * Result of evaluating a raw live-mode editor change against previously committed text.
 */
class LiveInputEvaluation {
  /**
   * Creates a LiveInputEvaluation result.
   */
  const LiveInputEvaluation({
    required this.delta,
    required this.nextCommitted,
    required this.shouldRearmSentinel,
  });

  final LiveInputDelta delta;
  final String nextCommitted;
  final bool shouldRearmSentinel;
}

/**
 * Evaluates a live-mode TextField change, detecting Backspace pressed on an empty field
 * when the invisible sentinel character is deleted.
 */
LiveInputEvaluation evaluateLiveInputChange({
  required String previousCommitted,
  required String rawCurrentText,
}) {
  final stripped = stripLiveSentinel(rawCurrentText);
  final delta = computeLiveInputDelta(previousCommitted, stripped);

  if (!delta.isEmpty) {
    return LiveInputEvaluation(
      delta: delta,
      nextCommitted: stripped,
      shouldRearmSentinel:
          stripped.isEmpty && rawCurrentText != kLiveBackspaceSentinel,
    );
  }

  if (stripped.isEmpty &&
      previousCommitted.isEmpty &&
      !rawCurrentText.contains(kLiveBackspaceSentinel)) {
    return const LiveInputEvaluation(
      delta: LiveInputDelta(backspaceCount: 1, insertedText: ''),
      nextCommitted: '',
      shouldRearmSentinel: true,
    );
  }

  return LiveInputEvaluation(
    delta: delta,
    nextCommitted: previousCommitted,
    shouldRearmSentinel: false,
  );
}

/**
 * Computes rune-level delta between two strings so multi-byte CJK and emoji are handled safely.
 */
LiveInputDelta computeLiveInputDelta(String previous, String current) {
  if (previous == current) {
    return const LiveInputDelta(backspaceCount: 0, insertedText: '');
  }
  final prevRunes = previous.runes.toList();
  final currRunes = current.runes.toList();
  var prefix = 0;
  final minLen = prevRunes.length < currRunes.length
      ? prevRunes.length
      : currRunes.length;
  while (prefix < minLen && prevRunes[prefix] == currRunes[prefix]) {
    prefix++;
  }
  final backspaceCount = prevRunes.length - prefix;
  final insertedText = prefix < currRunes.length
      ? String.fromCharCodes(currRunes.sublist(prefix))
      : '';
  return LiveInputDelta(
    backspaceCount: backspaceCount,
    insertedText: insertedText,
  );
}

/**
 * Primary typing interface with streamlined Warm Linen / Midnight Precision layout and optional shortcut panel.
 */
class HomePage extends StatefulWidget {
  /**
   * Creates a HomePage bound to the app storage, connection manager, and background monitor.
   */
  const HomePage({
    super.key,
    required this.storageService,
    required this.connectionManager,
    required this.backgroundMonitor,
    this.initialShowShortcutPanel,
    this.themePreference = AppThemePreference.light,
    this.onThemePreferenceChanged,
    this.updateService,
    this.transferService,
  });

  final StorageService storageService;
  final ConnectionManager connectionManager;
  final BackgroundMonitor backgroundMonitor;
  final bool? initialShowShortcutPanel;
  final AppThemePreference themePreference;
  final Future<void> Function(AppThemePreference preference)?
  onThemePreferenceChanged;
  final UpdateService? updateService;
  final TransferService? transferService;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final TextEditingController _textController = TextEditingController();
  late InputMode _inputMode;
  late TextCommitMode _commitMode;
  late bool _backgroundMonitorEnabled;
  late bool _showShortcutPanel;
  bool _showExtendedKeys = false;
  int _selectedTabIndex = 0;
  String _lastLiveCommittedText = '';
  bool _suppressLiveListener = false;
  Future<void> _liveDispatchChain = Future<void>.value();
  TransferService? _ownedTransferService;

  TransferService get _effectiveTransferService =>
      widget.transferService ?? _ownedTransferService!;

  @override
  void initState() {
    super.initState();
    _inputMode = widget.storageService.loadInputMode();
    _commitMode = widget.storageService.loadTextCommitMode();
    _backgroundMonitorEnabled = widget.storageService
        .loadBackgroundMonitorEnabled();
    _showShortcutPanel =
        widget.initialShowShortcutPanel ??
        widget.storageService.loadShowShortcutPanel();
    if (_inputMode == InputMode.live) {
      _armLiveSentinel();
    }
    if (widget.transferService == null) {
      _ownedTransferService = TransferService(
        connectionManager: widget.connectionManager,
        storageService: widget.storageService,
        backgroundMonitor: widget.backgroundMonitor,
      );
    }
    _effectiveTransferService.onSharedItemsArrived = _handleSharedItemsArrived;
    if (_effectiveTransferService.consumePendingShareFocus()) {
      _selectedTabIndex = 1;
    }
    _textController.addListener(_onTextControllerChanged);
    widget.connectionManager.addListener(_onConnectionChanged);
  }

  @override
  void dispose() {
    if (identical(
      _effectiveTransferService.onSharedItemsArrived,
      _handleSharedItemsArrived,
    )) {
      _effectiveTransferService.onSharedItemsArrived = null;
    }
    _ownedTransferService?.dispose();
    _textController.removeListener(_onTextControllerChanged);
    widget.connectionManager.removeListener(_onConnectionChanged);
    _textController.dispose();
    super.dispose();
  }

  void _handleSharedItemsArrived() {
    if (!mounted) {
      return;
    }
    if (_selectedTabIndex != 1) {
      setState(() {
        _selectedTabIndex = 1;
      });
    }
  }

  void _onConnectionChanged() {
    unawaited(
      widget.backgroundMonitor.syncWithSnapshot(
        widget.connectionManager.snapshot,
      ),
    );
  }

  void _armLiveSentinel() {
    _suppressLiveListener = true;
    _textController.value = const TextEditingValue(
      text: kLiveBackspaceSentinel,
      selection: TextSelection.collapsed(offset: 1),
    );
    _suppressLiveListener = false;
  }

  void _onTextControllerChanged() {
    if (_suppressLiveListener || _inputMode != InputMode.live) {
      return;
    }
    final value = _textController.value;
    // Wait until IME composition (e.g. Zhuyin / handwriting) settles before dispatching live text.
    if (value.composing.isValid && !value.composing.isCollapsed) {
      return;
    }

    // Keep cursor placed after the invisible sentinel when tapping an empty live editor
    // so pressing soft-keyboard Backspace always deletes the sentinel.
    if (value.text == kLiveBackspaceSentinel &&
        value.selection.isCollapsed &&
        value.selection.baseOffset == 0) {
      _armLiveSentinel();
      return;
    }

    final evaluation = evaluateLiveInputChange(
      previousCommitted: _lastLiveCommittedText,
      rawCurrentText: value.text,
    );
    _lastLiveCommittedText = evaluation.nextCommitted;
    if (evaluation.shouldRearmSentinel) {
      _armLiveSentinel();
    }
    if (evaluation.delta.isEmpty) {
      return;
    }
    _liveDispatchChain = _liveDispatchChain
        .then((_) => _dispatchLiveDelta(evaluation.delta))
        .catchError((Object _) {
          // Keep dispatch chain alive even if an individual send fails.
        });
  }

  Future<void> _dispatchLiveDelta(LiveInputDelta delta) async {
    if (widget.connectionManager.snapshot.pairedPc == null) {
      return;
    }
    if (delta.backspaceCount > 0) {
      var remaining = delta.backspaceCount;
      while (remaining > 0) {
        final batch = remaining > 50 ? 50 : remaining;
        await widget.connectionManager.sendKeyAction(
          KeyActionType.backspace,
          repeat: batch,
        );
        remaining -= batch;
      }
    }
    if (delta.insertedText.isNotEmpty) {
      final runes = delta.insertedText.runes.toList();
      for (
        var offset = 0;
        offset < runes.length;
        offset += kMaxTextCommitLength
      ) {
        final end = (offset + kMaxTextCommitLength < runes.length)
            ? offset + kMaxTextCommitLength
            : runes.length;
        final chunk = String.fromCharCodes(runes.sublist(offset, end));
        await widget.connectionManager.sendText(
          chunk,
          mode: _commitMode,
          appendEnter: false,
        );
      }
    }
  }

  Future<void> _switchInputMode(InputMode next) async {
    if (_inputMode == next) {
      return;
    }
    final cleanText = stripLiveSentinel(_textController.text);
    setState(() {
      _inputMode = next;
      _lastLiveCommittedText = cleanText;
      _suppressLiveListener = true;
      if (next == InputMode.live) {
        final armedText = cleanText.isEmpty
            ? kLiveBackspaceSentinel
            : '$kLiveBackspaceSentinel$cleanText';
        _textController.value = TextEditingValue(
          text: armedText,
          selection: TextSelection.collapsed(offset: armedText.length),
        );
      } else {
        _textController.value = TextEditingValue(
          text: cleanText,
          selection: TextSelection.collapsed(offset: cleanText.length),
        );
      }
      _suppressLiveListener = false;
    });
    await widget.storageService.saveInputMode(next);
  }

  Future<void> _toggleCommitMode() async {
    final next = _commitMode == TextCommitMode.clipboardPaste
        ? TextCommitMode.unicode
        : TextCommitMode.clipboardPaste;
    setState(() {
      _commitMode = next;
    });
    await widget.storageService.saveTextCommitMode(next);
    _showToast(
      next == TextCommitMode.clipboardPaste
          ? '已切換為剪貼簿安全貼上模式'
          : '已切換為 Unicode 直接輸入模式',
    );
  }

  Future<void> _sendDraft({required bool appendEnter}) async {
    final text = _textController.text;
    if (text.isEmpty) {
      _showToast('請先輸入要送出的文字');
      return;
    }
    if (widget.connectionManager.snapshot.pairedPc == null) {
      _showToast('尚未配對電腦，請先點擊右上角掃碼配對');
      return;
    }

    await _sendText(
      text,
      appendEnter: appendEnter,
      clearInput: true,
    );
  }

  Future<void> _sendText(
    String text, {
    required bool appendEnter,
    required bool clearInput,
  }) async {
    if (text.runes.length > kMaxTextCommitLength) {
      _showToast('單次傳送上限為 $kMaxTextCommitLength 字元，請分段送出');
      return;
    }
    await widget.connectionManager.sendText(
      text,
      mode: _commitMode,
      appendEnter: appendEnter,
    );
    if (!mounted) {
      return;
    }
    if (clearInput) {
      setState(() {
        _suppressLiveListener = true;
        _textController.clear();
        _lastLiveCommittedText = '';
        _suppressLiveListener = false;
      });
    }
  }

  Future<void> _sendKey(KeyActionType key) async {
    if (widget.connectionManager.snapshot.pairedPc == null) {
      _showToast('尚未配對電腦');
      return;
    }
    await widget.connectionManager.sendKeyAction(key);
  }

  Future<void> _pushClipboardToPc() async {
    if (widget.connectionManager.snapshot.pairedPc == null) {
      _showToast('尚未配對電腦');
      return;
    }
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text ?? '';
    if (text.isEmpty) {
      _showToast('手機剪貼簿目前沒有純文字內容');
      return;
    }
    if (text.runes.length > kMaxClipboardPushLength) {
      _showToast('剪貼簿文字超過上限（$kMaxClipboardPushLength 字元）');
      return;
    }
    await widget.connectionManager.sendClipboardPush(text);
    _showToast('已將剪貼簿文字直送至電腦');
  }

  void _clearEditor() {
    _suppressLiveListener = true;
    _lastLiveCommittedText = '';
    if (_inputMode == InputMode.live) {
      _textController.value = const TextEditingValue(
        text: kLiveBackspaceSentinel,
        selection: TextSelection.collapsed(offset: 1),
      );
    } else {
      _textController.clear();
    }
    _suppressLiveListener = false;
  }

  Future<void> _openPairingPage() async {
    final result = await Navigator.of(context).push<PairedPc>(
      MaterialPageRoute<PairedPc>(
        builder: (_) => const PairingPage(),
      ),
    );
    if (result == null) {
      return;
    }
    await widget.storageService.savePairedPc(result);
    await widget.connectionManager.setPairedPc(result, autoConnect: true);
    if (_backgroundMonitorEnabled) {
      await widget.backgroundMonitor.start(widget.connectionManager.snapshot);
    }
    if (mounted) {
      _showToast('已配對「${result.pcName}」，正在建立連線');
    }
  }

  Future<void> _handleThemePreferenceChanged(AppThemePreference next) async {
    if (widget.onThemePreferenceChanged != null) {
      await widget.onThemePreferenceChanged!(next);
    } else {
      await widget.storageService.saveThemePreference(next);
    }
  }

  Future<void> _toggleThemePreference() async {
    final next = widget.themePreference == AppThemePreference.dark
        ? AppThemePreference.light
        : AppThemePreference.dark;
    await _handleThemePreferenceChanged(next);
  }

  Future<void> _openSettingsPage() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => SettingsPage(
          connectionManager: widget.connectionManager,
          backgroundMonitorEnabled: _backgroundMonitorEnabled,
          textCommitMode: _commitMode,
          showShortcutPanel: _showShortcutPanel,
          themePreference: widget.themePreference,
          onThemePreferenceChanged: _handleThemePreferenceChanged,
          onBackgroundMonitorChanged: (enabled) async {
            await widget.storageService.saveBackgroundMonitorEnabled(enabled);
            await widget.backgroundMonitor.setEnabled(
              enabled,
              currentSnapshot: widget.connectionManager.snapshot,
            );
            if (mounted) {
              setState(() {
                _backgroundMonitorEnabled = enabled;
              });
            }
          },
          onChannelPreferenceChanged: (pref) async {
            await widget.storageService.saveChannelPreference(pref);
            await widget.connectionManager.setChannelPreference(pref);
          },
          onTextCommitModeChanged: (mode) async {
            await widget.storageService.saveTextCommitMode(mode);
            if (mounted) {
              setState(() {
                _commitMode = mode;
              });
            }
          },
          onShowShortcutPanelChanged: (visible) async {
            await widget.storageService.saveShowShortcutPanel(visible);
            if (mounted) {
              setState(() {
                _showShortcutPanel = visible;
              });
            }
          },
          onClearPairing: () async {
            await widget.storageService.clearPairedPc();
            await widget.storageService.saveLastKnownPcReceiveDir(null);
            await widget.connectionManager.setPairedPc(
              null,
              autoConnect: false,
            );
            await widget.backgroundMonitor.syncWithSnapshot(
              widget.connectionManager.snapshot,
            );
          },
          updateService: widget.updateService,
          transferService: _effectiveTransferService,
          lastKnownPcReceiveDir:
              widget.storageService.loadLastKnownPcReceiveDir(),
        ),
      ),
    );
  }

  Future<void> _openUpdateDialog(UpdateReleaseInfo release) async {
    final service = widget.updateService;
    if (service == null) {
      return;
    }
    await showUpdateDialog(
      context,
      updateService: service,
      release: release,
    );
  }

  void _showToast(String message) {
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String _formatErrorHint(ConnectionSnapshot snapshot) {
    final code = snapshot.lastErrorCode;
    if (code == null) {
      return '';
    }
    final detailUpper = (snapshot.lastErrorDetail ?? '').toUpperCase();
    switch (code) {
      case 'UIPI_DENIED':
        return 'Windows UIPI 權限限制：電腦前景視窗為系統管理員權限，請以系統管理員身分執行 PC 端或切換視窗。';
      case 'inject_failed':
        if (detailUpper.contains('UIPI')) {
          return 'Windows UIPI 權限限制：電腦前景視窗為系統管理員權限，請以系統管理員身分執行 PC 端或切換視窗。';
        }
        return '文字或按鍵注入失敗，請確認電腦前景視窗可接受輸入。';
      case 'clipboard_failed':
        return '電腦端剪貼簿寫入失敗，請確認剪貼簿未被其他程式鎖定。';
      case 'invalid_token':
      case 'auth_required':
      case 'invalid_auth_payload':
      case 'AUTH_REJECTED':
      case 'AUTH_FAILED':
        return '驗證權杖無效或已遭撤銷，已停止自動重連，請重新掃碼配對電腦。';
      case 'internal_auth_error':
        return '電腦端驗證發生內部錯誤，請稍後重試或重新配對。';
      case 'HEARTBEAT_TIMEOUT':
        return '連線心跳逾時，正在自動重試或切換通道。';
      case 'QUEUE_OVERFLOW':
        return '待送訊息佇列已達上限，部分最舊未送出訊息已略過。';
      case 'DELIVERY_TIMEOUT':
        return '部分訊息重試多次仍未收到電腦確認，已逾時略過。';
      default:
        return '連線尚未建立，請確認電腦端程式已啟動（USB 或同一區域網）。';
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final isDarkTheme = widget.themePreference == AppThemePreference.dark;
    final listenables = <Listenable>[
      widget.connectionManager,
      _effectiveTransferService,
      if (widget.updateService != null) widget.updateService!,
    ];
    final Listenable listenable = Listenable.merge(listenables);

    return AnimatedBuilder(
      animation: listenable,
      builder: (context, _) {
        final snapshot = widget.connectionManager.snapshot;
        final showNotice =
            !snapshot.isConnected || snapshot.lastErrorCode != null;
        final updateService = widget.updateService;
        final updateRelease = (updateService != null &&
                updateService.shouldShowHomeBanner)
            ? updateService.lastResult?.release
            : null;
        final transferBadgeCount =
            _effectiveTransferService.activeOrPendingBadgeCount;

        return Scaffold(
          backgroundColor: palette.background,
          appBar: AppBar(
            titleSpacing: 16,
            title: Row(
              children: <Widget>[
                ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.asset(
                    'assets/icon/logo.png',
                    width: 28,
                    height: 28,
                    fit: BoxFit.cover,
                    errorBuilder: (context, error, stackTrace) {
                      return Container(
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(
                          color: palette.surfaceAlt,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Icon(
                          Icons.keyboard_alt_rounded,
                          size: 18,
                          color: palette.accent,
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(width: 10),
                const Text(
                  'phoneTyping',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.3,
                  ),
                ),
              ],
            ),
            actions: <Widget>[
              IconButton(
                key: const Key('toggle_theme_button'),
                tooltip: isDarkTheme ? '切換淺色模式' : '切換深色模式',
                onPressed: _toggleThemePreference,
                icon: Icon(
                  isDarkTheme
                      ? Icons.light_mode_rounded
                      : Icons.dark_mode_rounded,
                ),
              ),
              IconButton(
                key: const Key('open_pairing_button'),
                tooltip: '掃碼配對',
                onPressed: _openPairingPage,
                icon: const Icon(Icons.qr_code_scanner_rounded),
              ),
              IconButton(
                key: const Key('open_settings_button'),
                tooltip: '設定',
                onPressed: _openSettingsPage,
                icon: const Icon(Icons.settings_rounded),
              ),
              const SizedBox(width: 4),
            ],
          ),
          body: SafeArea(
            child: _selectedTabIndex == 0
                ? ListView(
                    padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
                    children: <Widget>[
                      if (updateRelease != null) ...<Widget>[
                        _buildUpdateBanner(palette, updateRelease),
                        const SizedBox(height: 10),
                      ],
                      _buildStatusCapsule(palette, snapshot),
                      if (showNotice) ...<Widget>[
                        const SizedBox(height: 10),
                        _buildStatusNotice(palette, snapshot),
                      ],
                      const SizedBox(height: 14),
                      _buildInputCard(palette),
                      if (_showShortcutPanel) ...<Widget>[
                        const SizedBox(height: 14),
                        _buildShortcutPanel(palette),
                      ],
                    ],
                  )
                : TransferPage(
                    connectionManager: widget.connectionManager,
                    transferService: _effectiveTransferService,
                  ),
          ),
          bottomNavigationBar: _buildBottomNavBar(
            palette: palette,
            transferBadgeCount: transferBadgeCount,
          ),
        );
      },
    );
  }

  Widget _buildBottomNavBar({
    required AppPalette palette,
    required int transferBadgeCount,
  }) {
    return Container(
      key: const Key('home_bottom_nav'),
      decoration: BoxDecoration(
        color: palette.surface,
        border: Border(top: BorderSide(color: palette.border)),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: <Widget>[
              Expanded(
                child: _buildNavTabButton(
                  key: const Key('nav_tab_input'),
                  palette: palette,
                  icon: Icons.keyboard_alt_rounded,
                  label: '輸入',
                  selected: _selectedTabIndex == 0,
                  badgeCount: 0,
                  onTap: () {
                    if (_selectedTabIndex != 0) {
                      setState(() {
                        _selectedTabIndex = 0;
                      });
                    }
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _buildNavTabButton(
                  key: const Key('nav_tab_transfer'),
                  palette: palette,
                  icon: Icons.swap_horiz_rounded,
                  label: '傳檔',
                  selected: _selectedTabIndex == 1,
                  badgeCount: transferBadgeCount,
                  onTap: () {
                    if (_selectedTabIndex != 1) {
                      setState(() {
                        _selectedTabIndex = 1;
                      });
                    }
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNavTabButton({
    required Key key,
    required AppPalette palette,
    required IconData icon,
    required String label,
    required bool selected,
    required int badgeCount,
    required VoidCallback onTap,
  }) {
    final fgColor = selected
        ? (palette.isDark ? palette.accent : palette.accentSecondary)
        : palette.textMuted;
    final bgColor = selected
        ? palette.accent.withValues(alpha: palette.isDark ? 0.18 : 0.13)
        : Colors.transparent;

    return Material(
      color: bgColor,
      borderRadius: BorderRadius.circular(11),
      child: InkWell(
        key: key,
        borderRadius: BorderRadius.circular(11),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(icon, size: 18, color: fgColor),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: fgColor,
                ),
              ),
              if (badgeCount > 0) ...<Widget>[
                const SizedBox(width: 6),
                Container(
                  key: const Key('nav_transfer_badge'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 1.5,
                  ),
                  decoration: BoxDecoration(
                    color: palette.accent,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '$badgeCount',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: palette.onAccent,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildUpdateBanner(AppPalette palette, UpdateReleaseInfo release) {
    final accentTextColor = palette.isDark
        ? palette.accent
        : palette.accentSecondary;

    return Container(
      key: const Key('update_available_banner'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: palette.accent.withValues(alpha: palette.isDark ? 0.14 : 0.11),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: palette.accent.withValues(alpha: palette.isDark ? 0.5 : 0.4),
        ),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            Icons.system_update_alt_rounded,
            size: 18,
            color: accentTextColor,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '發現新版本 ${release.version.displayTag}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: palette.textPrimary,
              ),
            ),
          ),
          const SizedBox(width: 6),
          FilledButton.tonal(
            key: const Key('view_update_button'),
            autofocus: false,
            style: FilledButton.styleFrom(
              backgroundColor: palette.accent.withValues(alpha: 0.18),
              foregroundColor: accentTextColor,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: () => _openUpdateDialog(release),
            child: const Text('查看更新', style: TextStyle(fontSize: 12)),
          ),
          const SizedBox(width: 2),
          IconButton(
            key: const Key('dismiss_update_banner_button'),
            autofocus: false,
            tooltip: '稍後再說',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 30, minHeight: 30),
            onPressed: () {
              widget.updateService?.dismissBannerForSession();
            },
            icon: Icon(
              Icons.close_rounded,
              size: 17,
              color: palette.textMuted,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusCapsule(AppPalette palette, ConnectionSnapshot snapshot) {
    final bool connected = snapshot.isConnected;
    final Color statusColor;
    final String statusLabel;

    if (snapshot.status == ConnectionStateStatus.unpaired) {
      statusColor = palette.textMuted;
      statusLabel = '未配對';
    } else if (connected) {
      final isUsb = snapshot.activeChannel == ConnectionChannel.usb;
      statusColor = isUsb ? palette.usbGreen : palette.wifiBlue;
      statusLabel = isUsb ? 'USB 已連線' : 'Wi-Fi 已連線';
    } else if (snapshot.status == ConnectionStateStatus.connecting ||
        snapshot.status == ConnectionStateStatus.reconnecting) {
      statusColor = palette.warning;
      statusLabel = '重連中';
    } else {
      statusColor = palette.error;
      statusLabel = '未連線';
    }

    final nextChannel = snapshot.activeChannel == ConnectionChannel.usb
        ? ConnectionChannel.wifi
        : ConnectionChannel.usb;
    final accentTextColor = palette.isDark
        ? palette.accent
        : palette.accentSecondary;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(28),
        border: Border.all(color: palette.border),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              color: statusColor,
              shape: BoxShape.circle,
              boxShadow: <BoxShadow>[
                BoxShadow(
                  color: statusColor.withValues(
                    alpha: palette.isDark ? 0.55 : 0.35,
                  ),
                  blurRadius: 8,
                  spreadRadius: 1,
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Text(
            statusLabel,
            style: TextStyle(
              color: statusColor,
              fontSize: 13,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (snapshot.pairedPc != null) ...<Widget>[
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '· ${snapshot.pairedPc!.pcName}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: palette.textMuted,
                  fontSize: 12.5,
                ),
              ),
            ),
          ] else
            const Spacer(),
          if (connected && snapshot.rttMs != null) ...<Widget>[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: palette.surfaceAlt,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: palette.border),
              ),
              child: Text(
                '${snapshot.rttMs} ms',
                style: TextStyle(
                  color: palette.textMuted,
                  fontSize: 11,
                  fontFamily: 'monospace',
                ),
              ),
            ),
          ],
          if (snapshot.pendingCount > 0) ...<Widget>[
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: palette.warning.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: palette.warning.withValues(alpha: 0.5),
                ),
              ),
              child: Text(
                '待送 ${snapshot.pendingCount}',
                style: TextStyle(
                  color: palette.warning,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
          if (snapshot.pairedPc != null) ...<Widget>[
            const SizedBox(width: 4),
            _buildCompactIconAction(
              palette: palette,
              tooltip: nextChannel == ConnectionChannel.usb
                  ? '切換至 USB'
                  : '切換至 Wi-Fi',
              icon: nextChannel == ConnectionChannel.usb
                  ? Icons.usb_rounded
                  : Icons.wifi_rounded,
              onPressed: () {
                unawaited(widget.connectionManager.switchChannel(nextChannel));
              },
            ),
            const SizedBox(width: 2),
            _buildCompactIconAction(
              palette: palette,
              tooltip: '立即重連',
              icon: Icons.refresh_rounded,
              onPressed: () {
                unawaited(widget.connectionManager.reconnectNow());
              },
            ),
          ] else
            FilledButton.tonal(
              style: FilledButton.styleFrom(
                backgroundColor: palette.accent.withValues(alpha: 0.16),
                foregroundColor: accentTextColor,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: _openPairingPage,
              child: const Text('配對', style: TextStyle(fontSize: 12.5)),
            ),
        ],
      ),
    );
  }

  Widget _buildCompactIconAction({
    required AppPalette palette,
    required String tooltip,
    required IconData icon,
    required VoidCallback onPressed,
  }) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: onPressed,
        child: Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: palette.surfaceAlt,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: palette.border),
          ),
          child: Icon(icon, size: 16, color: palette.textPrimary),
        ),
      ),
    );
  }

  Widget _buildStatusNotice(AppPalette palette, ConnectionSnapshot snapshot) {
    final bool isConnectedWarning =
        snapshot.isConnected && snapshot.lastErrorCode != null;
    final String message;
    if (snapshot.status == ConnectionStateStatus.unpaired) {
      message = '尚未配對電腦：請點擊右上角掃碼圖示掃描電腦端 QR Code，或手動輸入連線資訊。';
    } else {
      final errorHint = _formatErrorHint(snapshot);
      message = errorHint.isNotEmpty
          ? errorHint
          : '目前尚未連線，輸入的內容會自動暫存並於連線恢復後補送。';
    }

    final Color accentColor = isConnectedWarning
        ? palette.warning
        : (snapshot.lastErrorCode != null ? palette.error : palette.accent);

    return Container(
      key: const Key('status_notice_banner'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: accentColor.withValues(alpha: palette.isDark ? 0.12 : 0.10),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: accentColor.withValues(alpha: palette.isDark ? 0.55 : 0.45),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            isConnectedWarning
                ? Icons.warning_amber_rounded
                : Icons.info_outline_rounded,
            size: 18,
            color: accentColor,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 12.5,
                color: palette.textPrimary,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInputCard(AppPalette palette) {
    final isDraft = _inputMode == InputMode.draft;
    final isClipboardPaste = _commitMode == TextCommitMode.clipboardPaste;

    return Card(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: palette.border),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                _buildInputModeToggle(palette),
                const Spacer(),
                Tooltip(
                  message: isClipboardPaste
                      ? '剪貼簿安全貼上模式：已開啟（點擊切換回 Unicode）'
                      : '剪貼簿安全貼上模式：已關閉（點擊啟用）',
                  child: InkWell(
                    key: const Key('toggle_commit_mode_button'),
                    borderRadius: BorderRadius.circular(10),
                    onTap: _toggleCommitMode,
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 7,
                      ),
                      decoration: BoxDecoration(
                        color: isClipboardPaste
                            ? palette.accentSecondary.withValues(
                                alpha: palette.isDark ? 0.22 : 0.14,
                              )
                            : palette.surfaceAlt,
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: isClipboardPaste
                              ? palette.accentSecondary.withValues(
                                  alpha: palette.isDark ? 1.0 : 0.65,
                                )
                              : palette.border,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(
                            Icons.content_paste_rounded,
                            size: 16,
                            color: isClipboardPaste
                                ? palette.accentSecondaryForeground
                                : palette.textMuted,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            isClipboardPaste ? '貼上模式' : 'Unicode',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: isClipboardPaste
                                  ? palette.accentSecondaryForeground
                                  : palette.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Stack(
              children: <Widget>[
                TextField(
                  key: const Key('typing_input_field'),
                  controller: _textController,
                  minLines: 5,
                  maxLines: 10,
                  keyboardType: TextInputType.multiline,
                  textInputAction: TextInputAction.newline,
                  style: TextStyle(
                    fontSize: 16,
                    height: 1.5,
                    color: palette.textPrimary,
                  ),
                  decoration: InputDecoration(
                    contentPadding: const EdgeInsets.all(14),
                    hintText: isDraft
                        ? '使用注音、手寫或語音輸入，確認後點擊「送出」...'
                        : null,
                  ),
                ),
                if (!isDraft)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: ValueListenableBuilder<TextEditingValue>(
                        valueListenable: _textController,
                        builder: (context, value, _) {
                          if (stripLiveSentinel(value.text).isNotEmpty) {
                            return const SizedBox.shrink();
                          }
                          return Padding(
                            padding: const EdgeInsets.all(14),
                            child: Text(
                              '即時同步模式：選字確認後自動輸入，空白時按鍵盤清除鍵亦可刪除電腦字元...',
                              style: TextStyle(
                                fontSize: 16,
                                height: 1.5,
                                color: palette.textMuted,
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 12),
            if (isDraft)
              Row(
                children: <Widget>[
                  OutlinedButton(
                    key: const Key('clear_input_button'),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: palette.textMuted,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 12,
                      ),
                      minimumSize: Size.zero,
                    ),
                    onPressed: _clearEditor,
                    child: const Text('清空'),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.tonalIcon(
                      key: const Key('send_enter_button'),
                      style: FilledButton.styleFrom(
                        backgroundColor: palette.surfaceAlt,
                        foregroundColor: palette.textPrimary,
                        side: BorderSide(color: palette.border),
                        padding: const EdgeInsets.symmetric(vertical: 12),
                      ),
                      onPressed: () => _sendDraft(appendEnter: true),
                      icon: const Icon(Icons.keyboard_return_rounded, size: 18),
                      label: const Text('換行送出'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: FilledButton.icon(
                      key: const Key('send_text_button'),
                      style: FilledButton.styleFrom(
                        backgroundColor: palette.accent,
                        foregroundColor: palette.onAccent,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                      ),
                      onPressed: () => _sendDraft(appendEnter: false),
                      icon: const Icon(Icons.send_rounded, size: 18),
                      label: const Text('送出'),
                    ),
                  ),
                ],
              )
            else
              Row(
                children: <Widget>[
                  Icon(
                    Icons.bolt_rounded,
                    size: 16,
                    color: palette.accent,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '選字確認後將自動同步輸入至電腦',
                      style: TextStyle(
                        fontSize: 12.5,
                        color: palette.textMuted,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    key: const Key('clear_input_button'),
                    onPressed: _clearEditor,
                    icon: const Icon(Icons.clear_rounded, size: 17),
                    label: const Text('清空'),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildInputModeToggle(AppPalette palette) {
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: palette.isDark ? palette.inputFill : palette.surfaceAlt,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: palette.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          _buildModeSegment(
            palette: palette,
            mode: InputMode.draft,
            icon: Icons.edit_note_rounded,
            label: '草稿',
          ),
          const SizedBox(width: 3),
          _buildModeSegment(
            palette: palette,
            mode: InputMode.live,
            icon: Icons.bolt_rounded,
            label: '即時',
          ),
        ],
      ),
    );
  }

  Widget _buildModeSegment({
    required AppPalette palette,
    required InputMode mode,
    required IconData icon,
    required String label,
  }) {
    final selected = _inputMode == mode;
    final selectedFg = palette.isDark
        ? palette.accent
        : palette.accentSecondary;
    final selectedBg = palette.isDark
        ? palette.accent.withValues(alpha: 0.18)
        : palette.surface;

    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () => unawaited(_switchInputMode(mode)),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? selectedBg : Colors.transparent,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: selected
                ? palette.accent.withValues(alpha: 0.6)
                : Colors.transparent,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              icon,
              size: 16,
              color: selected ? selectedFg : palette.textMuted,
            ),
            const SizedBox(width: 5),
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                color: selected ? selectedFg : palette.textMuted,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildShortcutPanel(AppPalette palette) {
    final actionAccent = palette.isDark
        ? palette.accent
        : palette.accentSecondary;

    return Card(
      key: const Key('shortcut_panel'),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(
                  Icons.keyboard_command_key_rounded,
                  size: 17,
                  color: palette.accent,
                ),
                const SizedBox(width: 7),
                const Text(
                  '控制鍵與快捷鍵',
                  style: TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 13.5,
                  ),
                ),
                const Spacer(),
                InkWell(
                  key: const Key('toggle_extended_keys_button'),
                  borderRadius: BorderRadius.circular(8),
                  onTap: () {
                    setState(() {
                      _showExtendedKeys = !_showExtendedKeys;
                    });
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 4,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Text(
                          _showExtendedKeys ? '收合方向鍵' : '方向與功能鍵',
                          style: TextStyle(
                            fontSize: 12,
                            color: actionAccent,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                        const SizedBox(width: 2),
                        Icon(
                          _showExtendedKeys
                              ? Icons.expand_less_rounded
                              : Icons.expand_more_rounded,
                          size: 18,
                          color: actionAccent,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                _buildShortcutButton(
                  palette: palette,
                  key: const Key('key_enter'),
                  icon: Icons.keyboard_return_rounded,
                  label: 'Enter',
                  onPressed: () => _sendKey(KeyActionType.enter),
                ),
                _buildShortcutButton(
                  palette: palette,
                  key: const Key('key_backspace'),
                  icon: Icons.backspace_outlined,
                  label: 'Backspace',
                  onPressed: () => _sendKey(KeyActionType.backspace),
                ),
                _buildShortcutButton(
                  palette: palette,
                  key: const Key('key_clipboard_push'),
                  icon: Icons.content_paste_go_rounded,
                  label: '剪貼簿直送',
                  highlight: true,
                  onPressed: _pushClipboardToPc,
                ),
                _buildShortcutButton(
                  palette: palette,
                  key: const Key('key_ctrl_z'),
                  label: 'Ctrl+Z',
                  onPressed: () => _sendKey(KeyActionType.ctrlZ),
                ),
                _buildShortcutButton(
                  palette: palette,
                  key: const Key('key_ctrl_a'),
                  label: 'Ctrl+A',
                  onPressed: () => _sendKey(KeyActionType.ctrlA),
                ),
                _buildShortcutButton(
                  palette: palette,
                  key: const Key('key_ctrl_c'),
                  label: 'Ctrl+C',
                  onPressed: () => _sendKey(KeyActionType.ctrlC),
                ),
                _buildShortcutButton(
                  palette: palette,
                  key: const Key('key_ctrl_v'),
                  label: 'Ctrl+V',
                  onPressed: () => _sendKey(KeyActionType.ctrlV),
                ),
              ],
            ),
            if (_showExtendedKeys) ...<Widget>[
              const Divider(height: 22),
              Text(
                '方向鍵與功能鍵',
                style: TextStyle(
                  fontSize: 12,
                  color: palette.textMuted,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  _buildShortcutButton(
                    palette: palette,
                    key: const Key('key_tab'),
                    icon: Icons.keyboard_tab_rounded,
                    label: 'Tab',
                    onPressed: () => _sendKey(KeyActionType.tab),
                  ),
                  _buildShortcutButton(
                    palette: palette,
                    key: const Key('key_esc'),
                    label: 'Esc',
                    onPressed: () => _sendKey(KeyActionType.esc),
                  ),
                  _buildShortcutButton(
                    palette: palette,
                    key: const Key('key_arrow_up'),
                    icon: Icons.arrow_upward_rounded,
                    label: '上',
                    onPressed: () => _sendKey(KeyActionType.arrowUp),
                  ),
                  _buildShortcutButton(
                    palette: palette,
                    key: const Key('key_arrow_down'),
                    icon: Icons.arrow_downward_rounded,
                    label: '下',
                    onPressed: () => _sendKey(KeyActionType.arrowDown),
                  ),
                  _buildShortcutButton(
                    palette: palette,
                    key: const Key('key_arrow_left'),
                    icon: Icons.arrow_back_rounded,
                    label: '左',
                    onPressed: () => _sendKey(KeyActionType.arrowLeft),
                  ),
                  _buildShortcutButton(
                    palette: palette,
                    key: const Key('key_arrow_right'),
                    icon: Icons.arrow_forward_rounded,
                    label: '右',
                    onPressed: () => _sendKey(KeyActionType.arrowRight),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildShortcutButton({
    required AppPalette palette,
    Key? key,
    IconData? icon,
    required String label,
    required VoidCallback onPressed,
    bool highlight = false,
  }) {
    return Material(
      key: key,
      color: highlight
          ? palette.accentSecondary.withValues(
              alpha: palette.isDark ? 0.20 : 0.14,
            )
          : palette.surfaceAlt,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(
          color: highlight
              ? palette.accentSecondary.withValues(
                  alpha: palette.isDark ? 0.65 : 0.55,
                )
              : palette.border,
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onPressed,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              if (icon != null) ...<Widget>[
                Icon(
                  icon,
                  size: 15,
                  color: highlight
                      ? palette.accentSecondaryForeground
                      : palette.accent,
                ),
                const SizedBox(width: 5),
              ],
              Text(
                label,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: highlight ? FontWeight.w600 : FontWeight.w500,
                  color: highlight
                      ? palette.accentSecondaryForeground
                      : palette.textPrimary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
