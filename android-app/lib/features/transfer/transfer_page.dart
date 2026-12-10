import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/app_theme.dart';
import '../../core/connection_manager.dart';
import '../../core/models.dart';
import '../../core/transfer_service.dart';

/**
 * Formats a byte count into a human-readable size label (B / KB / MB / GB).
 */
String formatTransferBytes(int bytes) {
  if (bytes < 1024) {
    return '$bytes B';
  }
  final kb = bytes / 1024.0;
  if (kb < 1024.0) {
    return '${kb.toStringAsFixed(kb >= 100 ? 0 : 1)} KB';
  }
  final mb = kb / 1024.0;
  if (mb < 1024.0) {
    return '${mb.toStringAsFixed(mb >= 100 ? 0 : 1)} MB';
  }
  final gb = mb / 1024.0;
  return '${gb.toStringAsFixed(2)} GB';
}

/**
 * Formats transfer throughput in bytes/second into MB/s or KB/s.
 */
String formatTransferSpeed(double bytesPerSec) {
  if (bytesPerSec <= 0) {
    return '';
  }
  final mbPerSec = bytesPerSec / (1024.0 * 1024.0);
  if (mbPerSec >= 1.0) {
    return '${mbPerSec.toStringAsFixed(1)} MB/s';
  }
  final kbPerSec = bytesPerSec / 1024.0;
  return '${kbPerSec.toStringAsFixed(0)} KB/s';
}

/**
 * Formats a media duration in milliseconds as MM:SS or H:MM:SS.
 */
String formatMediaDuration(int durationMs) {
  if (durationMs < 0) {
    return '';
  }
  final totalSeconds = durationMs ~/ 1000;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  final mm = minutes.toString().padLeft(2, '0');
  final ss = seconds.toString().padLeft(2, '0');
  if (hours > 0) {
    return '$hours:$mm:$ss';
  }
  return '$mm:$ss';
}

/**
 * Computed upward-floating preview card vertical bounds.
 */
class FloatingPreviewPlacement {
  /**
   * Creates a FloatingPreviewPlacement with final [top] offset and [height].
   */
  const FloatingPreviewPlacement({
    required this.top,
    required this.height,
  });

  final double top;
  final double height;
}

/**
 * Computes the vertical [top] and adaptive [height] for an upward-floating preview card anchored above a staged row.
 * Prefers floating directly above [anchorTop] (shrinking down to [minAboveHeight] when needed so top-of-list items
 * still float above the user's finger), and flips below [anchorBottom] only if vertical room above is too tight.
 */
FloatingPreviewPlacement computeFloatingPreviewPlacement({
  required double anchorTop,
  required double anchorBottom,
  required double preferredHeight,
  required double minAboveHeight,
  required double screenHeight,
  required double topSafePadding,
  required double bottomSafePadding,
  double gap = 10.0,
}) {
  final safePreferred = preferredHeight > 0.0 ? preferredHeight : 0.0;
  final safeMinAbove = minAboveHeight <= safePreferred
      ? (minAboveHeight > 0.0 ? minAboveHeight : 0.0)
      : safePreferred;
  final minTop = topSafePadding + 10.0;
  final usableBottom = screenHeight - bottomSafePadding - 10.0;
  final availableAbove = anchorTop - gap - minTop;

  if (availableAbove >= safeMinAbove && safePreferred > 0.0) {
    final effectiveHeight = availableAbove < safePreferred
        ? availableAbove
        : safePreferred;
    final top = anchorTop - gap - effectiveHeight;
    return FloatingPreviewPlacement(top: top, height: effectiveHeight);
  }

  final availableBelow = usableBottom - (anchorBottom + gap);
  if (availableBelow >= safeMinAbove && safePreferred > 0.0) {
    final effectiveHeight = availableBelow < safePreferred
        ? availableBelow
        : safePreferred;
    return FloatingPreviewPlacement(
      top: anchorBottom + gap,
      height: effectiveHeight,
    );
  }

  final safeUsable = usableBottom > minTop ? usableBottom - minTop : 0.0;
  final maxHeight = safeUsable < safePreferred ? safeUsable : safePreferred;
  return FloatingPreviewPlacement(top: minTop, height: maxHeight);
}

/**
 * Convenience wrapper returning the computed vertical top offset for a fixed-height floating preview card.
 */
