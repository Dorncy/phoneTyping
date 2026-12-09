import 'package:material_ui/material_ui.dart';

import '../../core/app_theme.dart';
import '../../core/update_service.dart';

enum _UpdateInstallStage {
  idle,
  preparing,
  needsPermission,
  downloading,
  verifying,
  launchingInstaller,
  error,
}

/**
 * Displays the modal update dialog for reviewing release notes, downloading, verifying SHA-256, and installing.
 */
Future<void> showUpdateDialog(
  BuildContext context, {
  required UpdateService updateService,
  required UpdateReleaseInfo release,
}) {
  return showDialog<void>(
    context: context,
    barrierDismissible: true,
    builder: (dialogContext) {
      return UpdateDialog(
        updateService: updateService,
        release: release,
      );
    },
  );
}

/**
 * Modal dialog guiding the user through viewing release notes, permission checks, verified download, and APK install.
 */
class UpdateDialog extends StatefulWidget {
  /**
   * Creates an UpdateDialog bound to the given UpdateService and target release metadata.
   */
  const UpdateDialog({
    super.key,
    required this.updateService,
    required this.release,
  });

  final UpdateService updateService;
  final UpdateReleaseInfo release;

  @override
  State<UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<UpdateDialog> {
  _UpdateInstallStage _stage = _UpdateInstallStage.idle;
  double _progress = 0.0;
  String? _errorMessage;
  String? _verifiedApkPath;
  UpdateCancelToken? _cancelToken;

  bool get _isBusy =>
      _stage == _UpdateInstallStage.preparing ||
      _stage == _UpdateInstallStage.downloading ||
      _stage == _UpdateInstallStage.verifying ||
      _stage == _UpdateInstallStage.launchingInstaller;

  @override
  void dispose() {
    _cancelToken?.cancel();
    super.dispose();
  }

  void _cancelActiveDownload() {
    _cancelToken?.cancel();
  }

  Future<void> _startUpdateFlow() async {
    if (_isBusy) {
      return;
    }

    final cancelToken = UpdateCancelToken();
    _cancelToken = cancelToken;
    setState(() {
      _stage = _UpdateInstallStage.preparing;
      _errorMessage = null;
    });

    final canInstall = await widget.updateService.canRequestPackageInstalls();
    if (!mounted) {
      return;
    }
    if (cancelToken.isCancelled) {
      setState(() {
        _stage = _UpdateInstallStage.idle;
        _progress = 0.0;
        _cancelToken = null;
      });
      return;
    }
    if (!canInstall) {
      setState(() {
        _stage = _UpdateInstallStage.needsPermission;
        _cancelToken = null;
      });
      return;
    }

    try {
      String apkPath;
      if (_verifiedApkPath != null) {
        apkPath = _verifiedApkPath!;
      } else {
        setState(() {
          _stage = _UpdateInstallStage.downloading;
          _progress = 0.0;
        });

        apkPath = await widget.updateService.downloadAndVerifyApk(
          widget.release,
          cancelToken: cancelToken,
          onProgress: (ratio) {
            if (!mounted) {
              return;
            }
            setState(() {
              _progress = ratio;
              if (ratio >= 1.0 && _stage == _UpdateInstallStage.downloading) {
                _stage = _UpdateInstallStage.verifying;
              }
            });
          },
        );
        if (!mounted) {
          return;
        }
        _verifiedApkPath = apkPath;
      }

      setState(() {
        _stage = _UpdateInstallStage.launchingInstaller;
        _progress = 1.0;
      });

      await widget.updateService.installDownloadedApk(apkPath);
      if (mounted) {
        _cancelToken = null;
        Navigator.of(context).pop();
      }
    } on UpdateException catch (ex) {
      if (!mounted) {
        return;
      }
      _cancelToken = null;
      if (ex.code == 'DOWNLOAD_CANCELLED') {
        setState(() {
          _stage = _UpdateInstallStage.idle;
          _progress = 0.0;
          _errorMessage = null;
        });
        return;
      }
      if (ex.code == 'APK_NOT_FOUND') {
        _verifiedApkPath = null;
      }
      setState(() {
        _stage = _UpdateInstallStage.error;
        _errorMessage = ex.message;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      _cancelToken = null;
      setState(() {
        _stage = _UpdateInstallStage.error;
        _errorMessage = '更新流程發生未預期錯誤，請稍後再試。';
      });
    }
  }

  Future<void> _openPermissionSettings() async {
    try {
      await widget.updateService.openUnknownAppSourcesSettings();
    } on UpdateException catch (ex) {
      if (!mounted) {
        return;
      }
      setState(() {
        _stage = _UpdateInstallStage.error;
        _errorMessage = ex.message;
      });
    }
  }

  Future<void> _ignoreThisVersion() async {
    await widget.updateService.ignoreVersion(widget.release.version.normalized);
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  void _remindLater() {
    widget.updateService.dismissBannerForSession();
    Navigator.of(context).pop();
  }

  String _formatSize(int bytes) {
    if (bytes <= 0) {
      return '';
    }
    final mb = bytes / (1024 * 1024);
    if (mb >= 1.0) {
      return '${mb.toStringAsFixed(1)} MB';
    }
    final kb = bytes / 1024;
    return '${kb.toStringAsFixed(0)} KB';
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final releaseNotes = widget.release.releaseNotes.isEmpty
        ? '此版本未提供更新日誌。'
        : widget.release.releaseNotes;
    final sizeText = _formatSize(widget.release.apkAsset.size);

    return PopScope(
      canPop: !_isBusy,
      child: AlertDialog(
        key: const Key('update_dialog'),
        titlePadding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
        contentPadding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
        actionsPadding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
        title: Row(
          children: <Widget>[
            Icon(
              Icons.system_update_rounded,
              color: palette.accent,
              size: 22,
            ),
            const SizedBox(width: 8),
            const Expanded(
              child: Text(
                '發現新版本',
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          ],
        ),
        content: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                decoration: BoxDecoration(
                  color: palette.surfaceAlt,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: palette.border),
                ),
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        '${widget.updateService.currentVersionTag} → ${widget.release.version.displayTag}',
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontWeight: FontWeight.w700,
                          fontSize: 13.5,
                          color: palette.textPrimary,
                        ),
                      ),
                    ),
                    if (sizeText.isNotEmpty)
                      Text(
                        sizeText,
                        style: TextStyle(
                          fontSize: 12,
                          color: palette.textMuted,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Text(
                '更新內容',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: palette.textMuted,
                ),
              ),
              const SizedBox(height: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 180),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: palette.inputFill,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: palette.border),
                  ),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      releaseNotes,
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.5,
                        color: palette.textPrimary,
                      ),
                    ),
                  ),
                ),
              ),
              if (_stage != _UpdateInstallStage.idle) ...<Widget>[
                const SizedBox(height: 12),
                _buildStageBanner(palette),
              ],
            ],
          ),
        ),
        actions: _buildActions(palette),
      ),
    );
  }

  Widget _buildStageBanner(AppPalette palette) {
    switch (_stage) {
      case _UpdateInstallStage.idle:
        return const SizedBox.shrink();
      case _UpdateInstallStage.needsPermission:
        return Container(
          key: const Key('update_permission_prompt'),
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: palette.warning.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: palette.warning.withValues(alpha: 0.5)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '需要「安裝未知應用程式」權限',
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: 13,
                  color: palette.warning,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '請點擊「前往授權」允許 phoneTyping 安裝更新檔，授權完成後返回再點擊「立即更新」。',
                style: TextStyle(
                  fontSize: 12.2,
                  height: 1.45,
                  color: palette.textPrimary,
                ),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const Key('open_unknown_sources_button'),
                onPressed: _openPermissionSettings,
                icon: const Icon(Icons.security_rounded, size: 17),
                label: const Text('前往授權'),
              ),
            ],
          ),
        );
      case _UpdateInstallStage.preparing:
      case _UpdateInstallStage.downloading:
      case _UpdateInstallStage.verifying:
      case _UpdateInstallStage.launchingInstaller:
        final percent = (_progress * 100).round().clamp(0, 100);
        final statusLabel = switch (_stage) {
          _UpdateInstallStage.preparing => '正在檢查安裝權限與準備下載...',
          _UpdateInstallStage.downloading => '正在下載更新檔並準備 SHA-256 校驗（$percent%）',
          _UpdateInstallStage.verifying => '正在驗證 SHA-256 完整性...',
          _UpdateInstallStage.launchingInstaller => 'SHA-256 驗證通過，正在啟動系統安裝程式...',
          _ => '',
        };
        return Container(
          key: const Key('update_progress_panel'),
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
                statusLabel,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: palette.textPrimary,
                ),
              ),
              const SizedBox(height: 8),
              LinearProgressIndicator(
                value: _stage == _UpdateInstallStage.downloading
                    ? _progress.clamp(0.0, 1.0)
                    : null,
                borderRadius: BorderRadius.circular(6),
                backgroundColor: palette.border,
                color: palette.accent,
              ),
            ],
          ),
        );
      case _UpdateInstallStage.error:
        return Container(
          key: const Key('update_error_panel'),
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: palette.error.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: palette.error.withValues(alpha: 0.5)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Icon(
                Icons.error_outline_rounded,
                color: palette.error,
                size: 18,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _errorMessage ?? '更新失敗，請稍後再試。',
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.4,
                    color: palette.textPrimary,
                  ),
                ),
              ),
            ],
          ),
        );
    }
  }

  List<Widget> _buildActions(AppPalette palette) {
    if (_stage == _UpdateInstallStage.downloading ||
        _stage == _UpdateInstallStage.verifying) {
      return <Widget>[
        OutlinedButton(
          key: const Key('cancel_download_button'),
          onPressed: _cancelActiveDownload,
          child: const Text('取消下載'),
        ),
      ];
    }

    if (_isBusy) {
      return <Widget>[
        TextButton(
          onPressed: null,
          child: Text(
            _stage == _UpdateInstallStage.preparing ? '準備中...' : '啟動安裝中...',
            style: TextStyle(color: palette.textMuted),
          ),
        ),
      ];
    }

    return <Widget>[
      TextButton(
        key: const Key('ignore_update_button'),
        onPressed: _ignoreThisVersion,
        child: const Text('忽略此版本'),
      ),
      TextButton(
        key: const Key('remind_later_update_button'),
        onPressed: _remindLater,
        child: const Text('稍後再說'),
      ),
      FilledButton(
        key: const Key('start_update_button'),
        onPressed: _startUpdateFlow,
        child: Text(
          _stage == _UpdateInstallStage.error ? '重試更新' : '立即更新',
        ),
      ),
    ];
  }
}
