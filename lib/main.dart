import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:bonsoir/bonsoir.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:http/http.dart' as http;
import 'package:obs_lan_display/updater.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

const String kMdnsServiceType = '_obsdisplay._tcp';
const int kDefaultServerPort = 8080;
const String kPrefLastEndpoint = 'last_server_endpoint';
const String kPrefFillCover = 'pref_fill_cover';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  await SystemChrome.setPreferredOrientations(const [
    DeviceOrientation.portraitUp,
  ]);
  runApp(const ObsLanDisplayApp());
}

class ObsLanDisplayApp extends StatelessWidget {
  const ObsLanDisplayApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'OBS 副屏',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: Colors.black,
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF38BDF8),
          secondary: Color(0xFF22C55E),
          surface: Color(0xFF111827),
        ),
      ),
      home: const DisplayScreen(),
    );
  }
}

class DiscoveredServer {
  final String name;
  final String host;
  final int port;
  final String whepPath;
  final String source;

  const DiscoveredServer({
    required this.name,
    required this.host,
    required this.port,
    this.whepPath = '/whep',
    required this.source,
  });

  String get key => '$host:$port';
  Uri get whepUri => Uri.parse('http://$host:$port$whepPath');
  Uri get infoUri => Uri.parse('http://$host:$port/api/info');
  Uri get applyDesktopUpdateUri =>
      Uri.parse('http://$host:$port/api/update/apply');
}

enum StageState {
  searching,
  connecting,
  waitingForObsStream,
  playing,
  reconnecting,
}

class DisplayScreen extends StatefulWidget {
  const DisplayScreen({super.key});

  @override
  State<DisplayScreen> createState() => _DisplayScreenState();
}

