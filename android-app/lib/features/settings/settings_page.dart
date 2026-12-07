import 'package:material_ui/material_ui.dart';

import '../../core/connection_manager.dart';
import '../../core/models.dart';

/**
 * Settings screen managing paired PC metadata, channel policy, background monitor, and commit mode.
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
    required this.onBackgroundMonitorChanged,
    required this.onChannelPreferenceChanged,
    required this.onTextCommitModeChanged,
    required this.onClearPairing,
  });

  final ConnectionManager connectionManager;
  final bool backgroundMonitorEnabled;
  final TextCommitMode textCommitMode;
  final Future<void> Function(bool enabled) onBackgroundMonitorChanged;
  final Future<void> Function(ChannelPreference preference)
  onChannelPreferenceChanged;
  final Future<void> Function(TextCommitMode mode) onTextCommitModeChanged;
  final Future<void> Function() onClearPairing;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late bool _backgroundEnabled;
  late TextCommitMode _commitMode;

  @override
  void initState() {
    super.initState();
    _backgroundEnabled = widget.backgroundMonitorEnabled;
    _commitMode = widget.textCommitMode;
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
                backgroundColor: const Color(0xFFDA3633),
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
            title: const Text('設定'),
          ),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: <Widget>[
              _buildPairedPcCard(pc, snapshot),
              const SizedBox(height: 16),
              _buildConnectionSettingsCard(snapshot.channelPreference),
              const SizedBox(height: 16),
              _buildInjectionModeCard(),
              const SizedBox(height: 16),
              _buildBatteryGuideCard(),
              if (pc != null) ...<Widget>[
                const SizedBox(height: 20),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFFF85149),
                    side: const BorderSide(color: Color(0xFFF85149)),
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  onPressed: _confirmClearPairing,
                  icon: const Icon(Icons.link_off),
                  label: const Text('清除目前電腦配對'),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildPairedPcCard(PairedPc? pc, ConnectionSnapshot snapshot) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Text(
              '目前配對電腦',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 10),
            if (pc == null)
              const Text(
                '尚未配對任何電腦，請返回首頁點擊右上角掃碼配對。',
                style: TextStyle(color: Color(0xFF9DA7B3)),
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
            ],
          ],
        ),
      ),
    );
  }

  Widget _infoRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 128,
            child: Text(
              label,
              style: const TextStyle(color: Color(0xFF9DA7B3)),
            ),
          ),
          Expanded(
            child: SelectableText(
              value,
              style: const TextStyle(fontFamily: 'monospace'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildConnectionSettingsCard(ChannelPreference preference) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Text(
              '連線與背景常駐',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('背景常駐偵測'),
              subtitle: const Text('透過前景服務低干擾通知維持連線偵測，點擊通知可快速開啟輸入介面。'),
              value: _backgroundEnabled,
              onChanged: (value) async {
                setState(() {
                  _backgroundEnabled = value;
                });
                await widget.onBackgroundMonitorChanged(value);
              },
            ),
            const Divider(),
            const SizedBox(height: 6),
            const Text(
              '連線通道偏好',
              style: TextStyle(fontWeight: FontWeight.w500),
            ),
            const SizedBox(height: 8),
            SegmentedButton<ChannelPreference>(
              segments: const <ButtonSegment<ChannelPreference>>[
                ButtonSegment<ChannelPreference>(
                  value: ChannelPreference.auto,
                  label: Text('USB 優先切 Wi-Fi'),
                ),
                ButtonSegment<ChannelPreference>(
                  value: ChannelPreference.usbOnly,
                  label: Text('僅 USB'),
                ),
                ButtonSegment<ChannelPreference>(
                  value: ChannelPreference.wifiOnly,
                  label: Text('僅 Wi-Fi'),
                ),
              ],
              selected: <ChannelPreference>{preference},
              onSelectionChanged: (selection) async {
                if (selection.isNotEmpty) {
                  await widget.onChannelPreferenceChanged(selection.first);
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInjectionModeCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Text(
              '文字注入模式',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            SegmentedButton<TextCommitMode>(
              segments: const <ButtonSegment<TextCommitMode>>[
                ButtonSegment<TextCommitMode>(
                  value: TextCommitMode.unicode,
                  label: Text('Unicode 直接輸入'),
                ),
                ButtonSegment<TextCommitMode>(
                  value: TextCommitMode.clipboardPaste,
                  label: Text('剪貼簿安全備援'),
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
            const SizedBox(height: 8),
            const Text(
              '一般建議使用「Unicode 直接輸入」，支援中文與 Emoji；長文章或特殊編輯器可切換為「剪貼簿安全備援」。',
              style: TextStyle(color: Color(0xFF9DA7B3), fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBatteryGuideCard() {
    return const Card(
      child: Padding(
        padding: EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(Icons.battery_saver, size: 20, color: Color(0xFF58A6FF)),
                SizedBox(width: 8),
                Text(
                  '電池最佳化建議',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                ),
              ],
            ),
            SizedBox(height: 8),
            Text(
              '若切換至背景數分鐘後遭到系統中斷連線，請前往 Android「設定 → 應用程式 → phoneTyping → 電池」，改設為「不受限制」，即可避免背景常駐服務被省電策略休眠。',
              style: TextStyle(color: Color(0xFF9DA7B3), fontSize: 13),
            ),
          ],
        ),
      ),
    );
  }
}
