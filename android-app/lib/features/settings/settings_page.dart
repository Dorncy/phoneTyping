import 'package:material_ui/material_ui.dart';

import '../../core/app_theme.dart';
import '../../core/connection_manager.dart';
import '../../core/models.dart';
import '../../core/transfer_service.dart';
import '../../core/update_service.dart';
import '../update/update_dialog.dart';

/**
 * Settings screen managing appearance theme, interface preferences, connection policies, and paired PC security actions.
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
    this.themePreference = AppThemePreference.light,
    this.onThemePreferenceChanged,
    required this.onBackgroundMonitorChanged,
    required this.onChannelPreferenceChanged,
    required this.onTextCommitModeChanged,
    required this.onShowShortcutPanelChanged,
    required this.onClearPairing,
    this.updateService,
    this.transferService,
    this.allowReceiveFromPc,
    this.confirmBeforeReceiveFromPc,
    this.onAllowReceiveFromPcChanged,
    this.onConfirmBeforeReceiveFromPcChanged,
    this.lastKnownPcReceiveDir,
  });

  final ConnectionManager connectionManager;
  final bool backgroundMonitorEnabled;
  final TextCommitMode textCommitMode;
  final bool showShortcutPanel;
  final AppThemePreference themePreference;
  final Future<void> Function(AppThemePreference preference)?
  onThemePreferenceChanged;
  final Future<void> Function(bool enabled) onBackgroundMonitorChanged;
  final Future<void> Function(ChannelPreference preference)
  onChannelPreferenceChanged;
  final Future<void> Function(TextCommitMode mode) onTextCommitModeChanged;
  final Future<void> Function(bool visible) onShowShortcutPanelChanged;
  final Future<void> Function() onClearPairing;
  final UpdateService? updateService;
  final TransferService? transferService;
  final bool? allowReceiveFromPc;
  final bool? confirmBeforeReceiveFromPc;
  final Future<void> Function(bool enabled)? onAllowReceiveFromPcChanged;
  final Future<void> Function(bool enabled)? onConfirmBeforeReceiveFromPcChanged;
  final String? lastKnownPcReceiveDir;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late bool _backgroundEnabled;
  late TextCommitMode _commitMode;
  late bool _showShortcutPanel;
  late AppThemePreference _themePreference;
  late bool _allowReceiveFromPc;
  late bool _confirmBeforeReceiveFromPc;

  @override
  void initState() {
    super.initState();
    _backgroundEnabled = widget.backgroundMonitorEnabled;
    _commitMode = widget.textCommitMode;
    _showShortcutPanel = widget.showShortcutPanel;
    _themePreference = widget.themePreference;
    _allowReceiveFromPc =
        widget.transferService?.allowReceiveFromPc ??
        widget.allowReceiveFromPc ??
        widget.connectionManager.allowReceiveFromPc;
    _confirmBeforeReceiveFromPc =
        widget.transferService?.confirmBeforeReceiveFromPc ??
        widget.confirmBeforeReceiveFromPc ??
        true;
  }

  @override
  void didUpdateWidget(covariant SettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.themePreference != widget.themePreference) {
      _themePreference = widget.themePreference;
    }
  }

  Future<void> _confirmClearPairing() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final palette = AppPalette.of(dialogContext);
        return AlertDialog(
          title: const Text('清除配對資料'),
          content: const Text(
            '確定要移除目前配對的電腦憑證與權杖嗎？移除後需重新掃碼或手動輸入才能再次連線。',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: palette.error,
                foregroundColor: Colors.white,
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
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

  Future<void> _handleCheckForUpdate() async {
    final service = widget.updateService;
    if (service == null || service.isChecking) {
      return;
    }
    final result = await service.checkForUpdate(force: true);
    if (!mounted) {
      return;
    }
    if (result.status == UpdateCheckStatus.upToDate) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('目前已是最新版本')));
    } else if (result.status == UpdateCheckStatus.throttled) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('剛剛已檢查過更新，請稍後再試')));
    } else if (result.status == UpdateCheckStatus.error) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(result.errorMessage ?? '檢查更新失敗，請稍後再試')),
        );
    }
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

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final listenables = <Listenable>[
      widget.connectionManager,
      if (widget.updateService != null) widget.updateService!,
      if (widget.transferService != null) widget.transferService!,
    ];
    final Listenable listenable = listenables.length == 1
        ? listenables.first
        : Listenable.merge(listenables);

    return AnimatedBuilder(
      animation: listenable,
      builder: (context, _) {
        final snapshot = widget.connectionManager.snapshot;
        final pc = snapshot.pairedPc;

        return Scaffold(
          backgroundColor: palette.background,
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
                _buildSectionHeader(palette, '外觀與介面', Icons.tune_rounded),
                const SizedBox(height: 8),
                _buildAppearanceAndInterfaceCard(palette),
                const SizedBox(height: 20),
                _buildSectionHeader(
                  palette,
                  '媒體與檔案傳輸',
                  Icons.swap_horiz_rounded,
                ),
                const SizedBox(height: 8),
                _buildMediaTransferCard(palette),
                const SizedBox(height: 20),
                _buildSectionHeader(palette, '連線與常駐', Icons.sensors_rounded),
                const SizedBox(height: 8),
                _buildConnectionCard(palette, snapshot.channelPreference),
                const SizedBox(height: 20),
                _buildSectionHeader(
                  palette,
                  '配對電腦與安全',
                  Icons.verified_user_outlined,
                ),
                const SizedBox(height: 8),
                _buildPairedPcSecurityCard(palette, pc, snapshot),
                const SizedBox(height: 20),
                _buildSectionHeader(
                  palette,
                  '軟體更新',
                  Icons.system_update_rounded,
                ),
                const SizedBox(height: 8),
                _buildSoftwareUpdateCard(palette),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildSectionHeader(AppPalette palette, String title, IconData icon) {
    final headerColor = palette.isDark
        ? palette.accent
        : palette.accentSecondary;
    return Row(
      children: <Widget>[
        Icon(icon, size: 17, color: headerColor),
        const SizedBox(width: 8),
        Text(
          title,
          style: TextStyle(
            fontSize: 13.5,
            fontWeight: FontWeight.w600,
            color: headerColor,
            letterSpacing: 0.4,
          ),
        ),
      ],
    );
  }

  Widget _buildAppearanceAndInterfaceCard(AppPalette palette) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            const Text(
              '外觀主題',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<AppThemePreference>(
                key: const Key('theme_mode_selector'),
                showSelectedIcon: false,
                segments: const <ButtonSegment<AppThemePreference>>[
                  ButtonSegment<AppThemePreference>(
                    value: AppThemePreference.light,
                    icon: Icon(Icons.light_mode_rounded, size: 16),
                    label: Text(
                      '淺色（米色）',
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                  ButtonSegment<AppThemePreference>(
                    value: AppThemePreference.dark,
                    icon: Icon(Icons.dark_mode_rounded, size: 16),
                    label: Text(
                      '深色（極光）',
                      maxLines: 1,
                      softWrap: false,
                    ),
                  ),
                ],
                selected: <AppThemePreference>{_themePreference},
                onSelectionChanged: (selection) async {
                  if (selection.isNotEmpty) {
                    final next = selection.first;
                    setState(() {
                      _themePreference = next;
                    });
                    await widget.onThemePreferenceChanged?.call(next);
                  }
                },
              ),
            ),
            const Divider(height: 24),
            SwitchListTile(
              key: const Key('toggle_shortcut_panel'),
              contentPadding: EdgeInsets.zero,
              title: const Text(
                '顯示控制鍵與快捷鍵',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(
                '於首頁顯示 Enter、Backspace、剪貼簿直送、Ctrl 組合鍵與方向鍵面板。',
                style: TextStyle(
                  fontSize: 12.5,
                  color: palette.textMuted,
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
            Text(
              '一般建議使用「Unicode 直接輸入」，支援中文與 Emoji；長文章或特殊編輯器可切換為「剪貼簿安全備援」。',
              style: TextStyle(
                color: palette.textMuted,
                fontSize: 12,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMediaTransferCard(AppPalette palette) {
    final allowReceive =
        widget.transferService?.allowReceiveFromPc ?? _allowReceiveFromPc;
    final confirmBeforeReceive =
        widget.transferService?.confirmBeforeReceiveFromPc ??
        _confirmBeforeReceiveFromPc;

    final liveDir = widget.connectionManager.syncedPcReceiveDir;
    final lastKnownDir =
        widget.connectionManager.lastKnownPcReceiveDir ??
        widget.lastKnownPcReceiveDir;

    final String pcReceiveDirDisplay;
    if (liveDir != null && liveDir.isNotEmpty) {
      pcReceiveDirDisplay = liveDir;
    } else if (lastKnownDir != null && lastKnownDir.isNotEmpty) {
      pcReceiveDirDisplay = '$lastKnownDir (上次同步)';
    } else {
      pcReceiveDirDisplay = '尚未連線電腦（連線後自動同步顯示）';
    }

    return Card(
      key: const Key('media_transfer_settings_card'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SwitchListTile(
              key: const Key('toggle_allow_receive_from_pc'),
              contentPadding: EdgeInsets.zero,
              title: const Text(
                '允許接收來自電腦的檔案',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
              subtitle: Text(
                '預設關閉；開啟後才接受已配對電腦傳送媒體或檔案。',
                style: TextStyle(
                  fontSize: 12.5,
                  color: palette.textMuted,
                ),
              ),
              value: allowReceive,
              onChanged: (value) async {
                setState(() {
                  _allowReceiveFromPc = value;
                });
                if (widget.transferService != null) {
                  await widget.transferService!.setAllowReceiveFromPc(value);
                } else {
                  await widget.connectionManager.setAllowReceiveFromPc(value);
                }
                await widget.onAllowReceiveFromPcChanged?.call(value);
              },
            ),
            const Divider(height: 20),
            Opacity(
              opacity: allowReceive ? 1.0 : 0.48,
              child: SwitchListTile(
                key: const Key('toggle_confirm_before_receive'),
                contentPadding: EdgeInsets.zero,
                title: const Text(
                  '收到電腦檔案時先詢問確認',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  '預設開啟；關閉後將於核對 SHA-256 後自動下載儲存。',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: palette.textMuted,
                  ),
                ),
                value: confirmBeforeReceive,
                onChanged: allowReceive
                    ? (value) async {
                        setState(() {
                          _confirmBeforeReceiveFromPc = value;
                        });
                        if (widget.transferService != null) {
                          await widget.transferService!
                              .setConfirmBeforeReceiveFromPc(value);
                        }
                        await widget.onConfirmBeforeReceiveFromPcChanged?.call(
                          value,
                        );
                      }
                    : null,
              ),
            ),
            const SizedBox(height: 12),
            Container(
              key: const Key('pc_receive_dir_box'),
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: palette.surfaceAlt,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: palette.border),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    '電腦端目前接收儲存位置',
                    style: TextStyle(
                      fontSize: 12,
                      color: palette.textMuted,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    pcReceiveDirDisplay,
                    key: const Key('pc_receive_dir_value'),
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      color: palette.textPrimary,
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

  Widget _buildConnectionCard(
    AppPalette palette,
    ChannelPreference preference,
  ) {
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
              subtitle: Text(
                '透過前景服務低干擾通知維持連線偵測，點擊通知可快速返回輸入介面。',
                style: TextStyle(
                  fontSize: 12.5,
                  color: palette.textMuted,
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
                color: palette.surfaceAlt,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: palette.border),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(
                    Icons.battery_saver_rounded,
                    size: 18,
                    color: palette.accent,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '電池最佳化建議：若切至背景數分鐘後被系統中斷，請到 Android「設定 → 應用程式 → phoneTyping → 電池」改設為「不受限制」。',
                      style: TextStyle(
                        color: palette.textMuted,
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

  Widget _buildPairedPcSecurityCard(
    AppPalette palette,
    PairedPc? pc,
    ConnectionSnapshot snapshot,
  ) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (pc == null)
              Row(
                children: <Widget>[
                  Icon(
                    Icons.desktop_access_disabled_rounded,
                    size: 20,
                    color: palette.textMuted,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '尚未配對任何電腦，請返回首頁點擊右上角掃碼圖示完成配對。',
                      style: TextStyle(
                        color: palette.textMuted,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
              )
            else ...<Widget>[
              _infoRow(palette, '電腦名稱', pc.pcName),
              _infoRow(palette, '裝置 ID', pc.deviceId),
              _infoRow(
                palette,
                '最新連線 IP',
                snapshot.activeHost ??
                    pc.lastConnectedIp ??
                    (pc.ips.isNotEmpty ? pc.ips.first : '僅 USB'),
              ),
              _infoRow(palette, '連接埠', '${pc.port}'),
              _infoRow(palette, '憑證指紋（前 12 碼）', pc.shortFingerprint),
              const Divider(height: 24),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: palette.error,
                    side: BorderSide(
                      color: palette.error.withValues(alpha: 0.7),
                    ),
                    backgroundColor: palette.error.withValues(alpha: 0.08),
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

  Widget _buildSoftwareUpdateCard(AppPalette palette) {
    final service = widget.updateService;
    final currentVersionTag =
        service?.currentVersionTag ?? 'v$kFallbackCurrentVersion';
    final isChecking = service?.isChecking ?? false;
    final lastResult = service?.lastResult;
    final availableRelease =
        lastResult?.status == UpdateCheckStatus.updateAvailable
        ? lastResult?.release
        : null;

    final String statusText;
    final Color statusColor;
    if (isChecking) {
      statusText = '正在向 GitHub 檢查最新版本...';
      statusColor = palette.textMuted;
    } else if (availableRelease != null) {
      statusText = '發現新版本 ${availableRelease.version.displayTag}';
      statusColor = palette.accent;
    } else if (lastResult?.status == UpdateCheckStatus.upToDate) {
      statusText = '目前已是最新版本';
      statusColor = palette.usbGreen;
    } else if (lastResult?.status == UpdateCheckStatus.throttled) {
      statusText = '剛剛已檢查過更新';
      statusColor = palette.textMuted;
    } else if (lastResult?.status == UpdateCheckStatus.error) {
      statusText = lastResult?.errorMessage ?? '檢查更新失敗，請稍後再試。';
      statusColor = palette.error;
    } else {
      statusText = '點擊下方按鈕檢查是否有可用更新';
      statusColor = palette.textMuted;
    }

    return Card(
      key: const Key('software_update_card'),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            _infoRow(palette, '目前版本', currentVersionTag),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  SizedBox(
                    width: 126,
                    child: Text(
                      '更新狀態',
                      style: TextStyle(
                        color: palette.textMuted,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  Expanded(
                    child: Text(
                      statusText,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: availableRelease != null
                            ? FontWeight.w600
                            : FontWeight.normal,
                        color: statusColor,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 24),
            Row(
              children: <Widget>[
                Expanded(
                  child: OutlinedButton.icon(
                    key: const Key('check_update_button'),
                    onPressed: (service == null || isChecking)
                        ? null
                        : _handleCheckForUpdate,
                    icon: isChecking
                        ? SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: palette.accent,
                            ),
                          )
                        : const Icon(Icons.refresh_rounded, size: 18),
                    label: Text(isChecking ? '檢查中...' : '檢查更新'),
                  ),
                ),
                if (availableRelease != null) ...<Widget>[
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.icon(
                      key: const Key('settings_install_update_button'),
                      onPressed: () => _openUpdateDialog(availableRelease),
                      icon: const Icon(Icons.download_rounded, size: 18),
                      label: const Text('立即更新'),
                    ),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _infoRow(AppPalette palette, String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(
            width: 126,
            child: Text(
              label,
              style: TextStyle(
                color: palette.textMuted,
                fontSize: 13,
              ),
            ),
          ),
          Expanded(
            child: SelectableText(
              value,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 13,
                color: palette.textPrimary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
