import 'package:material_ui/material_ui.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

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
  bool _torchOn = false;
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
    if (widget.scannerBuilder == null) {
      _scannerController = MobileScannerController(
        formats: const <BarcodeFormat>[BarcodeFormat.qrCode],
        detectionSpeed: DetectionSpeed.noDuplicates,
      );
    }
  }

  @override
  void dispose() {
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
      setState(() {
        _scanError = _translatePairingError(error.code);
        _scanLocked = false;
      });
    } catch (_) {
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
    try {
      await controller.toggleTorch();
      if (mounted) {
        setState(() {
          _torchOn = !_torchOn;
        });
      }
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
    return Scaffold(
      appBar: AppBar(
        title: const Text('配對電腦'),
        bottom: TabBar(
          controller: _tabController,
          tabs: const <Widget>[
            Tab(icon: Icon(Icons.qr_code_scanner), text: '掃描 QR Code'),
            Tab(icon: Icon(Icons.edit_note), text: '手動輸入'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: <Widget>[
          _buildScannerTab(context),
          _buildManualTab(context),
        ],
      ),
    );
  }

  Widget _buildScannerTab(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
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
              Center(
                child: Container(
                  width: 240,
                  height: 240,
                  decoration: BoxDecoration(
                    border: Border.all(color: colorScheme.primary, width: 2.5),
                    borderRadius: BorderRadius.circular(16),
                  ),
                ),
              ),
              Positioned(
                top: 16,
                right: 16,
                child: FilledButton.tonalIcon(
                  onPressed: _toggleTorch,
                  icon: Icon(
                    _torchOn ? Icons.flash_on : Icons.flash_off,
                  ),
                  label: Text(_torchOn ? '關閉手電筒' : '開啟手電筒'),
                ),
              ),
            ],
          ),
        ),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(16),
          color: const Color(0xFF161B22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              const Text(
                '請在電腦端系統匣開啟「配對與設定頁」，並將鏡頭對準畫面上的 QR Code。',
                style: TextStyle(fontSize: 14),
              ),
              if (_scanError != null) ...<Widget>[
                const SizedBox(height: 10),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: const Color(0xFF3A1A1A),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: const Color(0xFFF85149)),
                  ),
                  child: Text(
                    _scanError!,
                    style: const TextStyle(color: Color(0xFFFFA198)),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildManualTab(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Form(
        key: _formKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const Text(
              '若無法使用相機掃描，可直接複製電腦端配對頁顯示的連線資訊填入下方欄位。',
              style: TextStyle(color: Color(0xFF9DA7B3)),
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
              onPressed: _submitManualForm,
              icon: const Icon(Icons.link),
              label: const Text('儲存並開始連線'),
            ),
          ],
        ),
      ),
    );
  }
}
