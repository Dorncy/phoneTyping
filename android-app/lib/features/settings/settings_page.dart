import 'package:material_ui/material_ui.dart';

import '../../core/connection_manager.dart';
import '../../core/models.dart';
import '../../main.dart';

/**
 * Settings screen managing interface preferences, connection policies, and paired PC security actions.
 */
class SettingsPage extends StatefulWidget {
  /**
   * Creates a SettingsPage bound to the active connection manager and settings callbacks.
   */
  const SettingsPage({
    super.key,
    required this.connectionManager,
    required this.backgroundMonitorEnabled,
    required this.textCommitMode,
    required this.showShortcutPanel,
    required this.onBackgroundMonitorChanged,
    required this.onChannelPreferenceChanged,
    required this.onTextCommitModeChanged,
    required this.onShowShortcutPanelChanged,
    required this.onClearPairing,
  });

  final ConnectionManager connectionManager;
  final bool backgroundMonitorEnabled;
  final TextCommitMode textCommitMode;
  final bool showShortcutPanel;
  final Future<void> Function(bool enabled) onBackgroundMonitorChanged;
  final Future<void> Function(ChannelPreference preference)
  onChannelPreferenceChanged;
  final Future<void> Function(TextCommitMode mode) onTextCommitModeChanged;
  final Future<void> Function(bool visible) onShowShortcutPanelChanged;
  final Future<void> Function() onClearPairing;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late bool _backgroundEnabled;
  late TextCommitMode _commitMode;
  late bool _showShortcutPanel;

  @override
  void initState() {
    super.initState();
    _backgroundEnabled = widget.backgroundMonitorEnabled;
    _commitMode = widget.textCommitMode;
    _showShortcutPanel = widget.showShortcutPanel;
  }

