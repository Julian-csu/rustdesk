import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:bot_toast/bot_toast.dart';
import 'package:flutter/material.dart';

import '../../common.dart';
import '../../common/widgets/dialog.dart';
import '../../consts.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';

/// Policy for suppressing transient disconnect warning dialogs during remote
/// OS user/session switches while still driving automatic reconnect.
class WfSilentReconnect {
  static const int maxSilentWindowSecs = 35;

  static bool shouldSuppressWarning({
    required String? type,
    required String? title,
    required String? text,
    required bool hasRetry,
    required bool peerWasConnected,
  }) {
    if (!peerWasConnected) return false;
    final t = (type ?? '').toLowerCase();
    final ti = (title ?? '').toLowerCase();
    if (ti == 'login error' && !hasRetry) return false;
    final isDisconnectClass =
        t == 'error' || t == 'restarting-show' || ti == 'connection error';
    if (!isDisconnectClass) return false;
    if (hasRetry) return true;
    final tx = (text ?? '').toLowerCase();
    return tx.contains('reset by the peer') ||
        tx.contains('remote desktop is offline') ||
        tx.contains('please try later') ||
        tx.contains('connection reset') ||
        tx.contains('connection closed') ||
        tx.contains('early eof') ||
        tx.contains('failed to connect via rendezvous server') ||
        tx.contains('failed to connect to rendezvous server') ||
        tx.contains('failed to connect to relay server') ||
        tx.contains('timed out') ||
        tx.contains('timeout');
  }

  static int nextDelaySeconds(int attempt) {
    if (attempt <= 1) return 1;
    if (attempt <= 3) return 2;
    return 3;
  }
}

class WfAccountCredential {
  final String id;
  final String label;
  final String username;
  final String password;
  final bool sendUsername;

  const WfAccountCredential({
    required this.id,
    required this.label,
    required this.username,
    required this.password,
    this.sendUsername = false,
  });

  WfAccountCredential copyWith({
    String? label,
    String? username,
    String? password,
    bool? sendUsername,
  }) {
    return WfAccountCredential(
      id: id,
      label: label ?? this.label,
      username: username ?? this.username,
      password: password ?? this.password,
      sendUsername: sendUsername ?? this.sendUsername,
    );
  }
}

class WfQuickLoginBarPrefs {
  final double? xFrac;
  final double? yFrac;
  final bool pinned;

  const WfQuickLoginBarPrefs({
    this.xFrac,
    this.yFrac,
    this.pinned = false,
  });

  bool get hasCustomPos => xFrac != null && yFrac != null;

  WfQuickLoginBarPrefs copyWith({
    double? xFrac,
    double? yFrac,
    bool? pinned,
    bool clearPos = false,
  }) {
    return WfQuickLoginBarPrefs(
      xFrac: clearPos ? null : (xFrac ?? this.xFrac),
      yFrac: clearPos ? null : (yFrac ?? this.yFrac),
      pinned: pinned ?? this.pinned,
    );
  }

  Map<String, dynamic> toJson() => {
        if (xFrac != null) 'xFrac': xFrac,
        if (yFrac != null) 'yFrac': yFrac,
        'pinned': pinned,
      };

  factory WfQuickLoginBarPrefs.fromJson(Map<String, dynamic> raw) {
    final x = raw['xFrac'];
    final y = raw['yFrac'];
    return WfQuickLoginBarPrefs(
      xFrac: x is num ? x.toDouble().clamp(0.0, 1.0).toDouble() : null,
      yFrac: y is num ? y.toDouble().clamp(0.0, 1.0).toDouble() : null,
      pinned: raw['pinned'] == true,
    );
  }
}

/// Per-peer encrypted local credential store.
/// - Windows: DPAPI CurrentUser (`ProtectedData`) in %APPDATA%\RustDesk\config\wf_quick_login_v1.json
/// - macOS: metadata JSON in ~/Library/Preferences/com.carriez.RustDesk/ + password in Keychain
class WfQuickLoginStore {
  WfQuickLoginStore._();

  static final WfQuickLoginStore instance = WfQuickLoginStore._();
  static const String _keychainService = 'wf.rustdesk.quicklogin';

  final ValueNotifier<int> revision = ValueNotifier<int>(0);
  final Map<String, List<WfAccountCredential>> _cache = {};
  final Map<String, WfQuickLoginBarPrefs> _barPrefs = {};
  final Set<String> _loadedPeers = {};
  final Set<String> _loadingPeers = {};
  final Set<String> _manualShownPeers = {};
  final Set<String> _hiddenPeers = {};
  Future<void> _ioChain = Future<void>.value();
  bool _sending = false;