class _DisplayScreenState extends State<DisplayScreen>
    with WidgetsBindingObserver {
  final RTCVideoRenderer _renderer = RTCVideoRenderer();
  final AppAutoUpdater _appUpdater = AppAutoUpdater();
  bool _rendererReady = false;

  BonsoirDiscovery? _mdnsDiscovery;
  StreamSubscription<BonsoirDiscoveryEvent>? _mdnsSub;
  final Map<String, DiscoveredServer> _discovered = {};

  RTCPeerConnection? _pc;
  MediaStream? _remoteStream;
  DiscoveredServer? _activeServer;
  Uri? _activeWhepResourceUri;
  int _connGeneration = 0;
  final String _clientInstanceId = List<int>.generate(
    8,
    (_) => Random.secure().nextInt(256),
  ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  StageState _stage = StageState.searching;
  String _statusText = '正在局域网通过 mDNS 搜索桌面端...';

  bool _obsStreamActiveOnServer = false;
  int _lastServerEpoch = -1;
  bool _hasVideoFrames = false;

  ReadyAppUpdate? _readyAppUpdate;
  String? _desktopUpdateReadyVersion;
  bool _applyingDesktopUpdate = false;

  bool _fillCover = false;
  bool _audioMuted = true;
  bool _portraitLocked = true;
  bool _showHud = true;

  Timer? _probeTimer;
  Timer? _infoPollTimer;
  Timer? _hudAutoHideTimer;
  Timer? _reconnectTimer;
  bool _isConnecting = false;
  bool _disposed = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _applyImmersiveAndOrientation();
    WakelockPlus.enable();
    _appUpdater.readyUpdate.addListener(_onAppUpdateReady);
    _boot();
  }

  void _onAppUpdateReady() {
    if (_disposed) return;
    final update = _appUpdater.readyUpdate.value;
    setState(() {
      _readyAppUpdate = update;
      if (update != null) {
        // Reveal top HUD briefly (no modal blocking video!) so user sees 1-tap "立即更新"
        _showHud = true;
      }
    });
    if (update != null && _stage == StageState.playing) {
      _scheduleHudAutoHide(delayMs: 6000);
    }
  }

  Future<void> _boot() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedFill = prefs.getBool(kPrefFillCover);
      if (savedFill != null && !_disposed) {
        setState(() {
          _fillCover = savedFill;
        });
      }
    } catch (_) {}

    await _renderer.initialize();
    _renderer.onResize = () {
      if (_disposed) return;
      final w = _renderer.videoWidth;
      final h = _renderer.videoHeight;
      if (w > 0 && h > 0) {
        setState(() {
          _hasVideoFrames = true;
          _stage = StageState.playing;
          _statusText = '实时播放中 ($w×$h)';
        });
        _scheduleHudAutoHide();
      }
    };
    setState(() {
      _rendererReady = true;
    });

    unawaited(_appUpdater.start());
    await _startMdnsDiscovery();
    _startFallbackProbes();
  }

  void _applyImmersiveAndOrientation() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    if (_portraitLocked) {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
      ]);
    } else {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      WakelockPlus.enable();
      _appUpdater.checkAndStageSilently();
    }
  }

  Future<void> _startMdnsDiscovery() async {
    try {
      await _mdnsSub?.cancel();
      await _mdnsDiscovery?.stop();

      final discovery = BonsoirDiscovery(
        type: kMdnsServiceType,
        printLogs: false,
      );
      await discovery.initialize();
      _mdnsDiscovery = discovery;

      _mdnsSub = discovery.eventStream?.listen((event) {
        switch (event) {
          case BonsoirDiscoveryServiceFoundEvent(:final service):
            try {
              discovery.serviceResolver.resolveService(service);
            } catch (_) {}
          case BonsoirDiscoveryServiceResolvedEvent(:final service):
            _onMdnsServiceResolved(service);
          case BonsoirDiscoveryServiceUpdatedEvent(:final service):
            _onMdnsServiceResolved(service);
          case BonsoirDiscoveryServiceLostEvent(:final service):
            _onMdnsServiceLost(service);
          default:
            break;
        }
      });

      await discovery.start();
    } catch (e) {
      debugPrint('mDNS discovery error: $e');
    }
  }

  void _onMdnsServiceResolved(BonsoirService service) {
    if (_disposed) return;
    String? ipv4;
    for (final addr in service.hostAddresses) {
      final cleaned = addr.trim();
      if (cleaned.isNotEmpty && !cleaned.contains(':')) {
        ipv4 = cleaned;
        break;
      }
    }
    final host = ipv4 ?? service.hostname?.replaceAll(RegExp(r'\.$'), '');
    if (host == null || host.isEmpty || service.port <= 0) return;

    final displayName = service.attributes['name'] ?? service.name;
    final whepPath = service.attributes['path'] ?? '/whep';

    final server = DiscoveredServer(
      name: displayName,
      host: host,
      port: service.port,
      whepPath: whepPath,
      source: 'mDNS',
    );

    setState(() {
      _discovered[server.key] = server;
    });

    if (_activeServer == null && !_isConnecting) {
      _connectToServer(server);
    }
  }

  void _onMdnsServiceLost(BonsoirService service) {
    if (_disposed) return;
    for (final addr in service.hostAddresses) {
      _discovered.remove('$addr:${service.port}');
    }
    if (mounted) setState(() {});
  }

  void _startFallbackProbes() {
    _probeOnce();
    _probeTimer?.cancel();
    _probeTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (_activeServer == null && !_isConnecting) {
        _probeOnce();
      }
    });
  }

  Future<void> _probeOnce() async {
    if (_disposed || _activeServer != null || _isConnecting) return;

    final candidates = <MapEntry<String, String>>[
      const MapEntry('10.0.2.2:$kDefaultServerPort', '模拟器直连'),
      const MapEntry('127.0.0.1:$kDefaultServerPort', '本机回环'),
    ];

    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(kPrefLastEndpoint);
      if (saved != null && saved.contains(':')) {
        candidates.insert(0, MapEntry(saved, '历史记忆'));
      }
    } catch (_) {}

    for (final entry in candidates) {
      if (_disposed || _activeServer != null || _isConnecting) return;
      final server = await _verifyServerEndpoint(entry.key, entry.value);
      if (server != null) {
        if (_disposed) return;
        setState(() {
          _discovered[server.key] = server;
        });
        if (_activeServer == null && !_isConnecting) {
          _connectToServer(server);
          return;
        }
      }
    }
  }

  Future<DiscoveredServer?> _verifyServerEndpoint(
    String hostPort,
    String sourceLabel,
  ) async {
    final parts = hostPort.trim().split(':');
    final host = parts[0].trim();
    if (host.isEmpty) return null;
    final port = parts.length > 1
        ? (int.tryParse(parts[1].trim()) ?? kDefaultServerPort)
        : kDefaultServerPort;

    try {
      final uri = Uri.parse('http://$host:$port/api/info');
      final res = await http
          .get(uri)
          .timeout(const Duration(milliseconds: 900));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final serverName = (data['server_name'] as String?) ?? host;
        final whep = (data['whep_endpoint'] as String?) ?? '/whep';
        return DiscoveredServer(
          name: serverName,
          host: host,
          port: port,
          whepPath: whep,
          source: sourceLabel,
        );
      }
    } catch (_) {}
    return null;
  }

  Future<void> _connectToServer(DiscoveredServer server) async {
    if (_isConnecting || _disposed) return;
    _isConnecting = true;
    _reconnectTimer?.cancel();

    await _closePeerConnection();
    final int myGen = ++_connGeneration;

    if (!_disposed) {
      setState(() {
        _activeServer = server;
        _stage = StageState.connecting;
        _hasVideoFrames = false;
        _desktopUpdateReadyVersion = null;
        _applyingDesktopUpdate = false;
        _showHud = true;
        _statusText = '正在连接 ${server.name} (${server.host}:${server.port})...';
      });
    }

    try {
      final pc = await createPeerConnection({
        'iceServers': <Map<String, dynamic>>[],
        'sdpSemantics': 'unified-plan',
      });
      _pc = pc;

      await pc.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeVideo,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
      );
      await pc.addTransceiver(
        kind: RTCRtpMediaType.RTCRtpMediaTypeAudio,
        init: RTCRtpTransceiverInit(direction: TransceiverDirection.RecvOnly),
      );

      final gatherCompleter = Completer<void>();
      pc.onIceGatheringState = (RTCIceGatheringState state) {
        if (_disposed || myGen != _connGeneration || !identical(pc, _pc)) {
          return;
        }
        if (state == RTCIceGatheringState.RTCIceGatheringStateComplete &&
            !gatherCompleter.isCompleted) {
          gatherCompleter.complete();
        }
      };

      pc.onTrack = (RTCTrackEvent event) {
        if (_disposed || myGen != _connGeneration || !identical(pc, _pc)) {
          return;
        }
        if (event.track.kind == 'audio') {
          event.track.enabled = !_audioMuted;
        }
        if (event.streams.isNotEmpty) {
          final stream = event.streams.first;
          _remoteStream = stream;
          for (final audioTrack in stream.getAudioTracks()) {
            audioTrack.enabled = !_audioMuted;
          }
          setState(() {
            _renderer.srcObject = stream;
          });
        } else if (event.track.kind == 'video') {
          createLocalMediaStream('remote').then((ms) {
            if (_disposed || myGen != _connGeneration || !identical(pc, _pc)) {
              return;
            }
            ms.addTrack(event.track);
            _remoteStream = ms;
            setState(() {
              _renderer.srcObject = ms;
            });
          });
        }
      };

      pc.onIceConnectionState = (RTCIceConnectionState state) {
        if (_disposed || myGen != _connGeneration || !identical(pc, _pc)) {
          return;
        }
        debugPrint('WHEP ICE state (gen=$myGen): $state');
        if (state == RTCIceConnectionState.RTCIceConnectionStateConnected ||
            state == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
          setState(() {
            if (_hasVideoFrames) {
              _stage = StageState.playing;
            } else {
              _stage = StageState.waitingForObsStream;
              _statusText = '已连接 ${server.name} · 等待 OBS 推流画面...';
            }
          });
          _startServerInfoPolling(server, myGen);
        } else if (state == RTCIceConnectionState.RTCIceConnectionStateFailed ||
            state == RTCIceConnectionState.RTCIceConnectionStateDisconnected ||
            state == RTCIceConnectionState.RTCIceConnectionStateClosed) {
          _scheduleReconnect(server, '连接中断，正在自动重连...');
        }
      };

      final offer = await pc.createOffer();
      await pc.setLocalDescription(offer);

      await Future.any([
        gatherCompleter.future,
        Future<void>.delayed(const Duration(milliseconds: 300)),
      ]);

      final localDesc = await pc.getLocalDescription();
      final offerSdp = localDesc?.sdp ?? offer.sdp ?? '';

      final res = await http
          .post(
            server.whepUri,
            headers: {
              'Content-Type': 'application/sdp',
              'X-Viewer-Client-Id': _clientInstanceId,
            },
            body: offerSdp,
          )
          .timeout(const Duration(seconds: 4));

      if (res.statusCode != 200 && res.statusCode != 201) {
        throw Exception('WHEP HTTP ${res.statusCode}');
      }

      final location = res.headers['location'];
      if (location != null && location.isNotEmpty) {
        _activeWhepResourceUri = server.whepUri.resolve(location);
      }

      if (_disposed || myGen != _connGeneration) {
        await _closePeerConnection();
        return;
      }

      await pc.setRemoteDescription(RTCSessionDescription(res.body, 'answer'));

      if (server.host != '10.0.2.2' && server.host != '127.0.0.1') {
        SharedPreferences.getInstance().then((prefs) {
          prefs.setString(kPrefLastEndpoint, server.key);
        });
      }
    } catch (e) {
      debugPrint('Connect WHEP failed: $e');
      if (myGen == _connGeneration) {
        _scheduleReconnect(server, '连接桌面端失败，正在重试...');
      }
    } finally {
      _isConnecting = false;
    }
  }

  void _startServerInfoPolling(DiscoveredServer server, int gen) {
    _infoPollTimer?.cancel();
    _pollServerInfoOnce(server, gen);
    _infoPollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      _pollServerInfoOnce(server, gen);
    });
  }

  Future<void> _pollServerInfoOnce(DiscoveredServer server, int gen) async {
    if (_disposed ||
        gen != _connGeneration ||
        _activeServer?.key != server.key) {
      return;
    }
    try {
      final res = await http
          .get(server.infoUri)
          .timeout(const Duration(milliseconds: 1500));
      if (res.statusCode == 200 && !_disposed) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final active = (data['stream_active'] as bool?) ?? false;
        final epoch = (data['stream_epoch'] as num?)?.toInt() ?? 0;
        final serverProto = (data['protocol_version'] as num?)?.toInt() ?? 1;
        final desktopUpdateVer = data['update_ready_version'] as String?;

        if (_lastServerEpoch != -1 && epoch != _lastServerEpoch && active) {
          _lastServerEpoch = epoch;
        } else {
          _lastServerEpoch = epoch;
        }

        final w = _renderer.videoWidth;
        final h = _renderer.videoHeight;

        setState(() {
          _obsStreamActiveOnServer = active;
          _desktopUpdateReadyVersion = desktopUpdateVer;
          if (serverProto > kClientProtocolVersion) {
            _statusText = '桌面端协议已升级，请点击更新手机 App';
            _showHud = true;
          } else if (active && w > 0 && h > 0) {
            if (!_hasVideoFrames) {
              _hasVideoFrames = true;
              _scheduleHudAutoHide();
            }
            _stage = StageState.playing;
            _statusText = '实时播放中 ($w×$h)';
          } else if (!active) {
            _stage = StageState.waitingForObsStream;
            _showHud = true;
            _statusText = '已连接 ${server.name} · 等待 OBS 点击“开始直播”';
          }
        });
      }
    } catch (_) {
      if (gen == _connGeneration) {
        _scheduleReconnect(server, '桌面服务端断开，正在重连...');
      }
    }
  }

  Future<void> _installMobileAppUpdate() async {
    if (_readyAppUpdate == null) return;
    try {
      await _appUpdater.installReadyUpdate();
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('拉起安装器失败: $e')));
    }
  }

  Future<void> _triggerDesktopServerUpdate() async {
    final server = _activeServer;
    if (server == null || _applyingDesktopUpdate) return;
    setState(() {
      _applyingDesktopUpdate = true;
      _statusText = '正在重启升级桌面端至 v$_desktopUpdateReadyVersion...';
    });
    try {
      await http
          .post(server.applyDesktopUpdateUri)
          .timeout(const Duration(seconds: 3));
    } catch (_) {}
    _scheduleReconnect(server, '桌面端正在重启升级，即将自动恢复连接...');
  }

  void _scheduleReconnect(DiscoveredServer server, String reason) {
    if (_disposed) return;
    _infoPollTimer?.cancel();
    setState(() {
      _stage = StageState.reconnecting;
      _hasVideoFrames = false;
      _showHud = true;
      _statusText = reason;
    });

    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(const Duration(milliseconds: 1500), () async {
      if (_disposed) return;
      final verified = await _verifyServerEndpoint(server.key, server.source);
      if (verified != null) {
        _connectToServer(verified);
      } else {
        await _closePeerConnection();
        if (_disposed) return;
        setState(() {
          _activeServer = null;
          _stage = StageState.searching;
          _statusText = '桌面端已离线，正在通过 mDNS 重新搜索...';
        });
      }
    });
  }

  void _scheduleHudAutoHide({int delayMs = 2800}) {
    _hudAutoHideTimer?.cancel();
    _hudAutoHideTimer = Timer(Duration(milliseconds: delayMs), () {
      if (!_disposed && _stage == StageState.playing && mounted) {
        setState(() {
          _showHud = false;
        });
      }
    });
  }

  void _onScreenTap() {
    setState(() {
      _showHud = !_showHud;
    });
    if (_showHud && _stage == StageState.playing) {
      _scheduleHudAutoHide();
    }
  }

  void _toggleFillMode() {
    setState(() {
      _fillCover = !_fillCover;
      _showHud = true;
    });
    SharedPreferences.getInstance().then((prefs) {
      prefs.setBool(kPrefFillCover, _fillCover);
    });
    if (_stage == StageState.playing) _scheduleHudAutoHide();
  }

  void _toggleAudioMute() {
    setState(() {
      _audioMuted = !_audioMuted;
      if (_remoteStream != null) {
        for (final t in _remoteStream!.getAudioTracks()) {
          t.enabled = !_audioMuted;
        }
      }
    });
    if (_stage == StageState.playing) _scheduleHudAutoHide();
  }

  void _toggleOrientationLock() {
    setState(() {
      _portraitLocked = !_portraitLocked;
    });
    _applyImmersiveAndOrientation();
    if (_stage == StageState.playing) _scheduleHudAutoHide();
  }

  Future<void> _showManualConnectDialog() async {
    _hudAutoHideTimer?.cancel();
    final controller = TextEditingController(
      text: _activeServer?.key ?? '192.168.1.100:$kDefaultServerPort',
    );

    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF18181B),
        title: const Text('手动连接桌面端'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '正常情况下 mDNS 会自动发现电脑。若路由器开启了 AP 隔离，可手动输入电脑 IP:端口：',
              style: TextStyle(fontSize: 13, color: Colors.white70),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: controller,
              autofocus: true,
              decoration: const InputDecoration(
                hintText: '例如 192.168.1.100:8080',
                border: OutlineInputBorder(),
                isDense: true,
              ),
              onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text.trim()),
            child: const Text('连接'),
          ),
        ],
      ),
    );

    if (result != null && result.isNotEmpty) {
      final verified = await _verifyServerEndpoint(result, '手动指定');
      if (verified != null) {
        _connectToServer(verified);
      } else {
        final parts = result.split(':');
        final host = parts[0].trim();
        final port = parts.length > 1
            ? (int.tryParse(parts[1].trim()) ?? kDefaultServerPort)
            : kDefaultServerPort;
        _connectToServer(
          DiscoveredServer(name: host, host: host, port: port, source: '手动指定'),
        );
      }
    }
  }

  Future<void> _closePeerConnection() async {
    _connGeneration++;
    _infoPollTimer?.cancel();
    try {
      _renderer.srcObject = null;
    } catch (_) {}

    final oldSessionUri = _activeWhepResourceUri;
    _activeWhepResourceUri = null;
    if (oldSessionUri != null) {
      unawaited(
        http
            .delete(oldSessionUri)
            .timeout(const Duration(seconds: 2))
            .then<void>((_) {}, onError: (_) {}),
      );
    }

    final oldPc = _pc;
    _pc = null;
    _remoteStream = null;
    if (oldPc != null) {
      // Detach callbacks BEFORE closing so async Closed state never triggers a spurious reconnect!
      oldPc.onIceConnectionState = null;
      oldPc.onTrack = null;
      oldPc.onIceGatheringState = null;
      try {
        await oldPc.close();
      } catch (_) {}
    }
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _appUpdater.readyUpdate.removeListener(_onAppUpdateReady);
    _appUpdater.dispose();
    _probeTimer?.cancel();
    _infoPollTimer?.cancel();
    _hudAutoHideTimer?.cancel();
    _reconnectTimer?.cancel();
    _mdnsSub?.cancel();
    _mdnsDiscovery?.stop();
    _closePeerConnection();
    _renderer.dispose();
    WakelockPlus.disable();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bool showVideo =
        _rendererReady &&
        _renderer.srcObject != null &&
        (_obsStreamActiveOnServer || _hasVideoFrames);

    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _onScreenTap,
        onDoubleTap: _toggleFillMode,
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (_rendererReady)
              AnimatedOpacity(
                opacity: showVideo ? 1.0 : 0.0,
                duration: const Duration(milliseconds: 220),
                child: RTCVideoView(
                  _renderer,
                  objectFit: _fillCover
                      ? RTCVideoViewObjectFit.RTCVideoViewObjectFitCover
                      : RTCVideoViewObjectFit.RTCVideoViewObjectFitContain,
                  filterQuality: FilterQuality.medium,
                ),
              ),
            if (!showVideo) _buildWaitingPlaceholder(),
            AnimatedPositioned(
              duration: const Duration(milliseconds: 220),
              curve: Curves.easeOutCubic,
              top: _showHud ? 12 : -150,
              left: 12,
              right: 12,
              child: SafeArea(bottom: false, child: _buildTopHud()),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildWaitingPlaceholder() {
    final server = _activeServer;
    final servers = _discovered.values.toList();
    final appUpdate = _readyAppUpdate;
    final desktopUpdate = _desktopUpdateReadyVersion;

    return Center(
      child: Container(
        constraints: const BoxConstraints(maxWidth: 480),
        margin: const EdgeInsets.symmetric(horizontal: 24),
        padding: const EdgeInsets.all(24),
        decoration: BoxDecoration(
          color: const Color(0xFF111827).withValues(alpha: 0.88),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: Colors.white12),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 34,
              height: 34,
              child: CircularProgressIndicator(
                strokeWidth: 2.8,
                color: _stage == StageState.waitingForObsStream
                    ? const Color(0xFF22C55E)
                    : const Color(0xFF38BDF8),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              _stage == StageState.waitingForObsStream
                  ? '已自动连接到桌面端 (${server?.name ?? ""})'
                  : 'OBS 局域网低延迟副屏 (v${_appUpdater.currentVersion})',
              style: const TextStyle(
                fontSize: 17,
                fontWeight: FontWeight.w600,
                color: Colors.white,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              _stage == StageState.waitingForObsStream
                  ? '电脑端 OBS 设置 -> 直播 -> 服务选 WHIP\n服务器填 http://127.0.0.1:${server?.port ?? 8080}/whip 后点“开始直播”，画面将自动全屏显示'
                  : _statusText,
              style: const TextStyle(
                fontSize: 13,
                color: Colors.white70,
                height: 1.45,
              ),
              textAlign: TextAlign.center,
            ),
            if (appUpdate != null && appUpdate.apkPath != null) ...[
              const SizedBox(height: 14),
              FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF16A34A),
                  foregroundColor: Colors.white,
                ),
                onPressed: _installMobileAppUpdate,
                icon: const Icon(Icons.system_update, size: 18),
                label: Text('App 新版 v${appUpdate.version} 已下载就绪 · 立即更新'),
              ),
            ],
            if (desktopUpdate != null && !_applyingDesktopUpdate) ...[
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: _triggerDesktopServerUpdate,
                icon: const Icon(Icons.restart_alt, size: 18),
                label: Text('桌面端新版 v$desktopUpdate 已就绪 · 点击重启更新'),
              ),
            ],
            if (servers.length > 1) ...[
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: servers.map((s) {
                  final selected = s.key == _activeServer?.key;
                  return ActionChip(
                    avatar: Icon(
                      selected ? Icons.check_circle : Icons.desktop_windows,
                      size: 16,
                    ),
                    label: Text('${s.name} (${s.source})'),
                    onPressed: () => _connectToServer(s),
                  );
                }).toList(),
              ),
            ],
            const SizedBox(height: 16),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                OutlinedButton.icon(
                  onPressed: _showManualConnectDialog,
                  icon: const Icon(Icons.edit_outlined, size: 16),
                  label: const Text('手动指定 IP'),
                ),
                const SizedBox(width: 10),
                TextButton.icon(
                  onPressed: () {
                    _startMdnsDiscovery();
                    _probeOnce();
                    _appUpdater.checkAndStageSilently();
                  },
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('重新扫描'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTopHud() {
    final Color dotColor = switch (_stage) {
      StageState.playing => const Color(0xFF22C55E),
      StageState.waitingForObsStream => const Color(0xFF38BDF8),
      StageState.connecting || StageState.searching => const Color(0xFFF59E0B),
      StageState.reconnecting => const Color(0xFFEF4444),
    };

    final appUpdate = _readyAppUpdate;
    final desktopUpdate = _desktopUpdateReadyVersion;
    final hasUpdatePills =
        (appUpdate != null && appUpdate.apkPath != null) ||
        (desktopUpdate != null && !_applyingDesktopUpdate);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Flexible(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.72),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: Colors.white12),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: dotColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 7),
                    Flexible(
                      child: Text(
                        _activeServer != null
                            ? '${_activeServer!.name} · $_statusText'
                            : _statusText,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.72),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: Colors.white12),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: _fillCover ? '切换为完整比例 (双击屏幕)' : '切换为无黑边铺满 (双击屏幕)',
                    onPressed: _toggleFillMode,
                    icon: Icon(
                      _fillCover ? Icons.fit_screen : Icons.aspect_ratio,
                      size: 18,
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: _audioMuted ? '取消静音' : '静音',
                    onPressed: _toggleAudioMute,
                    icon: Icon(
                      _audioMuted ? Icons.volume_off : Icons.volume_up,
                      size: 18,
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: _portraitLocked
                        ? '当前竖屏 (点击切换横屏)'
                        : '当前横屏 (点击切换竖屏)',
                    onPressed: _toggleOrientationLock,
                    icon: Icon(
                      _portraitLocked
                          ? Icons.stay_current_portrait
                          : Icons.stay_current_landscape,
                      size: 18,
                    ),
                  ),
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    tooltip: '手动输入服务端 IP',
                    onPressed: _showManualConnectDialog,
                    icon: const Icon(Icons.lan_outlined, size: 18),
                  ),
                ],
              ),
            ),
          ],
        ),
        if (hasUpdatePills) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            children: [
              if (appUpdate != null && appUpdate.apkPath != null)
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF16A34A),
                    foregroundColor: Colors.white,
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                  ),
                  onPressed: _installMobileAppUpdate,
                  icon: const Icon(Icons.system_update, size: 16),
                  label: Text(
                    '立即更新 v${appUpdate.version}',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              if (desktopUpdate != null && !_applyingDesktopUpdate)
                FilledButton.tonalIcon(
                  style: FilledButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                  ),
                  onPressed: _triggerDesktopServerUpdate,
                  icon: const Icon(Icons.restart_alt, size: 16),
                  label: Text(
                    '更新桌面端 v$desktopUpdate',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }
}
