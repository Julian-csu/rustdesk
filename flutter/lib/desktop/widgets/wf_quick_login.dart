import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

/// Per-peer encrypted local credential store.
/// - Windows: DPAPI CurrentUser (`ProtectedData`) in %APPDATA%\RustDesk\config\wf_quick_login_v1.json
/// - macOS: metadata JSON in ~/Library/Preferences/com.carriez.RustDesk/ + password in Keychain
class WfQuickLoginStore {
  WfQuickLoginStore._();

  static final WfQuickLoginStore instance = WfQuickLoginStore._();
  static const String _keychainService = 'wf.rustdesk.quicklogin';

  final ValueNotifier<int> revision = ValueNotifier<int>(0);
  final Map<String, List<WfAccountCredential>> _cache = {};
  final Set<String> _loadedPeers = {};
  final Set<String> _loadingPeers = {};
  bool _sending = false;

  static bool isLoginWindowUser(String username) {
    final u = username.trim().toLowerCase();
    return u.isEmpty ||
        u == 'root' ||
        u == 'loginwindow' ||
        u == '_windowserver';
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

  Future<List<WfAccountCredential>> _loadPeerFromDisk(String peerId) async {
    final root = await _readRootJson();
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
    final root = await _readRootJson();
    final peers = Map<String, dynamic>.from(root['peers'] as Map? ?? {});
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
    peers[peerId] = encoded;
    root['version'] = 1;
    root['peers'] = peers;
    await _writeRootJson(root);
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

  @override
  void initState() {
    super.initState();
    WfQuickLoginStore.instance.ensureLoaded(widget.id);
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: WfQuickLoginStore.instance.revision,
      builder: (ctx, _, __) {
        final creds = WfQuickLoginStore.instance.getCached(widget.id);
        return Container(
          margin: const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
          child: MouseRegion(
            onEnter: (_) => setState(() => _hover = true),
            onExit: (_) => setState(() => _hover = false),
            child: PopupMenuButton<String>(
              tooltip: '系统账户快捷登录',
              padding: EdgeInsets.zero,
              onOpened: () =>
                  WfQuickLoginStore.instance.ensureLoaded(widget.id),
              onSelected: (value) {
                if (value == '__manage__') {
                  showWfQuickLoginManagerDialog(
                      widget.id, widget.ffi.dialogManager);
                  return;
                }
                final acc = creds.cast<WfAccountCredential?>().firstWhere(
                      (e) => e?.id == value,
                      orElse: () => null,
                    );
                if (acc != null) {
                  WfQuickLoginStore.instance
                      .fillAccount(widget.ffi.sessionId, acc);
                }
              },
              itemBuilder: (_) {
                final items = <PopupMenuEntry<String>>[];
                for (final acc in creds) {
                  items.add(PopupMenuItem<String>(
                    value: acc.id,
                    child: Row(
                      children: [
                        const Icon(Icons.login_rounded, size: 16),
                        const SizedBox(width: 8),
                        Text('填入 ${acc.label} 密码'),
                      ],
                    ),
                  ));
                }
                if (creds.isNotEmpty) {
                  items.add(const PopupMenuDivider());
                }
                items.add(const PopupMenuItem<String>(
                  value: '__manage__',
                  child: Row(
                    children: [
                      Icon(Icons.manage_accounts_outlined, size: 16),
                      SizedBox(width: 8),
                      Text('管理本机账户密码…'),
                    ],
                  ),
                ));
                return items;
              },
              child: Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: _hover ? MyTheme.accent : MyTheme.button,
                  borderRadius: BorderRadius.circular(8),
                ),
                alignment: Alignment.center,
                child: const Icon(
                  Icons.vpn_key_rounded,
                  color: Colors.white,
                  size: 18,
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
  late final Listenable _merged;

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
  Widget build(BuildContext context) {
    return Positioned(
      top: 52,
      left: 16,
      right: 16,
      child: AnimatedBuilder(
        animation: _merged,
        builder: (ctx, _) {
          final pi = widget.ffi.ffiModel.pi;
          if (!pi.isSet.value ||
              pi.platform != kPeerPlatformMacOS ||
              !WfQuickLoginStore.isLoginWindowUser(pi.username)) {
            return const SizedBox.shrink();
          }
          final creds = WfQuickLoginStore.instance.getCached(widget.id);
          if (creds.isEmpty) {
            return const SizedBox.shrink();
          }
          return Center(
            child: Material(
              color: const Color.fromRGBO(24, 25, 30, 0.88),
              elevation: 6,
              borderRadius: BorderRadius.circular(20),
              child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    const Icon(
                      Icons.vpn_key_rounded,
                      color: Colors.amberAccent,
                      size: 16,
                    ),
                    const Text(
                      '快捷登录:',
                      style: TextStyle(color: Colors.white70, fontSize: 12),
                    ),
                    for (final acc in creds)
                      TextButton(
                        style: TextButton.styleFrom(
                          foregroundColor: Colors.white,
                          backgroundColor: MyTheme.button,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 4),
                          minimumSize: const Size(0, 28),
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14)),
                        ),
                        onPressed: () => WfQuickLoginStore.instance
                            .fillAccount(widget.ffi.sessionId, acc),
                        child: Text(acc.label,
                            style: const TextStyle(fontSize: 12)),
                      ),
                    IconButton(
                      tooltip: '管理快捷登录账户',
                      icon: const Icon(Icons.settings_outlined,
                          color: Colors.white70, size: 16),
                      padding: EdgeInsets.zero,
                      constraints:
                          const BoxConstraints(minWidth: 28, minHeight: 28),
                      onPressed: () => showWfQuickLoginManagerDialog(
                          widget.id, widget.ffi.dialogManager),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