  static bool isLoginWindowUser(String username) {
    final u = username.trim().toLowerCase();
    return u.isEmpty ||
        u == 'root' ||
        u == 'loginwindow' ||
        u == '_windowserver';
  }

  bool isLoginWindowActive(PeerInfo pi) {
    return pi.isSet.value &&
        pi.platform == kPeerPlatformMacOS &&
        isLoginWindowUser(pi.username);
  }

  WfQuickLoginBarPrefs getBarPrefs(String peerId) {
    return _barPrefs[peerId] ?? const WfQuickLoginBarPrefs();
  }

  bool isBarVisible(String peerId, PeerInfo pi) {
    if (!pi.isSet.value || getCached(peerId).isEmpty) return false;
    if (_manualShownPeers.contains(peerId)) return true;
    final prefs = getBarPrefs(peerId);
    if (prefs.pinned && !_hiddenPeers.contains(peerId)) return true;
    if (isLoginWindowActive(pi) && !_hiddenPeers.contains(peerId)) return true;
    return false;
  }

  void notifyLoginWindowTransition(String peerId, bool enteredLoginWindow) {
    if (enteredLoginWindow) {
      _hiddenPeers.remove(peerId);
    }
  }

  Future<void> onToolbarKeyPressed(
    String peerId,
    OverlayDialogManager dialogManager,
    PeerInfo pi,
  ) async {
    await ensureLoaded(peerId);
    if (getCached(peerId).isEmpty) {
      showWfQuickLoginManagerDialog(peerId, dialogManager);
      return;
    }
    if (isBarVisible(peerId, pi)) {
      _manualShownPeers.remove(peerId);
      _hiddenPeers.add(peerId);
    } else {
      _hiddenPeers.remove(peerId);
      _manualShownPeers.add(peerId);
    }
    revision.value++;
  }

  void dismissBar(String peerId) {
    _manualShownPeers.remove(peerId);
    _hiddenPeers.add(peerId);
    revision.value++;
  }

  void onQuickFillCompleted(String peerId) {
    if (!getBarPrefs(peerId).pinned && _manualShownPeers.contains(peerId)) {
      _manualShownPeers.remove(peerId);
      revision.value++;
    }
  }

  Future<void> updateBarPosition(
      String peerId, double xFrac, double yFrac) async {
    final next = getBarPrefs(peerId).copyWith(
      xFrac: xFrac.clamp(0.0, 1.0).toDouble(),
      yFrac: yFrac.clamp(0.0, 1.0).toDouble(),
    );
    _barPrefs[peerId] = next;
    revision.value++;
    await _saveBarPrefsToDisk(peerId, next);
  }

  Future<void> resetBarPosition(String peerId) async {
    final next = getBarPrefs(peerId).copyWith(clearPos: true);
    _barPrefs[peerId] = next;
    revision.value++;
    await _saveBarPrefsToDisk(peerId, next);
  }

  Future<void> toggleBarPinned(String peerId) async {
    final cur = getBarPrefs(peerId);
    final next = cur.copyWith(pinned: !cur.pinned);
    _barPrefs[peerId] = next;
    if (next.pinned) {
      _hiddenPeers.remove(peerId);
    }
    revision.value++;
    await _saveBarPrefsToDisk(peerId, next);
  }

  List<WfAccountCredential> getCached(String peerId) {
    return List.unmodifiable(_cache[peerId] ?? const <WfAccountCredential>[]);
  }

  Future<void> ensureLoaded(String peerId) async {
    if (isWeb || peerId.isEmpty) return;
    if (_loadedPeers.contains(peerId) || _loadingPeers.contains(peerId)) return;
    _loadingPeers.add(peerId);
    try {
      final list = await _loadPeerFromDisk(peerId);
      _cache[peerId] = list;
      _loadedPeers.add(peerId);
      revision.value++;
    } finally {
      _loadingPeers.remove(peerId);
    }
  }

  Future<void> upsertAccount(String peerId, WfAccountCredential cred) async {
    await ensureLoaded(peerId);
    final list = List<WfAccountCredential>.from(_cache[peerId] ?? const []);
    final idx = list.indexWhere((e) => e.id == cred.id);
    if (idx >= 0) {
      list[idx] = cred;
    } else {
      list.add(cred);
    }
    _cache[peerId] = list;
    _loadedPeers.add(peerId);
    await _savePeerToDisk(peerId, list);
    revision.value++;
  }