  Future<void> _confirmClearPairing() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('清除配對資料'),
          content: const Text(
            '確定要移除目前配對的電腦憑證與權杖嗎？移除後需重新掃碼或手動輸入才能再次連線。',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: MidnightPalette.error,
                foregroundColor: Colors.white,
              ),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('確定清除'),
            ),
          ],
        );
      },
    );

    if (confirmed == true) {
      await widget.onClearPairing();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('已清除配對資料')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.connectionManager,
      builder: (context, _) {
        final snapshot = widget.connectionManager.snapshot;
        final pc = snapshot.pairedPc;

        return Scaffold(
          appBar: AppBar(
            title: const Text(
              '設定',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
          body: SafeArea(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
              children: <Widget>[
                _buildSectionHeader('介面與輸入', Icons.tune_rounded),
                const SizedBox(height: 8),
                _buildInterfaceAndInputCard(),
                const SizedBox(height: 20),
                _buildSectionHeader('連線與常駐', Icons.sensors_rounded),
                const SizedBox(height: 8),
                _buildConnectionCard(snapshot.channelPreference),
                const SizedBox(height: 20),
                _buildSectionHeader('配對電腦與安全', Icons.verified_user_outlined),
                const SizedBox(height: 8),
                _buildPairedPcSecurityCard(pc, snapshot),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildSectionHeader(String title, IconData icon) {
    return Row(
      children: <Widget>[
        Icon(icon, size: 17, color: MidnightPalette.accent),
        const SizedBox(width: 8),
        Text(
          title,
          style: const TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w600,
            color: MidnightPalette.accent,
            letterSpacing: 0.4,
          ),
        ),
      ],
    );
  }

  Widget _buildInterfaceAndInputCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SwitchListTile(
              key: const Key('toggle_shortcut_panel'),
              contentPadding: EdgeInsets.zero,
              title: const Text(
                '顯示控制鍵與快捷鍵',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: const Text(
                '於首頁顯示 Enter、Backspace、剪貼簿直送、Ctrl 組合鍵與方向鍵面板。',
                style: TextStyle(
                  fontSize: 12.5,
                  color: MidnightPalette.textMuted,
                ),
              ),
              value: _showShortcutPanel,
              onChanged: (value) async {
                setState(() {
                  _showShortcutPanel = value;
                });
                await widget.onShowShortcutPanelChanged(value);
              },
            ),
            const Divider(height: 24),
            const Text(
              '預設文字注入模式',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<TextCommitMode>(
                segments: const <ButtonSegment<TextCommitMode>>[
                  ButtonSegment<TextCommitMode>(
                    value: TextCommitMode.unicode,
                    label: Text('Unicode', maxLines: 1, softWrap: false),
                  ),
                  ButtonSegment<TextCommitMode>(
                    value: TextCommitMode.clipboardPaste,
                    label: Text('剪貼簿', maxLines: 1, softWrap: false),
                  ),
                ],
                selected: <TextCommitMode>{_commitMode},
                onSelectionChanged: (selection) async {
                  if (selection.isNotEmpty) {
                    final next = selection.first;
                    setState(() {
                      _commitMode = next;
                    });
                    await widget.onTextCommitModeChanged(next);
                  }
                },
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              '一般建議使用「Unicode 直接輸入」，支援中文與 Emoji；長文章或特殊編輯器可切換為「剪貼簿安全備援」。',
              style: TextStyle(
                color: MidnightPalette.textMuted,
                fontSize: 12,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildConnectionCard(ChannelPreference preference) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text(
                '背景常駐偵測',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: const Text(
                '透過前景服務低干擾通知維持連線偵測，點擊通知可快速返回輸入介面。',
                style: TextStyle(
                  fontSize: 12.5,
                  color: MidnightPalette.textMuted,
                ),
              ),
              value: _backgroundEnabled,
              onChanged: (value) async {
                setState(() {
                  _backgroundEnabled = value;
                });
                await widget.onBackgroundMonitorChanged(value);
              },
            ),
            const Divider(height: 24),
            const Text(
              '連線通道偏好',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<ChannelPreference>(
                segments: const <ButtonSegment<ChannelPreference>>[
                  ButtonSegment<ChannelPreference>(
                    value: ChannelPreference.auto,
                    label: Text('自動', maxLines: 1, softWrap: false),
                  ),
                  ButtonSegment<ChannelPreference>(
                    value: ChannelPreference.usbOnly,
                    label: Text('僅 USB', maxLines: 1, softWrap: false),
                  ),
                  ButtonSegment<ChannelPreference>(
                    value: ChannelPreference.wifiOnly,
                    label: Text('僅 Wi-Fi', maxLines: 1, softWrap: false),
                  ),
                ],
                selected: <ChannelPreference>{preference},
                onSelectionChanged: (selection) async {
                  if (selection.isNotEmpty) {
                    await widget.onChannelPreferenceChanged(selection.first);
                  }
                },
              ),
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: MidnightPalette.surfaceAlt,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: MidnightPalette.border),
              ),
              child: const Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(
                    Icons.battery_saver_rounded,
                    size: 18,
                    color: MidnightPalette.accent,
                  ),
                  SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '電池最佳化建議：若切至背景數分鐘後被系統中斷，請到 Android「設定 → 應用程式 → phoneTyping → 電池」改設為「不受限制」。',
                      style: TextStyle(
                        color: MidnightPalette.textMuted,
                        fontSize: 12.2,
                        height: 1.45,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPairedPcSecurityCard(PairedPc? pc, ConnectionSnapshot snapshot) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (pc == null)
              const Row(
                children: <Widget>[
                  Icon(
                    Icons.desktop_access_disabled_rounded,
                    size: 20,
                    color: MidnightPalette.textMuted,
                  ),
                  SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '尚未配對任何電腦，請返回首頁點擊右上角掃碼圖示完成配對。',
                      style: TextStyle(
                        color: MidnightPalette.textMuted,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
              )
            else ...<Widget>[
              _infoRow('電腦名稱', pc.pcName),
              _infoRow('裝置 ID', pc.deviceId),
              _infoRow(
                '最新連線 IP',
                snapshot.activeHost ??
                    pc.lastConnectedIp ??
                    (pc.ips.isNotEmpty ? pc.ips.first : '僅 USB'),
              ),
              _infoRow('連接埠', '${pc.port}'),
              _infoRow('憑證指紋（前 12 碼）', pc.shortFingerprint),
              const Divider(height: 24),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: MidnightPalette.error,
                    side: BorderSide(
                      color: MidnightPalette.error.withValues(alpha: 0.7),
                    ),
                    backgroundColor: MidnightPalette.error.withValues(
                      alpha: 0.08,
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 13),
                  ),
                  onPressed: _confirmClearPairing,
                  icon: const Icon(Icons.link_off_rounded, size: 19),
                  label: const Text('清除目前電腦配對'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _infoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 126,
            child: Text(
              label,
              style: const TextStyle(
                color: MidnightPalette.textMuted,
                fontSize: 13,
              ),
            ),
          ),
          Expanded(
            child: SelectableText(
              value,
              style: const TextStyle(
                fontFamily: 'monospace',
                fontSize: 13,
                color: MidnightPalette.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