double computeFloatingPreviewTop({
  required double anchorTop,
  required double anchorBottom,
  required double previewHeight,
  required double screenHeight,
  required double topSafePadding,
  required double bottomSafePadding,
  double gap = 10.0,
}) {
  return computeFloatingPreviewPlacement(
    anchorTop: anchorTop,
    anchorBottom: anchorBottom,
    preferredHeight: previewHeight,
    minAboveHeight: previewHeight,
    screenHeight: screenHeight,
    topSafePadding: topSafePadding,
    bottomSafePadding: bottomSafePadding,
    gap: gap,
  ).top;
}

/**
 * Body view for the Transfer tab, allowing Phone-to-PC uploads and optional bidirectional PC-to-Phone receives.
 */
class TransferPage extends StatelessWidget {
  /**
   * Creates a TransferPage bound to ConnectionManager and TransferService.
   */
  const TransferPage({
    super.key,
    required this.connectionManager,
    required this.transferService,
  });

  final ConnectionManager connectionManager;
  final TransferService transferService;

  Future<void> _pickMedia(BuildContext context) async {
    try {
      final result = await transferService.pickMediaToStage();
      if (!context.mounted || result.picked.isEmpty) {
        return;
      }
      _showSnackBar(
        context,
        result.addedCount > 0
            ? '已加入待傳送清單（${result.addedCount} 項），請按「送出」開始傳送'
            : '所選項目已在待傳送清單中',
      );
    } on PlatformException catch (ex) {
      if (ex.code == 'PICKER_BUSY') {
        return;
      }
      if (context.mounted) {
        _showSnackBar(context, '開啟系統相簿失敗，請稍後再試');
      }
    } catch (_) {
      if (context.mounted) {
        _showSnackBar(context, '開啟系統相簿失敗，請稍後再試');
      }
    }
  }

  Future<void> _pickFiles(BuildContext context) async {
    try {
      final result = await transferService.pickFilesToStage();
      if (!context.mounted || result.picked.isEmpty) {
        return;
      }
      _showSnackBar(
        context,
        result.addedCount > 0
            ? '已加入待傳送清單（${result.addedCount} 項），請按「送出」開始傳送'
            : '所選項目已在待傳送清單中',
      );
    } on PlatformException catch (ex) {
      if (ex.code == 'PICKER_BUSY') {
        return;
      }
      if (context.mounted) {
        _showSnackBar(context, '開啟檔案選擇器失敗，請稍後再試');
      }
    } catch (_) {
      if (context.mounted) {
        _showSnackBar(context, '開啟檔案選擇器失敗，請稍後再試');
      }
    }
  }