  Future<void> deleteAccount(String peerId, String accountId) async {
    await ensureLoaded(peerId);
    final list = List<WfAccountCredential>.from(_cache[peerId] ?? const []);
    list.removeWhere((e) => e.id == accountId);
    _cache[peerId] = list;
    _loadedPeers.add(peerId);
    if (isMacOS) {
      await _macDeleteKeychainPassword(peerId, accountId);
    }
    await _savePeerToDisk(peerId, list);
    revision.value++;
  }

  Future<void> fillAccount(
      SessionID sessionId, WfAccountCredential acc) async {
    if (_sending) return;
    if (acc.password.isEmpty) {
      BotToast.showText(text: '该账户尚未设置密码');
      return;
    }
    _sending = true;
    try {
      if (acc.sendUsername && acc.username.isNotEmpty) {
        await bind.sessionInputString(
            sessionId: sessionId, value: acc.username);
        await Future.delayed(const Duration(milliseconds: 90));
        await bind.sessionInputKey(
          sessionId: sessionId,
          name: 'VK_TAB',
          down: false,
          press: true,
          alt: false,
          ctrl: false,
          shift: false,
          command: false,
        );
        await Future.delayed(const Duration(milliseconds: 110));
      }
      await bind.sessionInputString(sessionId: sessionId, value: acc.password);
      await Future.delayed(const Duration(milliseconds: 90));
      await bind.sessionInputKey(
        sessionId: sessionId,
        name: 'VK_RETURN',
        down: false,
        press: true,
        alt: false,
        ctrl: false,
        shift: false,
        command: false,
      );
      BotToast.showText(text: '已发送 ${acc.label} 登录密码');
    } catch (e) {
      debugPrint('WfQuickLogin fillAccount failed: $e');
      BotToast.showText(text: '发送密码失败: $e');
    } finally {
      _sending = false;
    }
  }

  String? _storeFilePath() {
    if (isWindows) {
      final appData = Platform.environment['APPDATA'];
      if (appData == null || appData.isEmpty) return null;
      return '$appData\\RustDesk\\config\\wf_quick_login_v1.json';
    }
    if (isMacOS) {
      final home = Platform.environment['HOME'];
      if (home == null || home.isEmpty) return null;
      return '$home/Library/Preferences/com.carriez.RustDesk/wf_quick_login_v1.json';
    }
    return null;
  }

  Future<Map<String, dynamic>> _readRootJson() async {
    final path = _storeFilePath();
    if (path == null) return {'version': 1, 'peers': <String, dynamic>{}};
    final f = File(path);
    if (!await f.exists()) {
      return {'version': 1, 'peers': <String, dynamic>{}};
    }
    try {
      final raw = json.decode(await f.readAsString());
      if (raw is Map<String, dynamic>) {
        if (raw['peers'] is! Map) {
          raw['peers'] = <String, dynamic>{};
        }
        return raw;
      }
    } catch (e) {
      debugPrint('WfQuickLoginStore read error: $e');
    }
    return {'version': 1, 'peers': <String, dynamic>{}};
  }

  Future<void> _writeRootJson(Map<String, dynamic> root) async {
    final path = _storeFilePath();
    if (path == null) return;
    final f = File(path);
    await f.parent.create(recursive: true);
    final tmp = File('$path.tmp');
    await tmp.writeAsString(const JsonEncoder.withIndent('  ').convert(root));
    await tmp.rename(path);
  }

  Future<T> _enqueueIo<T>(Future<T> Function() op) {
    final next = _ioChain.then((_) => op());
    _ioChain = next.then((_) {}, onError: (_) {});
    return next;
  }

  Future<List<WfAccountCredential>> _loadPeerFromDisk(String peerId) async {
    final root = await _readRootJson();
    final rawBarPrefs = root['barPrefs'];
    if (rawBarPrefs is Map && rawBarPrefs[peerId] is Map) {
      _barPrefs[peerId] = WfQuickLoginBarPrefs.fromJson(
        Map<String, dynamic>.from(rawBarPrefs[peerId] as Map),
      );
    } else {
      _barPrefs.putIfAbsent(peerId, () => const WfQuickLoginBarPrefs());
    }
    final peers = root['peers'];
    if (peers is! Map) return [];
    final items = peers[peerId];
    if (items is! List) return [];
    final out = <WfAccountCredential>[];
    for (final raw in items) {
      if (raw is! Map) continue;
      final id = (raw['id'] ?? '').toString();
      final label = (raw['label'] ?? '').toString();
      final username = (raw['username'] ?? '').toString();
      final sendUsername = raw['sendUsername'] == true;
      if (id.isEmpty || label.isEmpty) continue;
      String pwd = '';
      if (isWindows) {
        final cipher = (raw['dpapi'] ?? '').toString();
        if (cipher.isNotEmpty) {
          pwd = await _winDpapiUnprotect(cipher) ?? '';
        }
      } else if (isMacOS) {
        pwd = await _macReadKeychainPassword(peerId, id) ?? '';
      }
      out.add(WfAccountCredential(
        id: id,
        label: label,
        username: username,
        password: pwd,
        sendUsername: sendUsername,
      ));
    }
    return out;
  }

