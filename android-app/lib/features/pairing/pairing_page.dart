import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../../core/app_theme.dart';
import '../../core/models.dart';
import '../../core/security.dart';

/**
 * Pairing screen offering QR code camera scanning and a manual entry fallback tab.
 */
class PairingPage extends StatefulWidget {
  /**
   * Creates a PairingPage with an optional custom scanner builder for widget tests.
   */
  const PairingPage({
    super.key,
    this.scannerBuilder,
  });

  final Widget Function(
    BuildContext context,
    void Function(String rawValue) onRawScanned,
  )?
  scannerBuilder;

  @override
  State<PairingPage> createState() => _PairingPageState();
}

class _PairingPageState extends State<PairingPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  MobileScannerController? _scannerController;
  Future<void> _cameraOpChain = Future<void>.value();
  bool _disposed = false;
  int _lastTabIndex = 0;
  bool _scanLocked = false;
  String? _scanError;

  final GlobalKey<FormState> _formKey = GlobalKey<FormState>();
  final TextEditingController _pcNameController = TextEditingController(
    text: '我的電腦',
  );
  final TextEditingController _ipController = TextEditingController();
  final TextEditingController _portController = TextEditingController(
    text: '$kDefaultWssPort',
  );
  final TextEditingController _tokenController = TextEditingController();
  final TextEditingController _certController = TextEditingController();
  final TextEditingController _deviceIdController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _tabController.addListener(_handleTabChange);
    if (widget.scannerBuilder == null) {
      _scannerController = MobileScannerController(
        autoStart: false,
        formats: const <BarcodeFormat>[BarcodeFormat.qrCode],
        detectionSpeed: DetectionSpeed.noDuplicates,
      );
      unawaited(_enqueueCameraState(shouldRun: true));
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _tabController.removeListener(_handleTabChange);
    _tabController.dispose();
    _scannerController?.dispose();
    _pcNameController.dispose();
    _ipController.dispose();
    _portController.dispose();
    _tokenController.dispose();
    _certController.dispose();
    _deviceIdController.dispose();
    super.dispose();
  }

  void _handleTabChange() {
    final currentIndex = _tabController.index;
    if (currentIndex == _lastTabIndex) {
      return;
    }
    _lastTabIndex = currentIndex;
    if (_scannerController == null) {
      return;
    }
    unawaited(_enqueueCameraState(shouldRun: currentIndex == 0));
  }

  Future<void> _enqueueCameraState({required bool shouldRun}) {
    _cameraOpChain = _cameraOpChain.then((_) async {
      final controller = _scannerController;
      if (_disposed || !mounted || controller == null) {
        return;
      }
      final desiredRunning = _tabController.index == 0;
      if (desiredRunning != shouldRun) {
        return;
      }
      try {
        if (shouldRun) {
          if (!controller.value.isRunning) {
            await controller.start();
          }
        } else {
          if (controller.value.isRunning) {
            await controller.stop();
          }
        }
      } catch (_) {
        // Ignore camera lifecycle errors when hardware or permission is unavailable.
      }
    });
    return _cameraOpChain;
  }

  void _handleScannedRaw(String rawValue) {
    if (_scanLocked || rawValue.trim().isEmpty) {
      return;
    }
    setState(() {
      _scanLocked = true;
      _scanError = null;
    });

    try {
      final payload = QrPairingPayload.parse(rawValue);
      final pairedPc = payload.toPairedPc();
      if (!mounted) {
        return;
      }
      Navigator.of(context).pop<PairedPc>(pairedPc);
    } on PairingPayloadException catch (error) {
      if (!mounted) {
        return;
      }
      setState(() {
        _scanError = _translatePairingError(error.code);
        _scanLocked = false;
      });
    } catch (_) {
      if (!mounted) {
        return;
      }
      setState(() {
        _scanError = '無法識別此 QR Code，請確認掃描的是電腦端配對碼。';
        _scanLocked = false;
      });
    }
  }

  String _translatePairingError(String code) {
    switch (code) {
      case 'INVALID_JSON':
      case 'INVALID_ROOT':
        return 'QR Code 格式不正確，非 phoneTyping 配對資訊。';
      case 'UNSUPPORTED_VERSION':
        return '配對協定版本不相容，請更新電腦端或手機端程式。';
      case 'INVALID_PORT':
        return '配對資訊中的連接埠無效（須介於 1024 至 65535）。';
      case 'INVALID_CERT_SHA256':
      case 'MISSING_CERT_SHA256':
        return '憑證指紋格式錯誤，必須為 64 碼十六進位 SHA-256。';
      case 'MISSING_TOKEN':
        return '配對資訊缺少驗證權杖（Token）。';
      case 'MISSING_DEVICE_ID':
      case 'MISSING_PC_NAME':
      case 'MISSING_IPS':
      case 'INVALID_IP_ENTRY':
        return '配對資訊欄位不完整，請重新產生電腦端 QR Code。';
      default:
        return '配對資訊驗證失敗，請重試。';
    }
  }

  Future<void> _toggleTorch() async {
    final controller = _scannerController;
    if (controller == null) {
      return;
    }
    if (!controller.value.isRunning ||
        controller.value.torchState == TorchState.unavailable) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('目前裝置不支援或尚未啟動閃光燈')),
        );
      }
      return;
    }
    try {
      await controller.toggleTorch();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('目前裝置無法切換手電筒')),
        );
      }
    }
  }

  void _submitManualForm() {
    if (!(_formKey.currentState?.validate() ?? false)) {
      return;
    }
    final pcName = _pcNameController.text.trim();
    final ip = _ipController.text.trim();
    final port = int.parse(_portController.text.trim());
    final token = _tokenController.text.trim();
    final cert = normalizeFingerprint(_certController.text.trim());
    final rawDeviceId = _deviceIdController.text.trim();
    final deviceId = rawDeviceId.isNotEmpty
        ? rawDeviceId
        : 'manual-${cert.substring(0, 12).toLowerCase()}';

    final paired = PairedPc(
      deviceId: deviceId,
      pcName: pcName,
      port: port,
      token: token,
      certSha256: cert,
      ips: ip.isNotEmpty ? <String>[ip] : const <String>[],
      lastConnectedIp: ip.isNotEmpty ? ip : null,
      pairedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    Navigator.of(context).pop<PairedPc>(paired);
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final selectedTabColor = palette.isDark
        ? palette.accent
        : palette.accentSecondary;

    return Scaffold(
      backgroundColor: palette.background,
      appBar: AppBar(
        title: const Text(
          '配對電腦',
          style: TextStyle(fontWeight: FontWeight.w600),
        ),
        bottom: TabBar(
          controller: _tabController,
          indicatorColor: palette.accent,
          labelColor: selectedTabColor,
          unselectedLabelColor: palette.textMuted,
          dividerColor: palette.border,
          tabs: const <Widget>[
            Tab(icon: Icon(Icons.qr_code_scanner_rounded), text: '掃描 QR'),
            Tab(icon: Icon(Icons.edit_note_rounded), text: '手動輸入'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: <Widget>[
          _buildScannerTab(context, palette),
          _buildManualTab(context, palette),
        ],
      ),
    );
  }

  Widget _buildScannerTab(BuildContext context, AppPalette palette) {
    return Column(
      children: <Widget>[
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: <Widget>[
              if (widget.scannerBuilder != null)
                widget.scannerBuilder!(context, _handleScannedRaw)
              else
                MobileScanner(
                  controller: _scannerController,
                  onDetect: (capture) {
                    for (final barcode in capture.barcodes) {
                      final raw = barcode.rawValue;
                      if (raw != null && raw.isNotEmpty) {
                        _handleScannedRaw(raw);
                        break;
                      }
                    }
                  },
                ),
              IgnorePointer(
                child: Center(
                  child: Container(
                    width: 248,
                    height: 248,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(24),
                      border: Border.all(
                        color: palette.scannerFrame,
                        width: 2.5,
                      ),
                      boxShadow: <BoxShadow>[
                        BoxShadow(
                          color: palette.scannerFrame.withValues(alpha: 0.28),
                          blurRadius: 22,
                          spreadRadius: 1,
                        ),
                      ],
                    ),
                    child: Stack(
                      children: <Widget>[
                        _ScannerCorner(
                          alignment: Alignment.topLeft,
                          color: palette.scannerFrame,
                        ),
                        _ScannerCorner(
                          alignment: Alignment.topRight,
                          color: palette.scannerFrame,
                        ),
                        _ScannerCorner(
                          alignment: Alignment.bottomLeft,
                          color: palette.scannerFrame,
                        ),
                        _ScannerCorner(
                          alignment: Alignment.bottomRight,
                          color: palette.scannerFrame,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (_scannerController != null)
                Positioned(
                  top: 16,
                  right: 16,
                  child: ValueListenableBuilder<MobileScannerState>(
                    valueListenable: _scannerController!,
                    builder: (context, scannerState, _) {
                      final torchOn = scannerState.torchState == TorchState.on;
                      return Material(
                        color: torchOn
                            ? palette.accent
                            : palette.surface.withValues(alpha: 0.90),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(24),
                          side: BorderSide(
                            color: torchOn ? palette.accent : palette.border,
                          ),
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(24),
                          onTap: _toggleTorch,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 9,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: <Widget>[
                                Icon(
                                  torchOn
                                      ? Icons.flash_on_rounded
                                      : Icons.flash_off_rounded,
                                  size: 18,
                                  color: torchOn
                                      ? palette.onAccent
                                      : palette.textPrimary,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  torchOn ? '關閉手電筒' : '手電筒',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: torchOn
                                        ? palette.onAccent
                                        : palette.textPrimary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 22),
          decoration: BoxDecoration(
            color: palette.surface,
            border: Border(
              top: BorderSide(color: palette.border),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(
                    Icons.qr_code_2_rounded,
                    size: 20,
                    color: palette.accent,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '請開啟電腦端系統匣的「配對與設定頁」，將鏡頭對準畫面上的 QR Code。',
                      style: TextStyle(
                        fontSize: 13.5,
                        color: palette.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
              if (_scanError != null) ...<Widget>[
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(11),
                  decoration: BoxDecoration(
                    color: palette.error.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: palette.error.withValues(alpha: 0.65),
                    ),
                  ),
                  child: Text(
                    _scanError!,
                    style: TextStyle(
                      color: palette.errorForeground,
                      fontSize: 13,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildManualTab(BuildContext context, AppPalette palette) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Form(
            key: _formKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Text(
                  '手動輸入配對資訊',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: palette.textPrimary,
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  '切到此分頁時會自動暫停相機以節省電量。請貼上電腦端配對頁顯示的連線資訊。',
                  style: TextStyle(
                    color: palette.textMuted,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 16),
                TextFormField(
                  controller: _pcNameController,
                  decoration: const InputDecoration(
                    labelText: '電腦名稱',
                    hintText: '例如：辦公室桌機',
                  ),
                  validator: (value) {
                    if (value == null || value.trim().isEmpty) {
                      return '請輸入電腦名稱';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _ipController,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '區域網 IP 位址（僅用 USB 時可留空）',
                    hintText: '例如：192.168.1.100',
                  ),
                  validator: (value) {
                    final text = value?.trim() ?? '';
                    if (text.isEmpty) {
                      return null;
                    }
                    final ipv4Pattern = RegExp(
                      r'^((25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)$',
                    );
                    if (!ipv4Pattern.hasMatch(text)) {
                      return '請輸入有效的 IPv4 位址';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _portController,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '連接埠（Port）',
                    hintText: '17890',
                  ),
                  validator: (value) {
                    final parsed = int.tryParse(value?.trim() ?? '');
                    if (parsed == null || parsed < 1024 || parsed > 65535) {
                      return '連接埠必須為 1024 至 65535 的整數';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _tokenController,
                  decoration: const InputDecoration(
                    labelText: '配對權杖（Token）',
                    hintText: '貼上電腦端顯示的配對權杖',
                  ),
                  validator: (value) {
                    if (value == null || value.trim().isEmpty) {
                      return '請輸入配對權杖';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _certController,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    labelText: '憑證 SHA-256 指紋（64 碼十六進位）',
                    hintText: '貼上 64 碼 SHA-256 指紋（可含冒號或空白）',
                  ),
                  validator: (value) {
                    final normalized = normalizeFingerprint(value ?? '');
                    if (!isValidSha256Hex(normalized)) {
                      return '憑證指紋格式錯誤，請輸入 64 碼十六進位 SHA-256';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: _deviceIdController,
                  decoration: const InputDecoration(
                    labelText: '電腦裝置 ID（選填，用於區域網自動追回浮動 IP）',
                    hintText: '可留空或貼上電腦端 Device ID',
                  ),
                ),
                const SizedBox(height: 20),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: palette.accent,
                    foregroundColor: palette.onAccent,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  onPressed: _submitManualForm,
                  icon: const Icon(Icons.link_rounded),
                  label: const Text('儲存並開始連線'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/**
 * Subtle glowing corner accent inside the QR scanner viewfinder frame.
 */
class _ScannerCorner extends StatelessWidget {
  /**
   * Creates a corner indicator aligned to one corner of the viewfinder box.
   */
  const _ScannerCorner({
    required this.alignment,
    required this.color,
  });

  final Alignment alignment;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final isTop = alignment.y < 0;
    final isLeft = alignment.x < 0;
    return Align(
      alignment: alignment,
      child: Container(
        width: 24,
        height: 24,
        margin: const EdgeInsets.all(6),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.only(
            topLeft: isTop && isLeft ? const Radius.circular(14) : Radius.zero,
            topRight: isTop && !isLeft
                ? const Radius.circular(14)
                : Radius.zero,
            bottomLeft: !isTop && isLeft
                ? const Radius.circular(14)
                : Radius.zero,
            bottomRight: !isTop && !isLeft
                ? const Radius.circular(14)
                : Radius.zero,
          ),
          border: Border(
            top: isTop
                ? BorderSide(color: color, width: 3.5)
                : BorderSide.none,
            bottom: !isTop
                ? BorderSide(color: color, width: 3.5)
                : BorderSide.none,
            left: isLeft
                ? BorderSide(color: color, width: 3.5)
                : BorderSide.none,
            right: !isLeft
                ? BorderSide(color: color, width: 3.5)
                : BorderSide.none,
          ),
        ),
      ),
    );
  }
}
