import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../../core/connection_manager.dart';
import '../../core/models.dart';
import '../../core/storage_service.dart';
import '../../service/background_monitor.dart';
import '../pairing/pairing_page.dart';
import '../settings/settings_page.dart';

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
 * Primary typing interface supporting draft confirmation mode, live sync mode, and quick actions.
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
  });

  final StorageService storageService;
  final ConnectionManager connectionManager;
  final BackgroundMonitor backgroundMonitor;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final TextEditingController _textController = TextEditingController();
  late InputMode _inputMode;
  late TextCommitMode _commitMode;
  late bool _backgroundMonitorEnabled;
  late List<SendHistoryItem> _history;
  String _lastLiveCommittedText = '';
  bool _suppressLiveListener = false;
  Future<void> _liveDispatchChain = Future<void>.value();

  @override
  void initState() {
    super.initState();
    _inputMode = widget.storageService.loadInputMode();
    _commitMode = widget.storageService.loadTextCommitMode();
    _backgroundMonitorEnabled = widget.storageService
        .loadBackgroundMonitorEnabled();
    _history = widget.storageService.loadHistory();
    _textController.addListener(_onTextControllerChanged);
    widget.connectionManager.addListener(_onConnectionChanged);
  }

  @override
  void dispose() {
    _textController.removeListener(_onTextControllerChanged);
    widget.connectionManager.removeListener(_onConnectionChanged);
    _textController.dispose();
    super.dispose();
  }

  void _onConnectionChanged() {
    unawaited(
      widget.backgroundMonitor.syncWithSnapshot(
        widget.connectionManager.snapshot,
      ),
    );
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

    final currentText = value.text;
    final delta = computeLiveInputDelta(_lastLiveCommittedText, currentText);
    if (delta.isEmpty) {
      return;
    }
    _lastLiveCommittedText = currentText;
    _liveDispatchChain = _liveDispatchChain
        .then((_) => _dispatchLiveDelta(delta))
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
      for (var offset = 0; offset < runes.length; offset += kMaxTextCommitLength) {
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
    setState(() {
      _inputMode = next;
      _lastLiveCommittedText = _textController.text;
    });
    await widget.storageService.saveInputMode(next);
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

    await _sendTextWithHistory(
      text,
      appendEnter: appendEnter,
      clearInput: true,
    );
  }

  Future<void> _sendTextWithHistory(
    String text, {
    required bool appendEnter,
    required bool clearInput,
  }) async {
    if (text.runes.length > kMaxTextCommitLength) {
      _showToast('單次傳送上限為 $kMaxTextCommitLength 字元，請分段送出');
      return;
    }
    final msgId = await widget.connectionManager.sendText(
      text,
      mode: _commitMode,
      appendEnter: appendEnter,
    );
    final updatedHistory = await widget.storageService.addHistoryItem(
      SendHistoryItem(
        id: msgId,
        text: text,
        timestampMs: DateTime.now().millisecondsSinceEpoch,
        appendEnter: appendEnter,
        mode: _commitMode,
      ),
    );
    if (!mounted) {
      return;
    }
    setState(() {
      _history = updatedHistory;
      if (clearInput) {
        _suppressLiveListener = true;
        _textController.clear();
        _lastLiveCommittedText = '';
        _suppressLiveListener = false;
      }
    });
  }

  Future<void> _sendKey(KeyActionType key) async {
    if (widget.connectionManager.snapshot.pairedPc == null) {
      _showToast('尚未配對電腦');
      return;
    }
    await widget.connectionManager.sendKeyAction(key);
  }

  Future<void> _resendLastHistory() async {
    if (_history.isEmpty) {
      _showToast('目前沒有可重送的歷史紀錄');
      return;
    }
    if (widget.connectionManager.snapshot.pairedPc == null) {
      _showToast('尚未配對電腦');
      return;
    }
    final latest = _history.first;
    await _sendTextWithHistory(
      latest.text,
      appendEnter: latest.appendEnter,
      clearInput: false,
    );
    _showToast('已重新送出上一筆內容');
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
    _textController.clear();
    _lastLiveCommittedText = '';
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

  Future<void> _openSettingsPage() async {
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => SettingsPage(
          connectionManager: widget.connectionManager,
          backgroundMonitorEnabled: _backgroundMonitorEnabled,
          textCommitMode: _commitMode,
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
          onClearPairing: () async {
            await widget.storageService.clearPairedPc();
            await widget.connectionManager.setPairedPc(
              null,
              autoConnect: false,
            );
            await widget.backgroundMonitor.syncWithSnapshot(
              widget.connectionManager.snapshot,
            );
          },
        ),
      ),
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
    return AnimatedBuilder(
      animation: widget.connectionManager,
      builder: (context, _) {
        final snapshot = widget.connectionManager.snapshot;
        final showNotice =
            !snapshot.isConnected || snapshot.lastErrorCode != null;
        return Scaffold(
          appBar: AppBar(
            title: const Text('phoneTyping'),
            actions: <Widget>[
              IconButton(
                tooltip: '掃碼配對',
                onPressed: _openPairingPage,
                icon: const Icon(Icons.qr_code_scanner),
              ),
              IconButton(
                tooltip: '設定',
                onPressed: _openSettingsPage,
                icon: const Icon(Icons.settings),
              ),
            ],
          ),
          body: SafeArea(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 24),
              children: <Widget>[
                _buildStatusBar(snapshot),
                if (showNotice) ...<Widget>[
                  const SizedBox(height: 8),
                  _buildStatusNotice(snapshot),
                ],
                const SizedBox(height: 12),
                _buildModeSelector(),
                const SizedBox(height: 12),
                _buildInputCard(snapshot),
                const SizedBox(height: 12),
                _buildControlKeysCard(),
                const SizedBox(height: 12),
                _buildHistoryCard(),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildStatusBar(ConnectionSnapshot snapshot) {
    final bool connected = snapshot.isConnected;
    final Color statusColor;
    final String statusText;
    final String channelBadge;

    if (snapshot.status == ConnectionStateStatus.unpaired) {
      statusColor = const Color(0xFF9DA7B3);
      statusText = '尚未配對電腦';
      channelBadge = '未配對';
    } else if (connected) {
      statusColor = const Color(0xFF3FB950);
      statusText = snapshot.pairedPc?.pcName ?? '已連線';
      channelBadge = snapshot.activeChannel == ConnectionChannel.usb
          ? 'USB'
          : 'Wi-Fi';
    } else if (snapshot.status == ConnectionStateStatus.connecting ||
        snapshot.status == ConnectionStateStatus.reconnecting) {
      statusColor = const Color(0xFFD29922);
      statusText = '連線偵測中...';
      channelBadge = '重連中';
    } else {
      statusColor = const Color(0xFFF85149);
      statusText = '已斷線';
      channelBadge = '離線';
    }

    final nextChannel = snapshot.activeChannel == ConnectionChannel.usb
        ? ConnectionChannel.wifi
        : ConnectionChannel.usb;

    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          children: <Widget>[
            Container(
              width: 10,
              height: 10,
              decoration: BoxDecoration(
                color: statusColor,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: statusColor.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: statusColor.withValues(alpha: 0.5)),
              ),
              child: Text(
                channelBadge,
                style: TextStyle(
                  color: statusColor,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    statusText,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  Row(
                    children: <Widget>[
                      if (connected && snapshot.rttMs != null)
                        Text(
                          '延遲 ${snapshot.rttMs} ms',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFF9DA7B3),
                          ),
                        ),
                      if (snapshot.pendingCount > 0) ...<Widget>[
                        if (connected && snapshot.rttMs != null)
                          const SizedBox(width: 8),
                        Text(
                          '待送 ${snapshot.pendingCount} 筆',
                          style: const TextStyle(
                            fontSize: 12,
                            color: Color(0xFFD29922),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            if (snapshot.pairedPc != null) ...<Widget>[
              IconButton(
                tooltip: nextChannel == ConnectionChannel.usb
                    ? '切換至 USB'
                    : '切換至 Wi-Fi',
                onPressed: () {
                  unawaited(widget.connectionManager.switchChannel(nextChannel));
                },
                icon: Icon(
                  nextChannel == ConnectionChannel.usb
                      ? Icons.usb
                      : Icons.wifi,
                  size: 20,
                ),
              ),
              IconButton(
                tooltip: '立即重連',
                onPressed: () {
                  unawaited(widget.connectionManager.reconnectNow());
                },
                icon: const Icon(Icons.refresh, size: 20),
              ),
            ] else
              FilledButton.tonal(
                onPressed: _openPairingPage,
                child: const Text('配對'),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatusNotice(ConnectionSnapshot snapshot) {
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

    return Container(
      key: const Key('status_notice_banner'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: isConnectedWarning
            ? const Color(0xFF33230F)
            : const Color(0xFF1C222B),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: isConnectedWarning
              ? const Color(0xFFD29922)
              : const Color(0xFF30363D),
        ),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            isConnectedWarning ? Icons.warning_amber_rounded : Icons.info_outline,
            size: 18,
            color: isConnectedWarning
                ? const Color(0xFFD29922)
                : const Color(0xFF58A6FF),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: const TextStyle(fontSize: 12.5, color: Color(0xFFC9D1D9)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildModeSelector() {
    return SegmentedButton<InputMode>(
      segments: const <ButtonSegment<InputMode>>[
        ButtonSegment<InputMode>(
          value: InputMode.draft,
          icon: Icon(Icons.edit_note),
          label: Text('草稿確認'),
        ),
        ButtonSegment<InputMode>(
          value: InputMode.live,
          icon: Icon(Icons.bolt),
          label: Text('即時同步'),
        ),
      ],
      selected: <InputMode>{_inputMode},
      onSelectionChanged: (selection) {
        if (selection.isNotEmpty) {
          unawaited(_switchInputMode(selection.first));
        }
      },
    );
  }

  Widget _buildInputCard(ConnectionSnapshot snapshot) {
    final isDraft = _inputMode == InputMode.draft;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            TextField(
              key: const Key('typing_input_field'),
              controller: _textController,
              minLines: 4,
              maxLines: 8,
              keyboardType: TextInputType.multiline,
              textInputAction: TextInputAction.newline,
              decoration: InputDecoration(
                hintText: isDraft
                    ? '使用注音、手寫或語音輸入文字，確認無誤後點擊「送出」...'
                    : '即時同步模式：選字確認後自動同步至電腦前景視窗...',
                border: const OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                Expanded(
                  child: Row(
                    children: <Widget>[
                      Switch(
                        value: _commitMode == TextCommitMode.clipboardPaste,
                        onChanged: (useClipboard) async {
                          final next = useClipboard
                              ? TextCommitMode.clipboardPaste
                              : TextCommitMode.unicode;
                          setState(() {
                            _commitMode = next;
                          });
                          await widget.storageService.saveTextCommitMode(next);
                        },
                      ),
                      const Flexible(
                        child: Text(
                          '剪貼簿安全貼上模式',
                          style: TextStyle(fontSize: 13),
                        ),
                      ),
                    ],
                  ),
                ),
                TextButton.icon(
                  onPressed: _clearEditor,
                  icon: const Icon(Icons.clear, size: 18),
                  label: const Text('清空'),
                ),
              ],
            ),
            if (isDraft) ...<Widget>[
              const SizedBox(height: 8),
              Row(
                children: <Widget>[
                  Expanded(
                    child: FilledButton.icon(
                      key: const Key('send_text_button'),
                      onPressed: () => _sendDraft(appendEnter: false),
                      icon: const Icon(Icons.send),
                      label: const Text('送出'),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.tonalIcon(
                      key: const Key('send_enter_button'),
                      onPressed: () => _sendDraft(appendEnter: true),
                      icon: const Icon(Icons.keyboard_return),
                      label: const Text('送出並換行'),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildControlKeysCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Text(
              '控制鍵與快捷鍵',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                ActionChip(
                  avatar: const Icon(Icons.keyboard_return, size: 18),
                  label: const Text('Enter'),
                  onPressed: () => _sendKey(KeyActionType.enter),
                ),
                ActionChip(
                  avatar: const Icon(Icons.backspace_outlined, size: 18),
                  label: const Text('Backspace'),
                  onPressed: () => _sendKey(KeyActionType.backspace),
                ),
                ActionChip(
                  avatar: const Icon(Icons.history, size: 18),
                  label: const Text('重送上一筆'),
                  onPressed: _resendLastHistory,
                ),
                ActionChip(
                  avatar: const Icon(Icons.content_paste_go, size: 18),
                  label: const Text('剪貼簿直送'),
                  onPressed: _pushClipboardToPc,
                ),
                ActionChip(
                  label: const Text('復原 Ctrl+Z'),
                  onPressed: () => _sendKey(KeyActionType.ctrlZ),
                ),
                ActionChip(
                  label: const Text('全選 Ctrl+A'),
                  onPressed: () => _sendKey(KeyActionType.ctrlA),
                ),
                ActionChip(
                  label: const Text('複製 Ctrl+C'),
                  onPressed: () => _sendKey(KeyActionType.ctrlC),
                ),
                ActionChip(
                  label: const Text('貼上 Ctrl+V'),
                  onPressed: () => _sendKey(KeyActionType.ctrlV),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHistoryCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: <Widget>[
                const Text(
                  '最近發送紀錄',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                if (_history.isNotEmpty)
                  TextButton(
                    onPressed: () async {
                      await widget.storageService.clearHistory();
                      if (mounted) {
                        setState(() {
                          _history = const <SendHistoryItem>[];
                        });
                      }
                    },
                    child: const Text('清除紀錄'),
                  ),
              ],
            ),
            if (_history.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 10),
                child: Text(
                  '尚無發送紀錄，送出文字後會保留於此以便快速重送。',
                  style: TextStyle(color: Color(0xFF9DA7B3), fontSize: 13),
                ),
              )
            else
              ListView.separated(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: _history.length > 8 ? 8 : _history.length,
                separatorBuilder: (context, index) => const Divider(height: 1),
                itemBuilder: (context, index) {
                  final item = _history[index];
                  return ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      item.text,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      item.appendEnter ? '附帶換行・點擊帶回草稿' : '點擊帶回草稿',
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: Color(0xFF9DA7B3),
                      ),
                    ),
                    onTap: () {
                      _suppressLiveListener = true;
                      _textController.text = item.text;
                      _textController.selection = TextSelection.collapsed(
                        offset: item.text.length,
                      );
                      _lastLiveCommittedText = item.text;
                      _suppressLiveListener = false;
                    },
                    trailing: IconButton(
                      tooltip: '直接重送',
                      icon: const Icon(Icons.send, size: 18),
                      onPressed: () {
                        if (widget.connectionManager.snapshot.pairedPc ==
                            null) {
                          _showToast('尚未配對電腦');
                          return;
                        }
                        unawaited(
                          _sendTextWithHistory(
                            item.text,
                            appendEnter: item.appendEnter,
                            clearInput: false,
                          ),
                        );
                      },
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }
}