  Future<void> _savePeerToDisk(
      String peerId, List<WfAccountCredential> list) async {
    final encoded = <Map<String, dynamic>>[];
    for (final acc in list) {
      final entry = <String, dynamic>{
        'id': acc.id,
        'label': acc.label,
        'username': acc.username,
        'sendUsername': acc.sendUsername,
      };
      if (isWindows) {
        final cipher = await _winDpapiProtect(acc.password);
        if (cipher == null) {
          throw StateError('Windows DPAPI 加密失败，未保存明文密码');
        }
        entry['dpapi'] = cipher;
      } else if (isMacOS) {
        final ok =
            await _macWriteKeychainPassword(peerId, acc.id, acc.password);
        if (!ok) {
          throw StateError('macOS Keychain 写入失败，未保存明文密码');
        }
      }
      encoded.add(entry);
    }
    await _enqueueIo(() async {
      final root = await _readRootJson();
      final peers = Map<String, dynamic>.from(root['peers'] as Map? ?? {});
      peers[peerId] = encoded;
      root['version'] = 1;
      root['peers'] = peers;
      await _writeRootJson(root);
    });
  }

  Future<void> _saveBarPrefsToDisk(
      String peerId, WfQuickLoginBarPrefs prefs) async {
    await _enqueueIo(() async {
      final root = await _readRootJson();
      final barPrefs =
          Map<String, dynamic>.from(root['barPrefs'] as Map? ?? {});
      barPrefs[peerId] = prefs.toJson();
      root['version'] = 1;
      root['barPrefs'] = barPrefs;
      await _writeRootJson(root);
    });
  }

  Future<String?> _runPsEncoded(
      String script, Map<String, String> env) async {
    final utf16 = <int>[];
    for (final unit in script.codeUnits) {
      utf16.add(unit & 0xff);
      utf16.add((unit >> 8) & 0xff);
    }
    final b64 = base64Encode(utf16);
    final res = await Process.run(
      'powershell.exe',
      ['-NoProfile', '-NonInteractive', '-EncodedCommand', b64],
      environment: env,
    );
    if (res.exitCode != 0) {
      debugPrint('PowerShell DPAPI failed (${res.exitCode}): ${res.stderr}');
      return null;
    }
    return res.stdout.toString().trim();
  }

  Future<String?> _winDpapiProtect(String plain) async {
    const script = r'''
Add-Type -AssemblyName System.Security
$plain = $env:WF_DPAPI_IN
if ($null -eq $plain) { exit 2 }
$bytes = [System.Text.Encoding]::UTF8.GetBytes($plain)
$enc = [System.Security.Cryptography.ProtectedData]::Protect(
  $bytes, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser
)
[Convert]::ToBase64String($enc)
''';
    return _runPsEncoded(script, {'WF_DPAPI_IN': plain});
  }

  Future<String?> _winDpapiUnprotect(String cipherB64) async {
    const script = r'''
Add-Type -AssemblyName System.Security
$b64 = $env:WF_DPAPI_CIPHER
if ([string]::IsNullOrEmpty($b64)) { exit 2 }
$enc = [Convert]::FromBase64String($b64)
$dec = [System.Security.Cryptography.ProtectedData]::Unprotect(
  $enc, $null, [System.Security.Cryptography.DataProtectionScope]::CurrentUser
)
[Convert]::ToBase64String($dec)
''';
    final plainB64 = await _runPsEncoded(script, {'WF_DPAPI_CIPHER': cipherB64});
    if (plainB64 == null || plainB64.isEmpty) return null;
    try {
      return utf8.decode(base64Decode(plainB64));
    } catch (_) {
      return null;
    }
  }

  String _keychainAccount(String peerId, String accountId) =>
      '$peerId:$accountId';