  Future<void> _showAddMoreSheet(BuildContext context) async {
    final palette = AppPalette.of(context);
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: palette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (sheetContext) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                ListTile(
                  key: const Key('add_more_pick_media_option'),
                  leading: Icon(
                    Icons.photo_library_rounded,
                    color: palette.accent,
                  ),
                  title: Text(
                    '選擇照片／影片',
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: palette.textPrimary,
                    ),
                  ),
                  subtitle: Text(
                    '系統相簿多選・原畫質',
                    style: TextStyle(color: palette.textMuted),
                  ),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    unawaited(_pickMedia(context));
                  },
                ),
                ListTile(
                  key: const Key('add_more_pick_files_option'),
                  leading: Icon(
                    Icons.folder_open_rounded,
                    color: palette.accent,
                  ),
                  title: Text(
                    '選擇任意檔案',
                    style: TextStyle(
                      fontWeight: FontWeight.w600,
                      color: palette.textPrimary,
                    ),
                  ),
                  subtitle: Text(
                    '文件／壓縮檔・上限 4GB',
                    style: TextStyle(color: palette.textMuted),
                  ),
                  onTap: () {
                    Navigator.of(sheetContext).pop();
                    unawaited(_pickFiles(context));
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _commitStagedItems(BuildContext context) async {
    final sentCount = await transferService.commitStagedItems();
    if (!context.mounted) {
      return;
    }
    if (sentCount > 0) {
      _showSnackBar(context, '已開始傳送 $sentCount 個項目');
    } else if (transferService.hasStagedItems) {
      _showSnackBar(context, '尚未連線至電腦，待傳送清單已保留');
    }
  }

  void _showSnackBar(BuildContext context, String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final listenable = Listenable.merge(<Listenable>[
      connectionManager,
      transferService,
    ]);

    return AnimatedBuilder(
      animation: listenable,
      builder: (context, _) {
        final snapshot = connectionManager.snapshot;
        final isBidirectional = transferService.isBidirectionalEnabled;
        final stagedItems = transferService.stagedItems;
        final stagedTotalBytes = transferService.stagedTotalBytes;
        final offers = transferService.visiblePendingOffers;
        final visibleItems = transferService.visibleItems;
        final hasFinishedItems = visibleItems.any((item) => !item.state.isActive);
        final hasActiveItems = visibleItems.any((item) => item.state.isActive);

        return ListView(
          key: const Key('transfer_page_view'),
          padding: const EdgeInsets.fromLTRB(16, 6, 16, 24),
          children: <Widget>[
            _buildChannelHeaderRow(palette, snapshot),
            const SizedBox(height: 12),
            _buildActionGrid(context, palette),
            if (stagedItems.isNotEmpty) ...<Widget>[
              const SizedBox(height: 12),
              _buildStagedOutboundCard(
                context: context,
                palette: palette,
                stagedItems: stagedItems,
                totalBytes: stagedTotalBytes,
                isConnected: snapshot.isConnected,
              ),
            ],
            const SizedBox(height: 10),
            _buildShareTipCard(palette),
            if (isBidirectional && offers.isNotEmpty) ...<Widget>[
              const SizedBox(height: 12),
              for (final offer in offers) ...<Widget>[
                _buildIncomingOfferCard(palette, offer, snapshot),
                const SizedBox(height: 10),
              ],
            ],
            const SizedBox(height: 12),
            _buildQueueCard(
              palette: palette,
              items: visibleItems,
              isBidirectional: isBidirectional,
              hasFinishedItems: hasFinishedItems,
              hasActiveItems: hasActiveItems,
            ),
          ],
        );
      },
    );
  }

  Widget _buildChannelHeaderRow(
    AppPalette palette,
    ConnectionSnapshot snapshot,
  ) {
    final bool isConnected = snapshot.isConnected;
    final bool isUsb = isConnected && snapshot.activeChannel == ConnectionChannel.usb;
    final Color pillColor;
    final String pillText;

    if (isUsb) {
      pillColor = palette.usbGreen;
      pillText = 'USB 高速';
    } else if (isConnected) {
      pillColor = palette.wifiBlue;
      pillText = 'Wi-Fi';
    } else if (snapshot.status == ConnectionStateStatus.unpaired) {
      pillColor = palette.textMuted;
      pillText = '未配對';
    } else {
      pillColor = palette.warning;
      pillText = '未連線';
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: palette.border),
      ),
      child: Row(
        children: <Widget>[
          Icon(
            Icons.perm_media_rounded,
            size: 18,
            color: palette.accent,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '媒體與檔案傳輸',
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: palette.textPrimary,
              ),
            ),
          ),
          Container(
            key: const Key('transfer_channel_pill'),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: pillColor.withValues(alpha: palette.isDark ? 0.18 : 0.12),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: pillColor.withValues(alpha: 0.45),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Container(
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    color: pillColor,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  pillText,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: pillColor,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildActionGrid(BuildContext context, AppPalette palette) {
    return Row(
      children: <Widget>[
        Expanded(
          child: Material(
            color: palette.accent,
            borderRadius: BorderRadius.circular(14),
            child: InkWell(
              key: const Key('pick_media_button'),
              borderRadius: BorderRadius.circular(14),
              onTap: () => unawaited(_pickMedia(context)),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 14,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Icon(
                      Icons.photo_library_rounded,
                      size: 22,
                      color: palette.onAccent,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '選照片／影片',
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: palette.onAccent,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '系統相簿多選・原畫質',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: palette.onAccent.withValues(alpha: 0.88),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Material(
            color: palette.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(color: palette.border),
            ),
            child: InkWell(
              key: const Key('pick_files_button'),
              borderRadius: BorderRadius.circular(14),
              onTap: () => unawaited(_pickFiles(context)),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 14,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Icon(
                      Icons.folder_open_rounded,
                      size: 22,
                      color: palette.accent,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '選任意檔案',
                      style: TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: palette.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '文件／壓縮檔・上限 4GB',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: palette.textMuted,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildStagedOutboundCard({
    required BuildContext context,
    required AppPalette palette,
    required List<PickedMediaItem> stagedItems,
    required int totalBytes,
    required bool isConnected,
  }) {
    final accentTitleColor = palette.isDark
        ? palette.accent
        : palette.accentSecondary;

    return Container(
      key: const Key('staged_outbound_card'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: palette.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: palette.accent.withValues(alpha: palette.isDark ? 0.65 : 0.55),
          width: 1.4,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.upload_file_rounded,
                size: 18,
                color: palette.accent,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  '待傳送清單（${stagedItems.length} 項・共 ${formatTransferBytes(totalBytes)}）',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w700,
                    color: accentTitleColor,
                  ),
                ),
              ),
              TextButton(
                key: const Key('clear_staged_button'),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                onPressed: transferService.clearStagedItems,
                child: const Text('清空', style: TextStyle(fontSize: 12.5)),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            '長按項目向上預覽內容，鬆開即收起',
            key: const Key('staged_preview_hint'),
            style: TextStyle(
              fontSize: 11.5,
              color: palette.textMuted,
            ),
          ),
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 240),
            child: ListView.separated(
              shrinkWrap: true,
              primary: false,
              itemCount: stagedItems.length,
              separatorBuilder: (_, _) => const Divider(height: 12),
              itemBuilder: (context, index) => _StagedPreviewableItemRow(
                key: ValueKey<String>(stagedItems[index].uri),
                palette: palette,
                item: stagedItems[index],
                index: index,
                transferService: transferService,
              ),
            ),
          ),
          if (!isConnected) ...<Widget>[
            const SizedBox(height: 10),
            Container(
              key: const Key('staged_disconnected_notice'),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: palette.warning.withValues(
                  alpha: palette.isDark ? 0.16 : 0.10,
                ),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: palette.warning.withValues(alpha: 0.45),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(
                    Icons.info_outline_rounded,
                    size: 16,
                    color: palette.warning,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      '尚未連線至電腦，連線後即可按「送出」開始傳送',
                      style: TextStyle(
                        fontSize: 12,
                        color: palette.textPrimary,
                        height: 1.35,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                flex: 2,
                child: OutlinedButton.icon(
                  key: const Key('add_more_staged_button'),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 10,
                    ),
                  ),
                  onPressed: () => unawaited(_showAddMoreSheet(context)),
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: const Text(
                    '繼續新增',
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                flex: 3,
                child: FilledButton.icon(
                  key: const Key('send_staged_items_button'),
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 10,
                    ),
                  ),
                  onPressed: isConnected
                      ? () => unawaited(_commitStagedItems(context))
                      : null,
                  icon: const Icon(Icons.send_rounded, size: 17),
                  label: Text(
                    '送出（${stagedItems.length}）',
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildShareTipCard(AppPalette palette) {
    return Container(
      key: const Key('share_sheet_tip_card'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: palette.surfaceAlt,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: palette.border),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            Icons.ios_share_rounded,
            size: 16,
            color: palette.accent,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '提示：也可在手機相簿勾選照片，按「分享 → phoneTyping」加入待傳送清單，確認後再送出至電腦。',
              style: TextStyle(
                fontSize: 12,
                color: palette.textMuted,
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildIncomingOfferCard(
    AppPalette palette,
    TransferOffer offer,
    ConnectionSnapshot snapshot,
  ) {
    final pcName = snapshot.pairedPc?.pcName ?? '電腦';
    final first = offer.items.first;
    final summary = offer.items.length == 1
        ? '來自 $pcName：${first.name}（${formatTransferBytes(first.size)}）'
        : '來自 $pcName：${first.name} 等 ${offer.items.length} 個檔案（共 ${formatTransferBytes(offer.totalBytes)}）';

    return Container(
      key: Key('incoming_offer_card_${offer.batchId}'),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: palette.accent.withValues(alpha: palette.isDark ? 0.14 : 0.10),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: palette.accent, width: 1.3),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.download_for_offline_rounded,
                size: 18,
                color: palette.accent,
              ),
              const SizedBox(width: 7),
              Text(
                '電腦傳送檔案請求（等待確認）',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: palette.isDark
                      ? palette.accent
                      : palette.accentSecondary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            summary,
            style: TextStyle(
              fontSize: 13,
              color: palette.textPrimary,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: <Widget>[
              Expanded(
                child: FilledButton(
                  key: Key('accept_offer_${offer.batchId}'),
                  onPressed: () {
                    unawaited(transferService.acceptIncomingOffer(offer.batchId));
                  },
                  child: const Text('確認接收'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: OutlinedButton(
                  key: Key('reject_offer_${offer.batchId}'),
                  onPressed: () {
                    unawaited(transferService.rejectIncomingOffer(offer.batchId));
                  },
                  child: const Text('拒絕'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildQueueCard({
    required AppPalette palette,
    required List<TransferQueueItem> items,
    required bool isBidirectional,
    required bool hasFinishedItems,
    required bool hasActiveItems,
  }) {
    final queueTitle = isBidirectional
        ? '傳輸佇列（${items.length} 項）'
        : '傳送佇列（${items.length} 項）';

    return Card(
      key: const Key('transfer_queue_card'),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    queueTitle,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: palette.textPrimary,
                    ),
                  ),
                ),
                if (hasActiveItems)
                  Text(
                    '前景服務保護中',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: palette.textMuted,
                    ),
                  ),
                if (hasFinishedItems) ...<Widget>[
                  const SizedBox(width: 8),
                  TextButton(
                    key: const Key('clear_completed_transfers_button'),
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: transferService.clearCompleted,
                    child: const Text('清除已完成', style: TextStyle(fontSize: 12)),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 8),
            if (items.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 18),
                child: Center(
                  child: Text(
                    '目前尚無傳輸項目，點擊上方按鈕即可原畫質傳送至電腦。',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: palette.textMuted,
                    ),
                  ),
                ),
              )
            else
              for (var i = 0; i < items.length; i++) ...<Widget>[
                if (i > 0) const Divider(height: 18),
                _buildQueueItemRow(palette, items[i], isBidirectional),
              ],
          ],
        ),
      ),
    );
  }

  Widget _buildQueueItemRow(
    AppPalette palette,
    TransferQueueItem item,
    bool showDirectionTag,
  ) {
    final badgeLabel = _badgeTextForItem(item);
    final isVideo = item.kind == TransferMediaKind.video;
    final badgeColor = isVideo ? palette.usbGreen : palette.accent;
    final pct = (item.progress * 100).round();
    final speedLabel = formatTransferSpeed(item.speedBytesPerSec);

    final String statusLine;
    final Color statusColor;
    switch (item.state) {
      case TransferItemState.queued:
        statusLine = '排隊等待中 · ${formatTransferBytes(item.size)}';
        statusColor = palette.textMuted;
      case TransferItemState.transferring:
        final speedPart = speedLabel.isNotEmpty ? ' · $speedLabel' : '';
        statusLine =
            '$pct%$speedPart · ${formatTransferBytes(item.bytesDone)} / ${formatTransferBytes(item.size)}';
        statusColor = palette.accent;
      case TransferItemState.verifying:
        statusLine = '正在驗證 SHA-256 完整性...';
        statusColor = palette.accent;
      case TransferItemState.completed:
        final dirPrefix = item.direction == TransferDirection.pcToPhone
            ? '已接收'
            : '已傳送';
        statusLine = '$dirPrefix · SHA-256 驗證通過';
        statusColor = palette.usbGreen;
      case TransferItemState.failed:
        statusLine = _formatFailureMessage(item);
        statusColor = palette.error;
      case TransferItemState.cancelled:
        statusLine = '已取消傳輸';
        statusColor = palette.textMuted;
    }

    return Row(
      key: Key('transfer_item_${item.id}'),
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        Container(
          width: 38,
          height: 38,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: badgeColor.withValues(alpha: palette.isDark ? 0.18 : 0.12),
            borderRadius: BorderRadius.circular(9),
          ),
          child: Text(
            badgeLabel,
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w700,
              color: badgeColor,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      item.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: palette.textPrimary,
                      ),
                    ),
                  ),
                  if (showDirectionTag &&
                      item.direction == TransferDirection.pcToPhone) ...<Widget>[
                    const SizedBox(width: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: palette.surfaceAlt,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: palette.border),
                      ),
                      child: Text(
                        '電腦→手機',
                        style: TextStyle(
                          fontSize: 10,
                          color: palette.textMuted,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 3),
              Text(
                statusLine,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.8,
                  color: statusColor,
                  fontWeight: item.state == TransferItemState.completed
                      ? FontWeight.w600
                      : FontWeight.normal,
                ),
              ),
              const SizedBox(height: 5),
              ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: LinearProgressIndicator(
                  minHeight: 5,
                  value: item.state == TransferItemState.verifying
                      ? null
                      : item.progress,
                  backgroundColor: palette.surfaceAlt,
                  valueColor: AlwaysStoppedAnimation<Color>(
                    item.state == TransferItemState.completed
                        ? palette.usbGreen
                        : (item.state == TransferItemState.failed
                              ? palette.error
                              : palette.accent),
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 8),
        if (item.state.isActive)
          TextButton(
            key: Key('cancel_transfer_${item.id}'),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: () => unawaited(transferService.cancelItem(item.id)),
            child: const Text('取消', style: TextStyle(fontSize: 12.5)),
          )
        else if (item.state == TransferItemState.failed ||
            item.state == TransferItemState.cancelled)
          TextButton(
            key: Key('retry_transfer_${item.id}'),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            onPressed: () => unawaited(transferService.retryItem(item.id)),
            child: const Text('重試', style: TextStyle(fontSize: 12.5)),
          )
        else
          Icon(
            Icons.verified_rounded,
            size: 18,
            color: palette.usbGreen,
          ),
      ],
    );
  }

  String _badgeTextForItem(TransferQueueItem item) {
    final dotIdx = item.name.lastIndexOf('.');
    if (dotIdx > 0 && dotIdx < item.name.length - 1) {
      final ext = item.name.substring(dotIdx + 1).toUpperCase();
      if (ext.length <= 4) {
        return ext;
      }
    }
    switch (item.kind) {
      case TransferMediaKind.photo:
        return 'IMG';
      case TransferMediaKind.video:
        return 'VID';
      case TransferMediaKind.file:
        return 'FILE';
    }
  }

  String _formatFailureMessage(TransferQueueItem item) {
    switch (item.errorCode) {
      case 'SHA256_MISMATCH':
        return 'SHA-256 雜湊不符，已拒收並清除暫存檔';
      case 'NOT_CONNECTED':
        return '尚未連線至電腦，連線恢復後可點擊重試';
      case 'FILE_TOO_LARGE':
        return '檔案大小超過單檔傳輸上限';
      case 'SIZE_MISMATCH':
        return '傳輸位元組數不符，已清除暫存檔';
      default:
        return '傳輸失敗（${item.errorCode ?? 'ERROR'}），可點擊重試';
    }
  }
}

/**
 * Staged outbound list row supporting press-and-hold upward floating preview that dismisses on release.
 */
class _StagedPreviewableItemRow extends StatefulWidget {
  /**
   * Creates a staged item row wired to [transferService] for thumbnail loading and item removal.
   */
  const _StagedPreviewableItemRow({
    super.key,
    required this.palette,
    required this.item,
    required this.index,
    required this.transferService,
  });

  final AppPalette palette;
  final PickedMediaItem item;
  final int index;
  final TransferService transferService;

  @override
  State<_StagedPreviewableItemRow> createState() =>
      _StagedPreviewableItemRowState();
}

class _StagedPreviewableItemRowState extends State<_StagedPreviewableItemRow>
    with WidgetsBindingObserver {
  static _StagedPreviewableItemRowState? _activePreviewOwner;

  OverlayEntry? _previewEntry;
  MediaPreviewData? _previewData;
  bool _isLoadingPreview = false;
  bool _isPreviewActive = false;
  int _previewSessionId = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeMetrics() {
    if (_previewEntry != null) {
      _dismissPreview();
    }
  }

  @override
  void didUpdateWidget(covariant _StagedPreviewableItemRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.uri != widget.item.uri) {
      _dismissPreview(updateState: false);
    }
  }

  @override
  void deactivate() {
    _dismissPreview(updateState: false);
    super.deactivate();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _dismissPreview(updateState: false);
    super.dispose();
  }

  void _openPreview() {
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    final renderBox = context.findRenderObject() as RenderBox?;
    if (overlay == null || renderBox == null || !renderBox.hasSize) {
      return;
    }

    if (_activePreviewOwner != null && _activePreviewOwner != this) {
      _activePreviewOwner!._dismissPreview();
    }
    _dismissPreview(updateState: false);
    final sessionId = ++_previewSessionId;
    unawaited(HapticFeedback.mediumImpact());

    final mediaQuery = MediaQuery.of(context);
    final screenSize = mediaQuery.size;
    final safePadding = mediaQuery.padding;
    final anchorOrigin = renderBox.localToGlobal(Offset.zero);
    final anchorTop = anchorOrigin.dy;
    final anchorBottom = anchorTop + renderBox.size.height;

    final isVisualMedia = widget.item.kind != TransferMediaKind.file;
    final maxAllowedWidth = screenSize.width > 16.0
        ? screenSize.width - 16.0
        : screenSize.width;
    final desiredWidth = screenSize.width > 32.0
        ? screenSize.width - 32.0
        : maxAllowedWidth;
    final previewWidth = desiredWidth.clamp(
      0.0,
      maxAllowedWidth < 320.0 ? maxAllowedWidth : 320.0,
    );
    final preferredHeight = isVisualMedia ? 260.0 : 148.0;
    final minAboveHeight = isVisualMedia ? 184.0 : 132.0;
    final placement = computeFloatingPreviewPlacement(
      anchorTop: anchorTop,
      anchorBottom: anchorBottom,
      preferredHeight: preferredHeight,
      minAboveHeight: minAboveHeight,
      screenHeight: screenSize.height,
      topSafePadding: safePadding.top,
      bottomSafePadding: safePadding.bottom,
    );
    final previewLeft = ((screenSize.width - previewWidth) / 2.0).clamp(
      0.0,
      screenSize.width,
    );

    final cached = isVisualMedia
        ? widget.transferService.peekStagedItemPreview(widget.item.uri)
        : null;
    _previewData = cached;
    _isLoadingPreview = isVisualMedia && cached == null;

    if (mounted) {
      setState(() {
        _isPreviewActive = true;
      });
    }

    final entry = OverlayEntry(
      builder: (_) => _buildPreviewOverlay(
        left: previewLeft,
        top: placement.top,
        width: previewWidth,
        height: placement.height,
        isVisualMedia: isVisualMedia,
      ),
    );
    _previewEntry = entry;
    _activePreviewOwner = this;
    overlay.insert(entry);

    if (isVisualMedia && cached == null) {
      unawaited(_loadPreviewAsync(sessionId));
    }
  }

  Future<void> _loadPreviewAsync(int sessionId) async {
    final loaded = await widget.transferService.loadStagedItemPreview(
      widget.item,
    );
    if (!mounted ||
        _previewSessionId != sessionId ||
        _previewEntry == null) {
      return;
    }
    _previewData = loaded;
    _isLoadingPreview = false;
    _previewEntry?.markNeedsBuild();
  }

  void _dismissPreview({bool updateState = true}) {
    _previewSessionId++;
    final entry = _previewEntry;
    _previewEntry = null;
    _isLoadingPreview = false;
    if (identical(_activePreviewOwner, this)) {
      _activePreviewOwner = null;
    }
    if (entry != null) {
      entry.remove();
      entry.dispose();
    }
    if (updateState && mounted && _isPreviewActive) {
      setState(() {
        _isPreviewActive = false;
      });
    } else {
      _isPreviewActive = false;
    }
  }

  Widget _buildPreviewOverlay({
    required double left,
    required double top,
    required double width,
    required double height,
    required bool isVisualMedia,
  }) {
    final palette = widget.palette;
    final item = widget.item;
    return IgnorePointer(
      ignoring: true,
      child: Material(
        key: const Key('staged_item_preview_overlay'),
        color: Colors.transparent,
        child: Stack(
          children: <Widget>[
            Positioned.fill(
              child: ColoredBox(
                color: Colors.black.withValues(
                  alpha: palette.isDark ? 0.38 : 0.22,
                ),
              ),
            ),
            Positioned(
              left: left,
              top: top,
              width: width,
              height: height,
              child: TweenAnimationBuilder<double>(
                tween: Tween<double>(begin: 0.0, end: 1.0),
                duration: const Duration(milliseconds: 140),
                curve: Curves.easeOutCubic,
                builder: (context, progress, child) {
                  return Opacity(
                    opacity: progress,
                    child: Transform.translate(
                      offset: Offset(0, (1.0 - progress) * 12.0),
                      child: Transform.scale(
                        scale: 0.94 + (0.06 * progress),
                        alignment: Alignment.bottomCenter,
                        child: child,
                      ),
                    ),
                  );
                },
                child: Container(
                  key: const Key('staged_item_preview_card'),
                  decoration: BoxDecoration(
                    color: palette.surface,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: palette.accent.withValues(
                        alpha: palette.isDark ? 0.72 : 0.55,
                      ),
                      width: 1.3,
                    ),
                    boxShadow: <BoxShadow>[
                      BoxShadow(
                        color: Colors.black.withValues(
                          alpha: palette.isDark ? 0.55 : 0.24,
                        ),
                        blurRadius: 24,
                        offset: const Offset(0, 10),
                      ),
                    ],
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: isVisualMedia
                      ? _buildMediaPreviewCardContent(palette, item)
                      : _buildFilePreviewCardContent(palette, item),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMediaPreviewCardContent(
    AppPalette palette,
    PickedMediaItem item,
  ) {
    final preview = _previewData;
    final durationMs = preview?.durationMs;
    final durationLabel = (durationMs != null && durationMs > 0)
        ? formatMediaDuration(durationMs)
        : '';
    final isVideo = item.kind == TransferMediaKind.video;
    final kindLabel = isVideo ? '影片' : '照片';

    final metaParts = <String>[
      kindLabel,
      formatTransferBytes(item.size),
      if (preview?.width != null &&
          preview?.height != null &&
          preview!.width! > 0 &&
          preview.height! > 0)
        '${preview.width}×${preview.height}',
      if (durationLabel.isNotEmpty) durationLabel,
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Expanded(
          child: Container(
            color: const Color(0xFF10131A),
            child: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                if (_isLoadingPreview)
                  Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        SizedBox(
                          width: 24,
                          height: 24,
                          child: CircularProgressIndicator(
                            strokeWidth: 2.4,
                            color: palette.accent,
                          ),
                        ),
                        const SizedBox(height: 8),
                        const Text(
                          '載入預覽中...',
                          style: TextStyle(
                            fontSize: 12,
                            color: Colors.white70,
                          ),
                        ),
                      ],
                    ),
                  )
                else if (preview != null && preview.hasThumbnail)
                  Image.memory(
                    preview.thumbnailBytes!,
                    key: const Key('staged_preview_image'),
                    fit: BoxFit.contain,
                    gaplessPlayback: true,
                    errorBuilder: (_, _, _) => _buildPreviewUnavailable(
                      isVideo: isVideo,
                    ),
                  )
                else
                  _buildPreviewUnavailable(isVideo: isVideo),
                if (isVideo && !_isLoadingPreview)
                  Center(
                    child: Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.52),
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.8),
                          width: 1.4,
                        ),
                      ),
                      child: const Icon(
                        Icons.play_arrow_rounded,
                        color: Colors.white,
                        size: 28,
                      ),
                    ),
                  ),
                if (isVideo && durationLabel.isNotEmpty)
                  Positioned(
                    right: 10,
                    bottom: 10,
                    child: Container(
                      key: const Key('preview_video_duration'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.76),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          const Icon(
                            Icons.videocam_rounded,
                            size: 13,
                            color: Colors.white,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            durationLabel,
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 9, 12, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                item.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: palette.textPrimary,
                  height: 1.25,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                metaParts.join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  color: palette.textMuted,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPreviewUnavailable({required bool isVideo}) {
    return Center(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(
                isVideo
                    ? Icons.videocam_off_rounded
                    : Icons.broken_image_rounded,
                size: 36,
                color: Colors.white60,
              ),
              const SizedBox(height: 6),
              const Text(
                '無法產生預覽縮圖',
                style: TextStyle(fontSize: 12, color: Colors.white70),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFilePreviewCardContent(
    AppPalette palette,
    PickedMediaItem item,
  ) {
    return Padding(
      padding: const EdgeInsets.all(14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Container(
            width: 52,
            height: 52,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: palette.wifiBlue.withValues(
                alpha: palette.isDark ? 0.22 : 0.14,
              ),
              borderRadius: BorderRadius.circular(13),
            ),
            child: Icon(
              Icons.insert_drive_file_rounded,
              size: 28,
              color: palette.wifiBlue,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: SingleChildScrollView(
              physics: const NeverScrollableScrollPhysics(),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    item.name,
                    key: const Key('preview_file_full_name'),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: palette.textPrimary,
                      height: 1.3,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    '檔案 · ${formatTransferBytes(item.size)}',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: palette.accent,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    item.mime,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: palette.textMuted,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = widget.palette;
    final item = widget.item;
    final IconData iconData;
    final String kindLabel;
    final Color badgeColor;
    switch (item.kind) {
      case TransferMediaKind.photo:
        iconData = Icons.image_rounded;
        kindLabel = '照片';
        badgeColor = palette.accent;
      case TransferMediaKind.video:
        iconData = Icons.videocam_rounded;
        kindLabel = '影片';
        badgeColor = palette.usbGreen;
      case TransferMediaKind.file:
        iconData = Icons.insert_drive_file_rounded;
        kindLabel = '檔案';
        badgeColor = palette.wifiBlue;
    }

    return AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      decoration: BoxDecoration(
        color: _isPreviewActive
            ? palette.accent.withValues(alpha: palette.isDark ? 0.16 : 0.10)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: <Widget>[
          Expanded(
            child: GestureDetector(
              key: Key('staged_item_row_${widget.index}'),
              behavior: HitTestBehavior.opaque,
              onLongPressStart: (_) => _openPreview(),
              onLongPressEnd: (_) => _dismissPreview(),
              onLongPressCancel: _dismissPreview,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: <Widget>[
                    Container(
                      width: 34,
                      height: 34,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: badgeColor.withValues(
                          alpha: palette.isDark ? 0.18 : 0.12,
                        ),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Icon(iconData, size: 18, color: badgeColor),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            item.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: palette.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '$kindLabel · ${formatTransferBytes(item.size)}',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: palette.textMuted,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          IconButton(
            key: Key('remove_staged_${widget.index}'),
            tooltip: '移除此項',
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
            padding: EdgeInsets.zero,
            onPressed: () {
              _dismissPreview(updateState: false);
              widget.transferService.removeStagedItem(item.uri);
            },
            icon: Icon(
              Icons.close_rounded,
              size: 18,
              color: palette.textMuted,
            ),
          ),
        ],
      ),
    );
  }
}
