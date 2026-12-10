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
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 240),
            child: ListView.separated(
              shrinkWrap: true,
              primary: false,
              itemCount: stagedItems.length,
              separatorBuilder: (_, _) => const Divider(height: 12),
              itemBuilder: (context, index) => _buildStagedItemRow(
                palette,
                stagedItems[index],
                index,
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

  Widget _buildStagedItemRow(
    AppPalette palette,
    PickedMediaItem item,
    int index,
  ) {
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

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        Container(
          width: 34,
          height: 34,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: badgeColor.withValues(alpha: palette.isDark ? 0.18 : 0.12),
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
        const SizedBox(width: 4),
        IconButton(
          key: Key('remove_staged_$index'),
          tooltip: '移除此項',
          visualDensity: VisualDensity.compact,
          constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
          padding: EdgeInsets.zero,
          onPressed: () => transferService.removeStagedItem(item.uri),
          icon: Icon(
            Icons.close_rounded,
            size: 18,
            color: palette.textMuted,
          ),
        ),
      ],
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