  Future<bool> _macWriteKeychainPassword(
      String peerId, String accountId, String password) async {
    final res = await Process.run('/usr/bin/security', [
      'add-generic-password',
      '-U',
      '-s',
      _keychainService,
      '-a',
      _keychainAccount(peerId, accountId),
      '-w',
      password,
    ]);
    return res.exitCode == 0;
  }

  Future<String?> _macReadKeychainPassword(
      String peerId, String accountId) async {
    final res = await Process.run('/usr/bin/security', [
      'find-generic-password',
      '-s',
      _keychainService,
      '-a',
      _keychainAccount(peerId, accountId),
      '-w',
    ]);
    if (res.exitCode != 0) return null;
    return res.stdout.toString().replaceFirst(RegExp(r'\r?\n$'), '');
  }

  Future<void> _macDeleteKeychainPassword(
      String peerId, String accountId) async {
    await Process.run('/usr/bin/security', [
      'delete-generic-password',
      '-s',
      _keychainService,
      '-a',
      _keychainAccount(peerId, accountId),
    ]);
  }
}

void showWfQuickLoginManagerDialog(
    String peerId, OverlayDialogManager dialogManager) {
  WfQuickLoginStore.instance.ensureLoaded(peerId);
  dialogManager.show(
    tag: 'wf-quick-login-mgr-$peerId',
    (setState, close, context) {
      return CustomAlertDialog(
        title: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.vpn_key_rounded, color: MyTheme.accent),
            const SizedBox(width: 8),
            const Text('本机系统账户快捷登录'),
          ],
        ),
        contentBoxConstraints: const BoxConstraints(maxWidth: 460),
        content: ValueListenableBuilder<int>(
          valueListenable: WfQuickLoginStore.instance.revision,
          builder: (ctx, _, __) {
            final creds = WfQuickLoginStore.instance.getCached(peerId);
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '设备 $peerId 的系统登录密码仅通过系统加密存储在你自己的电脑本机，不会同步或上传。',
                  style: Theme.of(ctx).textTheme.bodySmall,
                ),
                const SizedBox(height: 12),
                if (creds.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Text('暂未保存账户密码，点击下方「添加账户」开始配置。'),
                  )
                else
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 240),
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: creds.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (_, idx) {
                        final acc = creds[idx];
                        return ListTile(
                          dense: true,
                          contentPadding:
                              const EdgeInsets.symmetric(horizontal: 4),
                          leading: const Icon(Icons.person_outline, size: 18),
                          title: Text(acc.label),
                          subtitle: Text(
                            acc.sendUsername && acc.username.isNotEmpty
                                ? '用户名: ${acc.username}（自动 Tab + 密码 + 回车）'
                                : '仅发送密码 + 回车（适合点选头像界面）',
                            style: const TextStyle(fontSize: 11),
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              IconButton(
                                tooltip: '编辑',
                                icon: const Icon(Icons.edit_outlined, size: 18),
                                onPressed: () => _showWfEditAccountDialog(
                                    peerId, dialogManager, existing: acc),
                              ),
                              IconButton(
                                tooltip: '删除',
                                icon: const Icon(Icons.delete_outline,
                                    size: 18, color: Colors.redAccent),
                                onPressed: () => WfQuickLoginStore.instance
                                    .deleteAccount(peerId, acc.id),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
              ],
            );
          },
        ),
        actions: [
          dialogButton(
            '重置横栏位置',
            onPressed: () async {
              await WfQuickLoginStore.instance.resetBarPosition(peerId);
              BotToast.showText(text: '已重置横栏至默认位置');
            },
            isOutline: true,
          ),
          dialogButton('Close', onPressed: close, isOutline: true),
          dialogButton(
            '添加账户',
            onPressed: () =>
                _showWfEditAccountDialog(peerId, dialogManager),
          ),
        ],
        onCancel: close,
      );
    },
  );
}

void _showWfEditAccountDialog(
  String peerId,
  OverlayDialogManager dialogManager, {
  WfAccountCredential? existing,
}) {
  final labelCtrl = TextEditingController(text: existing?.label ?? '');
  final userCtrl = TextEditingController(text: existing?.username ?? '');
  final pwdCtrl = TextEditingController(text: existing?.password ?? '');
  var sendUsername = existing?.sendUsername ?? false;

  dialogManager.show(
    tag: 'wf-quick-login-edit-${existing?.id ?? 'new'}',
    (setState, close, context) {
      Future<void> save() async {
        final label = labelCtrl.text.trim().isNotEmpty
            ? labelCtrl.text.trim()
            : userCtrl.text.trim();
        final user = userCtrl.text.trim();
        final pwd = pwdCtrl.text;
        if (label.isEmpty || pwd.isEmpty) {
          BotToast.showText(text: '请填写账户显示名和密码');
          return;
        }
        final id = existing?.id ??
            DateTime.now().microsecondsSinceEpoch.toString();
        try {
          await WfQuickLoginStore.instance.upsertAccount(
            peerId,
            WfAccountCredential(
              id: id,
              label: label,
              username: user,
              password: pwd,
              sendUsername: sendUsername,
            ),
          );
          close();
          BotToast.showText(text: '已加密保存账户: $label');
        } catch (e) {
          BotToast.showText(text: '保存失败: $e');
        }
      }

      return CustomAlertDialog(
        title: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.password_rounded, color: MyTheme.accent),
            const SizedBox(width: 8),
            Text(existing == null ? '添加快捷登录账户' : '编辑快捷登录账户'),
          ],
        ),
        contentBoxConstraints: const BoxConstraints(maxWidth: 400),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: labelCtrl,
              decoration: const InputDecoration(
                labelText: '显示名称（如 whalefind / aiagent）',
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: userCtrl,
              decoration: const InputDecoration(
                labelText: '系统登录用户名（仅发送用户名+Tab时需要）',
                isDense: true,
              ),
            ),
            const SizedBox(height: 10),
            PasswordWidget(
              controller: pwdCtrl,
              autoFocus: false,
              hintText: 'macOS 系统登录密码',
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              controlAffinity: ListTileControlAffinity.leading,
              title: const Text('同时发送用户名 + Tab（登录窗口为名称和密码模式时勾选）'),
              value: sendUsername,
              onChanged: (v) {
                if (v == null) return;
                setState(() => sendUsername = v);
              },
            ),
          ],
        ),
        actions: [
          dialogButton('Cancel', onPressed: close, isOutline: true),
          dialogButton('OK', onPressed: save),
        ],
        onSubmit: save,
        onCancel: close,
      );
    },
  );
}

class WfQuickLoginToolbarButton extends StatefulWidget {
  final String id;
  final FFI ffi;

  const WfQuickLoginToolbarButton({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  State<WfQuickLoginToolbarButton> createState() =>
      _WfQuickLoginToolbarButtonState();
}

class _WfQuickLoginToolbarButtonState extends State<WfQuickLoginToolbarButton> {
  bool _hover = false;
  late Listenable _merged;

  @override
  void initState() {
    super.initState();
    _merged = Listenable.merge([
      widget.ffi.ffiModel,
      WfQuickLoginStore.instance.revision,
    ]);
    WfQuickLoginStore.instance.ensureLoaded(widget.id);
  }

  @override
  void didUpdateWidget(covariant WfQuickLoginToolbarButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.ffi != widget.ffi) {
      _merged = Listenable.merge([
        widget.ffi.ffiModel,
        WfQuickLoginStore.instance.revision,
      ]);
    }
    if (oldWidget.id != widget.id) {
      WfQuickLoginStore.instance.ensureLoaded(widget.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _merged,
      builder: (ctx, _) {
        final barVisible = WfQuickLoginStore.instance
            .isBarVisible(widget.id, widget.ffi.ffiModel.pi);
        return Container(
          margin: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: Tooltip(
              message: '快捷登录横栏（左键显/隐，右键管理密码）',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => WfQuickLoginStore.instance.onToolbarKeyPressed(
                  widget.id,
                  widget.ffi.dialogManager,
                  widget.ffi.ffiModel.pi,
                ),
                onSecondaryTap: () => showWfQuickLoginManagerDialog(
                  widget.id,
                  widget.ffi.dialogManager,
                ),
                child: Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: _hover ? MyTheme.accent : MyTheme.button,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    Icons.vpn_key_rounded,
                    color: barVisible ? Colors.amberAccent : Colors.white,
                    size: 18,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class WfLoginWindowQuickBar extends StatefulWidget {
  final String id;
  final FFI ffi;

  const WfLoginWindowQuickBar({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  State<WfLoginWindowQuickBar> createState() => _WfLoginWindowQuickBarState();
}

class _WfLoginWindowQuickBarState extends State<WfLoginWindowQuickBar> {
  static const double _edgeMargin = 8.0;

  late Listenable _merged;
  bool _wasLoginWindow = false;
  final GlobalKey _containerKey = GlobalKey();
  final GlobalKey _barKey = GlobalKey();
  Size? _barSize;
  bool _dragging = false;
  double _dragLeft = 0.0;
  double _dragTop = 0.0;
  double _lastMaxW = 1280.0;
  double _lastMaxH = 720.0;

  @override
  void initState() {
    super.initState();
    _wasLoginWindow = WfQuickLoginStore.instance
        .isLoginWindowActive(widget.ffi.ffiModel.pi);
    _merged = Listenable.merge([
      widget.ffi.ffiModel,
      WfQuickLoginStore.instance.revision,
    ]);
    widget.ffi.ffiModel.addListener(_onFfiChanged);
    WfQuickLoginStore.instance.ensureLoaded(widget.id);
  }

  @override
  void didUpdateWidget(covariant WfLoginWindowQuickBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.ffi != widget.ffi) {
      oldWidget.ffi.ffiModel.removeListener(_onFfiChanged);
      widget.ffi.ffiModel.addListener(_onFfiChanged);
      _merged = Listenable.merge([
        widget.ffi.ffiModel,
        WfQuickLoginStore.instance.revision,
      ]);
      _wasLoginWindow = WfQuickLoginStore.instance
          .isLoginWindowActive(widget.ffi.ffiModel.pi);
    }
    if (oldWidget.id != widget.id) {
      _barSize = null;
      _dragging = false;
      WfQuickLoginStore.instance.ensureLoaded(widget.id);
    }
  }

  @override
  void dispose() {
    widget.ffi.ffiModel.removeListener(_onFfiChanged);
    super.dispose();
  }

  void _onFfiChanged() {
    final inLogin = WfQuickLoginStore.instance
        .isLoginWindowActive(widget.ffi.ffiModel.pi);
    if (inLogin && !_wasLoginWindow) {
      WfQuickLoginStore.instance.notifyLoginWindowTransition(widget.id, true);
    }
    _wasLoginWindow = inLogin;
  }

  void _scheduleMeasure() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ro = _barKey.currentContext?.findRenderObject();
      if (ro is RenderBox && ro.hasSize) {
        final sz = ro.size;
        if (_barSize == null ||
            (_barSize!.width - sz.width).abs() > 1.0 ||
            (_barSize!.height - sz.height).abs() > 1.0) {
          setState(() => _barSize = sz);
        }
      }
    });
  }

  void _onPanStart(DragStartDetails _) {
    final barRo = _barKey.currentContext?.findRenderObject();
    final boxRo = _containerKey.currentContext?.findRenderObject();
    if (barRo is RenderBox &&
        barRo.hasSize &&
        boxRo is RenderBox &&
        boxRo.hasSize) {
      final pos = barRo.localToGlobal(Offset.zero, ancestor: boxRo);
      setState(() {
        _barSize = barRo.size;
        _dragging = true;
        _dragLeft = pos.dx;
        _dragTop = pos.dy;
      });
    }
  }

  void _onPanUpdate(DragUpdateDetails details) {
    if (!_dragging) return;
    final barW = _barSize?.width ?? 420.0;
    final barH = _barSize?.height ?? 56.0;
    final maxX = math.max(_edgeMargin, _lastMaxW - barW - _edgeMargin);
    final maxY = math.max(_edgeMargin, _lastMaxH - barH - _edgeMargin);
    setState(() {
      _dragLeft = (_dragLeft + details.delta.dx).clamp(_edgeMargin, maxX).toDouble();
      _dragTop = (_dragTop + details.delta.dy).clamp(_edgeMargin, maxY).toDouble();
    });
  }

  void _onPanEnd(DragEndDetails _) {
    if (!_dragging) return;
    final barW = _barSize?.width ?? 420.0;
    final barH = _barSize?.height ?? 56.0;
    final availW = math.max(1.0, _lastMaxW - barW - _edgeMargin * 2);
    final availH = math.max(1.0, _lastMaxH - barH - _edgeMargin * 2);
    final xFrac = ((_dragLeft - _edgeMargin) / availW).clamp(0.0, 1.0).toDouble();
    final yFrac = ((_dragTop - _edgeMargin) / availH).clamp(0.0, 1.0).toDouble();
    setState(() => _dragging = false);
    WfQuickLoginStore.instance.updateBarPosition(widget.id, xFrac, yFrac);
  }

  void _onPanCancel() {
    if (_dragging) {
      setState(() => _dragging = false);
    }
  }

  Widget _buildBar(
    WfQuickLoginBarPrefs prefs,
    List<WfAccountCredential> creds,
    double maxWidth,
  ) {
    final pill = ConstrainedBox(
      constraints: BoxConstraints(maxWidth: math.max(220.0, maxWidth - 16.0)),
      child: Material(
        color: const Color.fromRGBO(24, 25, 30, 0.90),
        elevation: 6,
        borderRadius: BorderRadius.circular(28),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Wrap(
            spacing: 10,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              MouseRegion(
                cursor: SystemMouseCursors.grab,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanStart: _onPanStart,
                  onPanUpdate: _onPanUpdate,
                  onPanEnd: _onPanEnd,
                  onPanCancel: _onPanCancel,
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.drag_indicator,
                          color: Colors.white38,
                          size: 20,
                        ),
                        SizedBox(width: 4),
                        Icon(
                          Icons.vpn_key_rounded,
                          color: Colors.amberAccent,
                          size: 20,
                        ),
                        SizedBox(width: 6),
                        Text(
                          '快捷登录:',
                          style: TextStyle(
                            color: Colors.white70,
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              for (final acc in creds)
                TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.white,
                    backgroundColor: MyTheme.button,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 16, vertical: 8),
                    minimumSize: const Size(0, 38),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(19)),
                  ),
                  onPressed: () async {
                    await WfQuickLoginStore.instance
                        .fillAccount(widget.ffi.sessionId, acc);
                    WfQuickLoginStore.instance.onQuickFillCompleted(widget.id);
                  },
                  child: Text(
                    acc.label,
                    style: const TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              IconButton(
                tooltip: prefs.pinned ? '取消固定' : '固定在此位置',
                icon: Icon(
                  prefs.pinned ? Icons.push_pin : Icons.push_pin_outlined,
                  color: prefs.pinned ? Colors.amberAccent : Colors.white70,
                  size: 20,
                ),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                onPressed: () =>
                    WfQuickLoginStore.instance.toggleBarPinned(widget.id),
              ),
              IconButton(
                tooltip: '管理快捷登录账户',
                icon: const Icon(Icons.settings_outlined,
                    color: Colors.white70, size: 20),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                onPressed: () => showWfQuickLoginManagerDialog(
                    widget.id, widget.ffi.dialogManager),
              ),
              IconButton(
                tooltip: '收起横栏',
                icon: const Icon(Icons.close_rounded,
                    color: Colors.white70, size: 20),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
                onPressed: () =>
                    WfQuickLoginStore.instance.dismissBar(widget.id),
              ),
            ],
          ),
        ),
      ),
    );
    return KeyedSubtree(key: _barKey, child: pill);
  }

  @override
  Widget build(BuildContext context) {
    return Positioned.fill(
      child: LayoutBuilder(
        key: _containerKey,
        builder: (ctx, constraints) {
          _lastMaxW = constraints.maxWidth;
          _lastMaxH = constraints.maxHeight;
          return AnimatedBuilder(
            animation: _merged,
            builder: (ctx, _) {
              final pi = widget.ffi.ffiModel.pi;
              if (!WfQuickLoginStore.instance.isBarVisible(widget.id, pi)) {
                return const SizedBox.shrink();
              }
              final creds = WfQuickLoginStore.instance.getCached(widget.id);
              if (creds.isEmpty) {
                return const SizedBox.shrink();
              }
              final prefs = WfQuickLoginStore.instance.getBarPrefs(widget.id);
              final bar = _buildBar(prefs, creds, constraints.maxWidth);
              _scheduleMeasure();

              final barW = _barSize?.width ?? 420.0;
              final barH = _barSize?.height ?? 56.0;
              final availW =
                  math.max(1.0, constraints.maxWidth - barW - _edgeMargin * 2);
              final availH =
                  math.max(1.0, constraints.maxHeight - barH - _edgeMargin * 2);

              final double left;
              final double top;
              if (_dragging) {
                left = _dragLeft;
                top = _dragTop;
              } else if (!prefs.hasCustomPos) {
                left = math.max(
                    _edgeMargin, (constraints.maxWidth - barW) / 2.0);
                top = math.min(
                    52.0, math.max(_edgeMargin, constraints.maxHeight - barH - _edgeMargin));
              } else {
                left = _edgeMargin +
                    prefs.xFrac!.clamp(0.0, 1.0).toDouble() * availW;
                top = _edgeMargin +
                    prefs.yFrac!.clamp(0.0, 1.0).toDouble() * availH;
              }

              return Stack(
                children: [
                  Positioned(
                    left: left,
                    top: top,
                    child: Opacity(
                      opacity: _barSize == null ? 0.0 : 1.0,
                      child: bar,
                    ),
                  ),
                ],
              );
            },
          );
        },
      ),
    );
  }
}
