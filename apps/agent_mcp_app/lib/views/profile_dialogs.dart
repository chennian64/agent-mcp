import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/console_backend.dart';
import '../theme/prism_theme.dart';
import '../theme/qr_code_painter.dart';
import 'playit_claim_card.dart';
import 'prism_structured_editors.dart';
import 'profile_endpoints_helper.dart';

class ProfileEditDialog extends StatefulWidget {
  final ConsoleBackend? backend;
  final Map<String, dynamic>? existing;
  final int serverPort;
  final List<HostIpOption> ipOptions;
  final List<String> boundHosts;
  final List<String> workDirHistory;

  const ProfileEditDialog({
    super.key,
    this.backend,
    required this.existing,
    required this.serverPort,
    required this.ipOptions,
    required this.boundHosts,
    this.workDirHistory = const [],
  });

  @override
  State<ProfileEditDialog> createState() => _ProfileEditDialogState();
}

class _ProfileEditDialogState extends State<ProfileEditDialog> {
  final _nameCtrl = TextEditingController();
  final _baseCtrl = TextEditingController();
  final List<TextEditingController> _manualUrlCtrls = [TextEditingController()];
  final _tunTokenCtrl = TextEditingController();
  final _playitCustomClaimCtrl = TextEditingController();
  final _playitHostCtrl = TextEditingController();
  final _ngrokTokenCtrl = TextEditingController();
  final _ngrokDomainCtrl = TextEditingController();
  final _workDirCtrl = TextEditingController();
  final _cidCtrl = TextEditingController();
  final _csecCtrl = TextEditingController();
  final _apiKeyCtrl = TextEditingController();

  late final String _draftProfileId;
  late List<HostIpOption> _allIpOptions;
  final Set<String> _selectedDirectIps = <String>{};
  bool _syncBindHosts = true;

  String _transport = 'dual';
  String _tunnelMode = 'none';
  String _tunnelProtocol = 'auto';
  bool _tunnelAuto = true;
  String _playitClaimMode = 'random';
  String _playitDomainMode = 'random';
  String _authMode = 'oauth-local';
  bool _oauthAllowAllRedirects = false;
  List<String> _oauthRedirectRules = List<String>.from(
    kDefaultOAuthRedirectRules,
  );
  bool _inheritPerm = true;
  bool _writable = true;
  bool _allowSecrets = false;
  bool _relaxedCmd = false;
  bool _allowCommands = true;
  bool _allowProcesses = true;
  bool _allowExposures = true;
  bool _allowClipboardScreen = true;
  bool _allowAllRoots = true;
  List<String> _rootRules = <String>[];
  bool _showManualUrls = false;
  bool _showStaticOAuthCreds = false;

  @override
  void initState() {
    super.initState();
    final baseOpts = List<HostIpOption>.from(widget.ipOptions);
    final seenIps = baseOpts.map((o) => o.ip).toSet();

    final e = widget.existing;
    _draftProfileId =
        (e?['id'] ?? generateRandomToken('prof-', 8)).toString();
    if (e != null) {
      _nameCtrl.text = (e['name'] ?? '').toString();
      _transport = (e['transport'] ?? 'dual').toString();
      _tunnelMode = (e['tunnel_mode'] ?? 'none').toString();
      final rawProto =
          (e['tunnel_protocol'] ?? 'auto').toString().trim().toLowerCase();
      _tunnelProtocol =
          (rawProto == 'http2' || rawProto == 'quic') ? rawProto : 'auto';
      _tunnelAuto = e['tunnel_auto_start'] != false;
      _tunTokenCtrl.text = (e['tunnel_token'] ?? '').toString();
      _playitClaimMode =
          (e['playit_claim_mode'] ?? 'random').toString().toLowerCase() ==
                  'custom'
              ? 'custom'
              : 'random';
      _playitCustomClaimCtrl.text =
          (e['playit_custom_code'] ?? '').toString();
      _playitDomainMode =
          (e['playit_domain_mode'] ?? 'random').toString().toLowerCase() ==
                  'custom'
              ? 'custom'
              : 'random';
      _playitHostCtrl.text = (e['playit_hostname'] ?? '').toString();
      _ngrokTokenCtrl.text = (e['ngrok_authtoken'] ?? '').toString();
      _ngrokDomainCtrl.text = (e['ngrok_domain'] ?? '').toString();
      _workDirCtrl.text = (e['work_dir'] ?? '').toString();
      _baseCtrl.text = (e['base_url'] ?? '').toString();

      final savedDirect = ((e['direct_ips'] as List?) ?? const [])
          .map((x) => x.toString().trim())
          .where((s) => s.isNotEmpty)
          .toList();
      for (final ip in savedDirect) {
        _selectedDirectIps.add(ip);
        if (seenIps.add(ip)) {
          baseOpts.add(
            HostIpOption(
              ip: ip,
              iface: '',
              kind: 'saved',
              label: classifyIpKindLabel(ip),
              offlineSaved: true,
            ),
          );
        }
      }

      final savedManual = ((e['manual_urls'] as List?) ?? const [])
          .map((x) => x.toString().trim())
          .where((s) => s.isNotEmpty)
          .toList();
      if (savedManual.isEmpty &&
          _tunnelMode == 'none' &&
          savedDirect.isEmpty &&
          _baseCtrl.text.trim().isNotEmpty) {
        savedManual.add(_baseCtrl.text.trim());
      }
      if (savedManual.isNotEmpty) {
        _showManualUrls = true;
        _manualUrlCtrls
          ..clear()
          ..addAll(savedManual.map((u) => TextEditingController(text: u)));
      }

      _authMode = (e['auth_mode'] ?? 'oauth-local').toString();
      _cidCtrl.text = (e['oauth_client_id'] ?? '').toString();
      _csecCtrl.text = (e['oauth_client_secret'] ?? '').toString();
      final hasSavedRedirects = e.containsKey('oauth_redirect_uris');
      final savedRedirects = ((e['oauth_redirect_uris'] as List?) ?? const [])
          .map((x) => x.toString().trim())
          .where((s) => s.isNotEmpty)
          .toList();
      _oauthAllowAllRedirects = e['oauth_allow_all_redirects'] == true;
      _oauthRedirectRules = (!hasSavedRedirects ||
              (_oauthAllowAllRedirects && savedRedirects.isEmpty))
          ? List<String>.from(kDefaultOAuthRedirectRules)
          : savedRedirects;
      _apiKeyCtrl.text = (e['api_key'] ?? '').toString();
      _inheritPerm = e['inherit_permissions'] != false;
      _writable = e['read_only'] != true;
      _allowSecrets = e['allow_secrets'] == true;
      _relaxedCmd = e['relaxed_command_annotations'] == true;
      _allowCommands = e['allow_commands'] != false;
      _allowProcesses = e['allow_processes'] != false;
      _allowExposures = e['allow_exposures'] != false;
      _allowClipboardScreen = e['allow_clipboard_screen'] != false;
      _rootRules = ((e['roots'] as List?) ?? const [])
          .map((x) => x.toString().trim())
          .where((s) => s.isNotEmpty)
          .toList();
      _allowAllRoots = e.containsKey('allow_all_roots')
          ? e['allow_all_roots'] != false
          : _rootRules.isEmpty;
    } else {
      _cidCtrl.text = generateRandomToken('mcp-client-', 10);
      _csecCtrl.text = generateRandomToken('mcp-sec-', 24);
      _apiKeyCtrl.text = generateRandomToken('sk-mcp-', 28);
    }

    _allIpOptions = baseOpts;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _baseCtrl.dispose();
    for (final c in _manualUrlCtrls) {
      c.dispose();
    }
    _tunTokenCtrl.dispose();
    _playitCustomClaimCtrl.dispose();
    _playitHostCtrl.dispose();
    _ngrokTokenCtrl.dispose();
    _ngrokDomainCtrl.dispose();
    _workDirCtrl.dispose();
    _cidCtrl.dispose();
    _csecCtrl.dispose();
    _apiKeyCtrl.dispose();
    super.dispose();
  }

  List<String> get _orderedSelectedIps {
    final out = <String>[];
    for (final opt in _allIpOptions) {
      if (_selectedDirectIps.contains(opt.ip)) out.add(opt.ip);
    }
    for (final ip in _selectedDirectIps) {
      if (!out.contains(ip)) out.add(ip);
    }
    return out;
  }

  List<String> get _cleanManualUrls {
    final out = <String>[];
    for (final ctrl in _manualUrlCtrls) {
      for (final seg in ctrl.text.split(RegExp(r'[\r\n,;]+'))) {
        final norm = normalizeUiDirectBaseUrl(seg);
        if (norm.isNotEmpty && !out.contains(norm)) out.add(norm);
      }
    }
    return out;
  }

  List<String> get _unboundSelectedIps {
    if (_tunnelMode != 'none') return const <String>[];
    if (widget.boundHosts.contains('0.0.0.0') ||
        widget.boundHosts.contains('::')) {
      return const <String>[];
    }
    return _orderedSelectedIps
        .where((ip) => !widget.boundHosts.contains(ip))
        .toList();
  }

  List<String> get _workDirHistory {
    final out = <String>[];
    for (final d in widget.workDirHistory) {
      final s = d.trim();
      if (s.isNotEmpty && !out.contains(s)) out.add(s);
    }
    return out;
  }

  Future<void> _pickWorkDir() async {
    final backend = widget.backend;
    if (backend == null) return;
    final picked = await backend.pickLocalSharePath(directory: true);
    if (!mounted) return;
    final dir = (picked ?? '').trim();
    if (dir.isNotEmpty) {
      setState(() => _workDirCtrl.text = dir);
    }
  }

  List<String> get _previewDirectEndpoints {
    final suffix = _transport == 'sse' ? '/sse' : '/mcp';
    final urls = <String>[];
    for (final ip in _orderedSelectedIps) {
      final u = 'http://$ip:${widget.serverPort}$suffix';
      if (!urls.contains(u)) urls.add(u);
    }
    for (final m in _cleanManualUrls) {
      final u = '$m$suffix';
      if (!urls.contains(u)) urls.add(u);
    }
    return urls;
  }

  void _addManualUrlRow() {
    setState(() => _manualUrlCtrls.add(TextEditingController()));
  }

  void _removeManualUrlRow(int idx) {
    if (_manualUrlCtrls.length <= 1) {
      setState(() => _manualUrlCtrls.first.clear());
      return;
    }
    setState(() => _manualUrlCtrls.removeAt(idx).dispose());
  }

  void _submit() {
    final orderedIps =
        _tunnelMode == 'none' ? _orderedSelectedIps : const <String>[];
    final manualList =
        _tunnelMode == 'none' ? _cleanManualUrls : const <String>[];
    final resolvedBases = <String>[];

    String primaryBase = '';
    if (_tunnelMode == 'token') {
      primaryBase = normalizeUiDirectBaseUrl(_baseCtrl.text.trim());
      if (primaryBase.isNotEmpty) resolvedBases.add(primaryBase);
    } else if (_tunnelMode == 'playit') {
      if (_playitDomainMode == 'custom' &&
          _playitHostCtrl.text.trim().isNotEmpty) {
        primaryBase = normalizeUiDirectBaseUrl(_playitHostCtrl.text.trim());
        if (primaryBase.isNotEmpty) resolvedBases.add(primaryBase);
      }
    } else if (_tunnelMode == 'ngrok') {
      if (_ngrokDomainCtrl.text.trim().isNotEmpty) {
        primaryBase = normalizeUiDirectBaseUrl(_ngrokDomainCtrl.text.trim());
        if (primaryBase.isNotEmpty) resolvedBases.add(primaryBase);
      }
    } else if (_tunnelMode == 'none') {
      for (final ip in orderedIps) {
        final u = 'http://$ip:${widget.serverPort}';
        if (!resolvedBases.contains(u)) resolvedBases.add(u);
      }
      for (final u in manualList) {
        if (!resolvedBases.contains(u)) resolvedBases.add(u);
      }
      primaryBase = resolvedBases.isNotEmpty ? resolvedBases.first : '';
    }

    final missingBind = _unboundSelectedIps;
    final out = <String, dynamic>{
      'id': _draftProfileId,
      'name':
          _nameCtrl.text.trim().isEmpty ? '新接入入口' : _nameCtrl.text.trim(),
      'enabled': widget.existing?['enabled'] ?? true,
      'transport': _transport,
      'tunnel_mode': _tunnelMode,
      'tunnel_protocol': _tunnelProtocol,
      'tunnel_token': _tunTokenCtrl.text.trim(),
      'tunnel_auto_start': _tunnelAuto,
      'playit_claim_mode': _playitClaimMode,
      'playit_custom_code': _playitCustomClaimCtrl.text.trim(),
      'playit_domain_mode': _playitDomainMode,
      'playit_hostname': _playitHostCtrl.text.trim(),
      if (widget.existing?['playit_secret_path'] != null)
        'playit_secret_path': widget.existing!['playit_secret_path'],
      'ngrok_authtoken': _ngrokTokenCtrl.text.trim(),
      'ngrok_domain': _ngrokDomainCtrl.text.trim(),
      'work_dir': _workDirCtrl.text.trim(),
      'base_url': primaryBase,
      'base_urls': resolvedBases,
      'direct_ips': orderedIps,
      'manual_urls': manualList,
      if (_syncBindHosts && missingBind.isNotEmpty)
        '_sync_bind_ips': missingBind,
      'auth_mode': _authMode,
      'oauth_client_id': _cidCtrl.text.trim(),
      'oauth_client_secret': _csecCtrl.text.trim(),
      'oauth_allow_all_redirects': _oauthAllowAllRedirects,
      'oauth_redirect_uris': _oauthRedirectRules,
      'api_key': _apiKeyCtrl.text.trim(),
      'inherit_permissions': _inheritPerm,
      'read_only': !_writable,
      'allow_secrets': _allowSecrets,
      'relaxed_command_annotations': _relaxedCmd,
      'allow_commands': _allowCommands,
      'allow_processes': _allowProcesses,
      'allow_exposures': _allowExposures,
      'allow_clipboard_screen': _allowClipboardScreen,
      'allow_all_roots': _allowAllRoots,
      'roots': _rootRules,
    };
    Navigator.of(context).pop(out);
  }
  @override
  Widget build(BuildContext context) {
    final c = PrismPalette.of(context);
    final compact = MediaQuery.sizeOf(context).width < 540;
    final unboundIps = _unboundSelectedIps;
    final previewEps = _previewDirectEndpoints;

    return Dialog(
      backgroundColor: c.paper,
      elevation: 0,
      insetPadding: EdgeInsets.symmetric(
        horizontal: compact ? 14 : 28,
        vertical: 18,
      ),
      shape: prismSuperellipse(
        28,
        side: BorderSide(color: c.hairline.withValues(alpha: 0.72)),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620, maxHeight: 760),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            compact ? 18 : 24,
            18,
            compact ? 18 : 24,
            16,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const PrismSparkIcon(size: 18),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      widget.existing != null ? '编辑接入入口' : '添加传输与鉴权入口',
                      style: serifTitleStyle(c, size: 20),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _ModalGridRow(
                        label: '入口名称',
                        child: TextField(
                          controller: _nameCtrl,
                          style: sansStyle(c, size: 13.5, color: c.ink),
                          decoration: const InputDecoration(
                            hintText: '如 Gemini 主力、局域网/组网直连、只读审计',
                          ),
                        ),
                      ),
                      _ModalGridRow(
                        label: '传输协议',
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: PrismSegmented<String>(
                            value: _transport,
                            items: const [
                              ('dual', 'dual 双模'),
                              ('http', 'HTTP'),
                              ('sse', 'SSE'),
                            ],
                            onChanged: (v) => setState(() => _transport = v),
                          ),
                        ),
                      ),
                      _ModalGridRow(
                        label: '接入与隧道',
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: PrismSegmented<String>(
                            value: _tunnelMode,
                            items: const [
                              ('none', '直连 / 反代'),
                              ('quick', 'Quick 临时'),
                              ('token', 'CF 固定'),
                              ('playit', 'Playit 持久'),
                              ('ngrok', 'ngrok 固定'),
                            ],
                            onChanged: (v) => setState(() => _tunnelMode = v),
                          ),
                        ),
                      ),
                      PrismCollapsible(
                        expanded: _tunnelMode == 'none',
                        builder: (_) => Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.all(13),
                            decoration: ShapeDecoration(
                              color: c.recessed,
                              shape: prismSuperellipse(
                                18,
                                side: BorderSide(
                                  color: c.hairline.withValues(alpha: 0.65),
                                ),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Wrap(
                                  alignment: WrapAlignment.spaceBetween,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  spacing: 8,
                                  runSpacing: 6,
                                  children: [
                                    Text(
                                      '本机网卡 IP（可多选，跟随端口 :${widget.serverPort}）',
                                      style: sansStyle(
                                        c,
                                        size: 12.6,
                                        weight: FontWeight.w600,
                                        color: c.ink,
                                      ),
                                    ),
                                    Wrap(
                                      spacing: 6,
                                      children: [
                                        PrismButton(
                                          label: '选局域网与组网',
                                          compact: true,
                                          onPressed: () {
                                            setState(() {
                                              for (final o in _allIpOptions) {
                                                if (o.kind == 'lan' ||
                                                    o.kind == 'vpn') {
                                                  _selectedDirectIps.add(o.ip);
                                                }
                                              }
                                            });
                                          },
                                        ),
                                        if (_selectedDirectIps.isNotEmpty)
                                          PrismButton(
                                            label: '清空',
                                            compact: true,
                                            variant: PrismBtnVariant.ghost,
                                            onPressed: () => setState(
                                              _selectedDirectIps.clear,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 9),
                                Wrap(
                                  spacing: 7,
                                  runSpacing: 7,
                                  children: [
                                    for (final opt in _allIpOptions)
                                      SelectableIpChip(
                                        option: opt,
                                        selected:
                                            _selectedDirectIps.contains(opt.ip),
                                        onTap: () {
                                          setState(() {
                                            if (_selectedDirectIps
                                                .contains(opt.ip)) {
                                              _selectedDirectIps.remove(opt.ip);
                                            } else {
                                              _selectedDirectIps.add(opt.ip);
                                            }
                                          });
                                        },
                                      ),
                                  ],
                                ),
                                if (unboundIps.isNotEmpty) ...[
                                  const SizedBox(height: 10),
                                  Container(
                                    width: double.infinity,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 11,
                                      vertical: 8.5,
                                    ),
                                    decoration: ShapeDecoration(
                                      color: c.clay.withValues(
                                        alpha: c.isDark ? 0.14 : 0.08,
                                      ),
                                      shape: prismSuperellipse(
                                        14,
                                        side: BorderSide(
                                          color: c.clay.withValues(alpha: 0.30),
                                        ),
                                      ),
                                    ),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          '提示：当前监听地址尚未包含所选网卡 ${unboundIps.join(", ")}。',
                                          style: sansStyle(
                                            c,
                                            size: 11.8,
                                            color: c.clay,
                                            height: 1.42,
                                          ),
                                        ),
                                        const SizedBox(height: 5),
                                        PrismCheckToggle(
                                          value: _syncBindHosts,
                                          label: '保存时自动开放所选网卡监听并平滑重启',
                                          onChanged: (v) =>
                                              setState(() => _syncBindHosts = v),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                                const SizedBox(height: 10),
                                Row(
                                  mainAxisAlignment:
                                      MainAxisAlignment.spaceBetween,
                                  children: [
                                    Flexible(
                                      child: Text(
                                        previewEps.isEmpty
                                            ? '未勾选网卡时默认使用本机监听地址'
                                            : '已生成 ${previewEps.length} 个入口：${previewEps.take(2).join(" · ")}${previewEps.length > 2 ? " 等" : ""}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: sansStyle(
                                          c,
                                          size: 11.5,
                                          color: previewEps.isEmpty
                                              ? c.meta
                                              : c.sage,
                                        ),
                                      ),
                                    ),
                                    PrismButton(
                                      label: _showManualUrls
                                          ? '收起自定义域名'
                                          : '添加反代域名 / 自定义地址',
                                      compact: true,
                                      variant: PrismBtnVariant.ghost,
                                      leading: Icon(
                                        _showManualUrls
                                            ? Icons.keyboard_arrow_up_rounded
                                            : Icons.add_link_rounded,
                                        size: 15,
                                      ),
                                      onPressed: () => setState(
                                        () =>
                                            _showManualUrls = !_showManualUrls,
                                      ),
                                    ),
                                  ],
                                ),
                                PrismCollapsible(
                                  expanded: _showManualUrls,
                                  builder: (_) => Padding(
                                    padding: const EdgeInsets.only(top: 8),
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        for (var i = 0;
                                            i < _manualUrlCtrls.length;
                                            i++) ...[
                                          if (i > 0) const SizedBox(height: 7),
                                          Row(
                                            children: [
                                              Expanded(
                                                child: TextField(
                                                  controller:
                                                      _manualUrlCtrls[i],
                                                  onChanged: (_) =>
                                                      setState(() {}),
                                                  style: monoStyle(
                                                    c,
                                                    size: 12.4,
                                                    color: c.ink,
                                                  ),
                                                  decoration: InputDecoration(
                                                    isDense: true,
                                                    hintText: i == 0
                                                        ? '可选：如 https://mcp.example.com 或 192.168.1.50:8000'
                                                        : '额外反代域名或自定义地址',
                                                  ),
                                                ),
                                              ),
                                              if (_manualUrlCtrls.length > 1 ||
                                                  _manualUrlCtrls[i]
                                                      .text
                                                      .trim()
                                                      .isNotEmpty) ...[
                                                const SizedBox(width: 6),
                                                PrismButton(
                                                  label: '',
                                                  compact: true,
                                                  tooltip: '移除该行',
                                                  leading: const Icon(
                                                    Icons.remove_rounded,
                                                  ),
                                                  onPressed: () =>
                                                      _removeManualUrlRow(i),
                                                ),
                                              ],
                                              if (i ==
                                                  _manualUrlCtrls.length -
                                                      1) ...[
                                                const SizedBox(width: 6),
                                                PrismButton(
                                                  label: '',
                                                  compact: true,
                                                  variant:
                                                      PrismBtnVariant.clay,
                                                  tooltip: '再添加一个自定义地址',
                                                  leading: const Icon(
                                                    Icons.add_rounded,
                                                  ),
                                                  onPressed: _addManualUrlRow,
                                                ),
                                              ],
                                            ],
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      PrismCollapsible(
                        expanded: _tunnelMode == 'token',
                        builder: (_) => Column(
                          children: [
                            _ModalGridRow(
                              label: 'Tunnel Token',
                              child: PrismPasswordField(
                                controller: _tunTokenCtrl,
                                hintText: 'Cloudflare Zero Trust eyJ... Token',
                              ),
                            ),
                            _ModalGridRow(
                              label: '绑定公网域名',
                              child: TextField(
                                controller: _baseCtrl,
                                style: monoStyle(c, size: 12.5, color: c.ink),
                                decoration: const InputDecoration(
                                  hintText: 'https://mcp.example.com',
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      PrismCollapsible(
                        expanded: _tunnelMode == 'quick',
                        builder: (_) => Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Text(
                            '启动 Quick 隧道后会自动生成 trycloudflare.com 公网地址并热注入 OAuth 2.1。',
                            style: sansStyle(c, size: 12.5, color: c.muted),
                          ),
                        ),
                      ),
                      PrismCollapsible(
                        expanded:
                            _tunnelMode == 'quick' || _tunnelMode == 'token',
                        builder: (_) => _ModalGridRow(
                          label: '隧道传输协议',
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              PrismSegmented<String>(
                                value: _tunnelProtocol,
                                items: const [
                                  ('auto', '智能自动（防 TUN 拦截）'),
                                  ('http2', '强制 HTTP/2'),
                                  ('quic', '强制 QUIC'),
                                ],
                                onChanged: (v) =>
                                    setState(() => _tunnelProtocol = v),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                '自动模式下若检测到 Clash / Mihomo TUN Fake-IP 或 UDP 7844 受阻，将无缝切换至 TCP HTTP/2 稳定连通。',
                                style: sansStyle(c, size: 11.4, color: c.muted),
                              ),
                            ],
                          ),
                        ),
                      ),
                      PrismCollapsible(
                        expanded:
                            _tunnelMode == 'playit' && widget.backend != null,
                        builder: (_) => Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: widget.backend == null
                              ? const SizedBox.shrink()
                              : PlayitClaimAndDomainCard(
                                  backend: widget.backend!,
                                  profileId: _draftProfileId,
                                  claimMode: _playitClaimMode,
                                  onClaimModeChanged: (m) =>
                                      setState(() => _playitClaimMode = m),
                                  customClaimCtrl: _playitCustomClaimCtrl,
                                  domainMode: _playitDomainMode,
                                  onDomainModeChanged: (m) =>
                                      setState(() => _playitDomainMode = m),
                                  hostnameCtrl: _playitHostCtrl,
                                  transportSuffix:
                                      _transport == 'sse' ? '/sse' : '/mcp',
                                ),
                        ),
                      ),
                      PrismCollapsible(
                        expanded: _tunnelMode == 'ngrok',
                        builder: (_) => Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: Container(
                            width: double.infinity,
                            padding: const EdgeInsets.fromLTRB(13, 12, 13, 10),
                            decoration: ShapeDecoration(
                              color: c.recessed,
                              shape: prismSuperellipse(
                                18,
                                side: BorderSide(
                                  color: c.hairline.withValues(alpha: 0.65),
                                ),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                _ModalGridRow(
                                  label: 'Authtoken',
                                  child: PrismPasswordField(
                                    controller: _ngrokTokenCtrl,
                                    hintText:
                                        '粘贴 ngrok Authtoken（留空则沿用本机 ngrok.yml）',
                                  ),
                                ),
                                _ModalGridRow(
                                  label: '固定域名',
                                  child: TextField(
                                    controller: _ngrokDomainCtrl,
                                    style:
                                        monoStyle(c, size: 12.5, color: c.ink),
                                    decoration: const InputDecoration(
                                      hintText:
                                          '如 my-agent.ngrok-free.app（留空则随机分配）',
                                    ),
                                  ),
                                ),
                                Text(
                                  '填入 ngrok 免费静态域名（*.ngrok-free.app）或自定义域名后，每次重启公网 HTTPS 地址保持不变；亦支持直接粘贴完整 ngrok config add-authtoken 命令。',
                                  style: sansStyle(
                                    c,
                                    size: 11.5,
                                    color: c.muted,
                                    height: 1.45,
                                  ),
                                ),
                                if (widget.backend != null) ...[
                                  const SizedBox(height: 8),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 6,
                                    children: [
                                      PrismButton(
                                        label: '获取 Authtoken',
                                        compact: true,
                                        variant: PrismBtnVariant.ghost,
                                        leading: const Icon(
                                          Icons.vpn_key_outlined,
                                          size: 15,
                                        ),
                                        onPressed: () =>
                                            widget.backend!.openExternalUrl(
                                          'https://dashboard.ngrok.com/get-started/your-authtoken',
                                        ),
                                      ),
                                      PrismButton(
                                        label: '领取免费固定域名',
                                        compact: true,
                                        variant: PrismBtnVariant.ghost,
                                        leading: const Icon(
                                          Icons.open_in_new_rounded,
                                          size: 15,
                                        ),
                                        onPressed: () =>
                                            widget.backend!.openExternalUrl(
                                          'https://dashboard.ngrok.com/domains',
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                      PrismCollapsible(
                        expanded: _tunnelMode != 'none',
                        builder: (_) => Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: PrismCheckToggle(
                            value: _tunnelAuto,
                            label: '跟随 MCP 服务自动启停该隧道',
                            onChanged: (v) => setState(() => _tunnelAuto = v),
                          ),
                        ),
                      ),
                      _ModalGridRow(
                        label: '鉴权方式',
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: PrismSegmented<String>(
                            value: _authMode,
                            items: const [
                              ('oauth-local', 'OAuth 2.1'),
                              ('bearer', 'Bearer Key'),
                              ('none', '无鉴权'),
                            ],
                            onChanged: (v) => setState(() => _authMode = v),
                          ),
                        ),
                      ),
                      PrismCollapsible(
                        expanded: _authMode == 'oauth-local',
                        builder: (_) => Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 9,
                            ),
                            decoration: ShapeDecoration(
                              color: c.paper2,
                              shape: prismSuperellipse(
                                10,
                                side: BorderSide(color: c.hairline),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Wrap(
                                  alignment: WrapAlignment.spaceBetween,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  spacing: 8,
                                  runSpacing: 6,
                                  children: [
                                    Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(
                                          Icons.verified_user_outlined,
                                          size: 15,
                                          color: c.sage,
                                        ),
                                        const SizedBox(width: 6),
                                        Flexible(
                                          child: Text(
                                            '已启用 RFC 7591 动态注册（主流客户端免填密钥自动授权）',
                                            style: sansStyle(
                                              c,
                                              size: 11.8,
                                              color: c.muted,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    PrismButton(
                                      label: _showStaticOAuthCreds
                                          ? '收起静态凭证'
                                          : '高级静态凭证（备用）',
                                      compact: true,
                                      variant: PrismBtnVariant.ghost,
                                      onPressed: () => setState(
                                        () => _showStaticOAuthCreds =
                                            !_showStaticOAuthCreds,
                                      ),
                                    ),
                                  ],
                                ),
                                PrismCollapsible(
                                  expanded: _showStaticOAuthCreds,
                                  builder: (_) => Padding(
                                    padding: const EdgeInsets.only(top: 10),
                                    child: Column(
                                      children: [
                                        _ModalGridRow(
                                          label: 'Client ID (备选)',
                                          trailing: PrismButton(
                                            label: '随机',
                                            compact: true,
                                            onPressed: () => setState(() {
                                              _cidCtrl.text =
                                                  generateRandomToken(
                                                'mcp-client-',
                                                10,
                                              );
                                            }),
                                          ),
                                          child: TextField(
                                            controller: _cidCtrl,
                                            style: monoStyle(
                                              c,
                                              size: 12.5,
                                              color: c.ink,
                                            ),
                                          ),
                                        ),
                                        _ModalGridRow(
                                          label: 'Client Secret',
                                          trailing: PrismButton(
                                            label: '随机',
                                            compact: true,
                                            onPressed: () => setState(() {
                                              _csecCtrl.text =
                                                  generateRandomToken(
                                                'mcp-sec-',
                                                24,
                                              );
                                            }),
                                          ),
                                          child: PrismPasswordField(
                                            controller: _csecCtrl,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 10),
                                PrismWildcardRuleListCard(
                                  switchKey: const ValueKey(
                                    'profile-allow-all-redirects-switch',
                                  ),
                                  switchTitle: '允许所有回调地址 (Redirect URI)',
                                  switchSubtitleOn:
                                      '已放行任意合法回调地址（建议关闭以恢复默认回调地址白名单防护）',
                                  switchSubtitleOff:
                                      '默认开启白名单模式：仅允许匹配下方规则的回调地址（支持 * 与 ** 通配符，同步校验动态注册与 CIMD）',
                                  badgeOnText: '允许所有地址',
                                  badgeOffPrefix: '指定回调白名单',
                                  allowAll: _oauthAllowAllRedirects,
                                  onAllowAllChanged: (v) => setState(() {
                                    _oauthAllowAllRedirects = v;
                                    if (!v && _oauthRedirectRules.isEmpty) {
                                      _oauthRedirectRules = List<String>.from(
                                        kDefaultOAuthRedirectRules,
                                      );
                                    }
                                  }),
                                  rules: _oauthRedirectRules,
                                  onRulesChanged: (next) => setState(
                                    () => _oauthRedirectRules = next,
                                  ),
                                  rowHintText:
                                      '如 http://127.0.0.1:*/** 或 https://*.google.com/**',
                                  addRowLabel: '添加回调地址',
                                  quickPresets: const [
                                    ('127.0.0.1:*', 'http://127.0.0.1:*/**'),
                                    ('localhost:*', 'http://localhost:*/**'),
                                    ('Gemini', 'https://*.google.com/**'),
                                    (
                                      'Gemini OAuth',
                                      'https://*.googleusercontent.com/**',
                                    ),
                                    ('Claude', 'https://*.claude.ai/**'),
                                    ('ChatGPT', 'https://chatgpt.com/**'),
                                    ('Cursor', 'cursor://**'),
                                    ('VS Code', 'vscode://**'),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      PrismCollapsible(
                        expanded: _authMode == 'bearer',
                        builder: (_) => _ModalGridRow(
                          label: 'API Key',
                          trailing: PrismButton(
                            label: '随机',
                            compact: true,
                            onPressed: () => setState(() {
                              _apiKeyCtrl.text =
                                  generateRandomToken('sk-mcp-', 28);
                            }),
                          ),
                          child: PrismPasswordField(controller: _apiKeyCtrl),
                        ),
                      ),
                      _ModalGridRow(
                        label: '工作目录',
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_workDirHistory.isNotEmpty)
                              PrismDropMenu<String>(
                                value: _workDirHistory.contains(
                                  _workDirCtrl.text.trim(),
                                )
                                    ? _workDirCtrl.text.trim()
                                    : '',
                                leadingIcon: Icons.history_rounded,
                                prefixLabel: '历史',
                                tooltip: '历史工作目录',
                                minMenuWidth: 260,
                                maxMenuWidth: 460,
                                items: [
                                  if (!_workDirHistory.contains(
                                    _workDirCtrl.text.trim(),
                                  ))
                                    const PrismDropMenuItem<String>(
                                      value: '',
                                      label: '选择历史目录',
                                      icon: Icons.history_rounded,
                                    ),
                                  for (final d in _workDirHistory)
                                    PrismDropMenuItem<String>(
                                      value: d,
                                      label: d,
                                      icon: Icons.folder_outlined,
                                    ),
                                ],
                                onChanged: (v) {
                                  if (v.isEmpty) return;
                                  setState(() => _workDirCtrl.text = v);
                                },
                              ),
                            if (widget.backend != null &&
                                !widget.backend!.isAndroidPlatform) ...[
                              const SizedBox(width: 8),
                              PrismButton(
                                label: '选择目录',
                                compact: true,
                                onPressed: _pickWorkDir,
                              ),
                            ],
                          ],
                        ),
                        child: TextField(
                          controller: _workDirCtrl,
                          style: monoStyle(c, size: 12.5, color: c.ink),
                          decoration: const InputDecoration(
                            hintText: r'如 D:\Projects\my-app（仅允许 MCP 访问并修改该目录内文件）',
                          ),
                        ),
                      ),
                      const SizedBox(height: 6),
                      Divider(color: c.hairline, height: 22),
                      PrismCheckToggle(
                        value: _inheritPerm,
                        label: '继承全局默认权限（取消勾选可为该入口单独指定权限）',
                        onChanged: (v) => setState(() => _inheritPerm = v),
                      ),
                      PrismCollapsible(
                        expanded: !_inheritPerm,
                        builder: (_) => Padding(
                          padding: const EdgeInsets.only(top: 10),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: 16,
                                runSpacing: 6,
                                children: [
                                  PrismCheckToggle(
                                    value: _writable,
                                    label: '允许写入与执行',
                                    onChanged: (v) =>
                                        setState(() => _writable = v),
                                  ),
                                  PrismCheckToggle(
                                    value: _allowSecrets,
                                    label: '允许敏感文件',
                                    onChanged: (v) =>
                                        setState(() => _allowSecrets = v),
                                  ),
                                  PrismCheckToggle(
                                    value: _relaxedCmd,
                                    label: '客户端免弹窗声明',
                                    onChanged: (v) =>
                                        setState(() => _relaxedCmd = v),
                                  ),
                                  PrismCheckToggle(
                                    value: _allowCommands,
                                    label: '允许终端命令',
                                    onChanged: (v) =>
                                        setState(() => _allowCommands = v),
                                  ),
                                  PrismCheckToggle(
                                    value: _allowProcesses,
                                    label: '允许后台进程',
                                    onChanged: (v) =>
                                        setState(() => _allowProcesses = v),
                                  ),
                                  PrismCheckToggle(
                                    value: _allowExposures,
                                    label: '允许外网分享',
                                    onChanged: (v) =>
                                        setState(() => _allowExposures = v),
                                  ),
                                  PrismCheckToggle(
                                    value: _allowClipboardScreen,
                                    label: '允许剪贴板与截图',
                                    onChanged: (v) => setState(
                                      () => _allowClipboardScreen = v,
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 10),
                              PrismWildcardRuleListCard(
                                switchKey: const ValueKey(
                                  'profile-allow-all-roots-switch',
                                ),
                                switchTitle: '允许访问所有目录',
                                switchSubtitleOn:
                                    '默认开启：不限制工作目录范围（仍受只读与敏感文件保护约束）',
                                switchSubtitleOff:
                                    '仅允许访问下方指定目录或通配路径（支持 * 与 ** 通配符）',
                                badgeOnText: '全盘开放',
                                badgeOffPrefix: '指定目录白名单',
                                allowAll: _allowAllRoots,
                                onAllowAllChanged: (v) =>
                                    setState(() => _allowAllRoots = v),
                                rules: _rootRules,
                                onRulesChanged: (next) =>
                                    setState(() => _rootRules = next),
                                rowHintText:
                                    r'如 D:\Projects\** 或 ~/workspace/*',
                                addRowLabel: '添加目录路径',
                                onPickDirectory: widget.backend != null &&
                                        !widget.backend!.isAndroidPlatform
                                    ? () => widget.backend!
                                        .pickLocalSharePath(directory: true)
                                    : null,
                                quickPresets: const [
                                  ('主目录 ~/**', '~/**'),
                                  ('当前目录 ./**', './**'),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 10,
                runSpacing: 8,
                children: [
                  PrismButton(
                    label: '取消',
                    compact: true,
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                  PrismButton(
                    label: '确定保存',
                    compact: true,
                    variant: PrismBtnVariant.clay,
                    onPressed: _submit,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
class ProfileConnectDialog extends StatefulWidget {
  final ConsoleBackend backend;
  final Map<String, dynamic> profile;
  final List<String> effectiveBaseUrls;
  final ValueChanged<String> onToast;

  const ProfileConnectDialog({
    super.key,
    required this.backend,
    required this.profile,
    required this.effectiveBaseUrls,
    required this.onToast,
  });

  @override
  State<ProfileConnectDialog> createState() => _ProfileConnectDialogState();
}

class _ProfileConnectDialogState extends State<ProfileConnectDialog> {
  late String _selectedBaseUrl;
  Map<String, dynamic>? _healthResult;
  bool _checking = false;
  bool _showQr = false;

  @override
  void initState() {
    super.initState();
    _selectedBaseUrl = widget.effectiveBaseUrls.isNotEmpty
        ? widget.effectiveBaseUrls.first
        : 'http://127.0.0.1:8000';
  }

  Future<void> _testHealth() async {
    setState(() => _checking = true);
    try {
      final r = await runWithMinDuration(
        () => widget.backend.checkHealth(_selectedBaseUrl),
      );
      if (mounted) setState(() => _healthResult = r);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  String _withScheme(String raw, String scheme) {
    final stripped =
        raw.trim().replaceFirst(RegExp(r'^https?://', caseSensitive: false), '');
    return '$scheme://$stripped';
  }

  Widget _copyRow(
    PrismPalette c,
    String label,
    String val,
    bool stackRow, {
    bool isUrl = false,
  }) {
    if (val.isEmpty) return const SizedBox.shrink();
    final valueBox = Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8.5),
      decoration: ShapeDecoration(
        color: c.recessed,
        shape: prismSuperellipse(
          14,
          side: BorderSide(color: c.hairline.withValues(alpha: 0.65)),
        ),
      ),
      child: SelectableText(
        val,
        maxLines: 1,
        style: monoStyle(c, size: 12, color: c.ink),
      ),
    );
    final Widget copyBtn = isUrl
        ? EndpointCopyDropButton(
            label: '复制',
            options: [
              EndpointCopyOption(
                badge: 'HTTPS',
                url: _withScheme(val, 'https'),
                isHighlight: true,
              ),
              EndpointCopyOption(
                badge: 'HTTP',
                url: _withScheme(val, 'http'),
              ),
            ],
            onSelect: (opt) {
              Clipboard.setData(ClipboardData(text: opt.url));
              widget.onToast('已复制 $label (${opt.badge})');
            },
          )
        : PrismButton(
            label: '复制',
            compact: true,
            leading: const Icon(Icons.copy_rounded),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: val));
              widget.onToast('已复制 $label');
            },
          );

    if (stackRow) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(label, style: sansStyle(c, size: 12.5, color: c.muted)),
                copyBtn,
              ],
            ),
            const SizedBox(height: 5),
            valueBox,
          ],
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 9),
      child: Row(
        children: [
          SizedBox(
            width: 114,
            child: Text(label, style: sansStyle(c, size: 12.5, color: c.muted)),
          ),
          Expanded(child: valueBox),
          const SizedBox(width: 8),
          copyBtn,
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = PrismPalette.of(context);
    final p = widget.profile;
    final base = _selectedBaseUrl.replaceAll(RegExp(r'/+$'), '');
    final tr = (p['transport'] ?? 'dual').toString();
    final auth = (p['auth_mode'] ?? 'oauth-local').toString();
    final compact = MediaQuery.sizeOf(context).width < 520;
    final hasMultiUrls = widget.effectiveBaseUrls.length > 1;

    return Dialog(
      backgroundColor: c.paper,
      elevation: 0,
      insetPadding: EdgeInsets.symmetric(
        horizontal: compact ? 14 : 28,
        vertical: 18,
      ),
      shape: prismSuperellipse(
        28,
        side: BorderSide(color: c.hairline.withValues(alpha: 0.72)),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 585, maxHeight: 700),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            compact ? 18 : 24,
            18,
            compact ? 18 : 24,
            16,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Row(
                      children: [
                        const PrismSparkIcon(size: 18),
                        const SizedBox(width: 10),
                        Flexible(
                          child: Text(
                            '${p['name']} · 连接信息',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: serifTitleStyle(c, size: 19.5),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  PrismButton(
                    label: '关闭',
                    compact: true,
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Flexible(
                child: SingleChildScrollView(
                  child: LayoutBuilder(
                    builder: (ctx, box) {
                      final stackRow = box.maxWidth < 430;
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (hasMultiUrls)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 11),
                              child: Wrap(
                                alignment: WrapAlignment.spaceBetween,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                spacing: 8,
                                runSpacing: 6,
                                children: [
                                  Text(
                                    '切换查看与检测地址 (${widget.effectiveBaseUrls.length} 个)',
                                    style: sansStyle(
                                      c,
                                      size: 12.5,
                                      weight: FontWeight.w500,
                                      color: c.muted,
                                    ),
                                  ),
                                  PrismDropMenu<String>(
                                    value: _selectedBaseUrl,
                                    leadingIcon: Icons.lan_outlined,
                                    minMenuWidth: 240,
                                    items: [
                                      for (final u in widget.effectiveBaseUrls)
                                        PrismDropMenuItem(
                                          value: u,
                                          label: u,
                                          icon: u.startsWith('https://')
                                              ? Icons.lock_outline_rounded
                                              : Icons.router_outlined,
                                        ),
                                    ],
                                    onChanged: (nextUrl) {
                                      setState(() {
                                        _selectedBaseUrl = nextUrl;
                                        _healthResult = null;
                                      });
                                    },
                                  ),
                                ],
                              ),
                            ),
                          if (tr == 'dual' || tr == 'http')
                            _copyRow(
                              c,
                              'Streamable HTTP',
                              '$base/mcp',
                              stackRow,
                              isUrl: true,
                            ),
                          if (tr == 'dual' || tr == 'sse')
                            _copyRow(
                              c,
                              'Legacy SSE URL',
                              '$base/sse',
                              stackRow,
                              isUrl: true,
                            ),
                          _copyRow(
                            c,
                            '管理面板',
                            '$base/dashboard/',
                            stackRow,
                            isUrl: true,
                          ),
                          if (auth == 'oauth-local') ...[
                            Container(
                              margin: const EdgeInsets.only(bottom: 10, top: 2),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 9,
                              ),
                              decoration: ShapeDecoration(
                                color: c.sageBg,
                                shape: prismSuperellipse(
                                  16,
                                  side: BorderSide(
                                    color: c.sage.withValues(alpha: 0.25),
                                  ),
                                ),
                              ),
                              child: Text(
                                '支持无感动态授权：客户端直接填入上方 Streamable HTTP 地址并输入本地密码即可完成连接；下方静态凭证仅供不支持动态注册的旧版客户端备用。',
                                style: sansStyle(
                                  c,
                                  size: 12,
                                  color: c.sage,
                                  height: 1.48,
                                ),
                              ),
                            ),
                            _copyRow(
                              c,
                              'OAuth Client ID',
                              (p['oauth_client_id'] ?? '').toString(),
                              stackRow,
                            ),
                            _copyRow(
                              c,
                              'Client Secret',
                              (p['oauth_client_secret'] ?? '').toString(),
                              stackRow,
                            ),
                          ] else if (auth == 'bearer') ...[
                            _copyRow(
                              c,
                              'Bearer Key',
                              (p['api_key'] ?? '').toString(),
                              stackRow,
                            ),
                          ],
                        ],
                      );
                    },
                  ),
                ),
              ),
              const SizedBox(height: 12),
              if (_showQr) ...[
                Center(
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: PrismQrCodeBox(
                      data: tr == 'sse' ? '$base/sse' : '$base/mcp',
                      size: 168,
                    ),
                  ),
                ),
              ],
              if (_healthResult != null) ...[
                _DialogHealthCard(result: _healthResult!),
                const SizedBox(height: 10),
              ],
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 8,
                children: [
                  PrismButton(
                    label: _showQr ? '收起二维码' : '扫码连接',
                    compact: true,
                    variant: PrismBtnVariant.ghost,
                    leading: const Icon(Icons.qr_code_rounded),
                    onPressed: () => setState(() => _showQr = !_showQr),
                  ),
                  PrismButton(
                    label: '一键写入 AI 客户端',
                    compact: true,
                    variant: PrismBtnVariant.clay,
                    leading: const Icon(Icons.bolt_rounded),
                    onPressed: () {
                      showPrismDialog<void>(
                        context: context,
                        builder: (ctx) => ClientOnboardingDialog(
                          backend: widget.backend,
                          serverKey: 'agent-mcp',
                          mcpUrl: tr == 'sse' ? '$base/sse' : '$base/mcp',
                          transport: tr == 'sse' ? 'sse' : 'http',
                          bearerToken: auth == 'bearer'
                              ? (p['api_key'] ?? '').toString()
                              : null,
                          onToast: widget.onToast,
                        ),
                      );
                    },
                  ),
                  PrismButton(
                    label: _checking ? '测试中...' : '测试 /health 连通性',
                    compact: true,
                    loading: _checking,
                    leading: const Icon(Icons.monitor_heart_outlined),
                    variant: PrismBtnVariant.ink,
                    onPressed: _checking ? null : _testHealth,
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ModalGridRow extends StatelessWidget {
  final String label;
  final Widget child;
  final Widget? trailing;

  const _ModalGridRow({
    required this.label,
    required this.child,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final c = PrismPalette.of(context);
    return LayoutBuilder(
      builder: (ctx, box) {
        if (box.maxWidth < 480) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Flexible(
                      child: Text(
                        label,
                        style: sansStyle(
                          c,
                          size: 13,
                          weight: FontWeight.w500,
                          color: c.muted,
                        ),
                      ),
                    ),
                    if (trailing != null) ...[
                      const SizedBox(width: 8),
                      trailing!,
                    ],
                  ],
                ),
                const SizedBox(height: 6),
                child,
              ],
            ),
          );
        }
        return Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Row(
            children: [
              SizedBox(
                width: 152,
                child: Padding(
                  padding: const EdgeInsets.only(right: 12),
                  child: Text(label, style: sansStyle(c, size: 13, color: c.muted)),
                ),
              ),
              Expanded(child: child),
              if (trailing != null) ...[
                const SizedBox(width: 8),
                trailing!,
              ],
            ],
          ),
        );
      },
    );
  }
}

class _DialogHealthCard extends StatelessWidget {
  final Map<String, dynamic> result;

  const _DialogHealthCard({required this.result});

  @override
  Widget build(BuildContext context) {
    final c = PrismPalette.of(context);
    final ok = result['ok'] == true;
    final rawBody = (result['body'] ?? '').toString().trim();
    final topErr = (result['error'] ?? '').toString().trim();
    final probes = ((result['probes'] as List?) ?? const [])
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();

    Map<String, dynamic>? parsedBody;
    if (rawBody.startsWith('{')) {
      try {
        final d = jsonDecode(rawBody);
        if (d is Map) parsedBody = Map<String, dynamic>.from(d);
      } catch (_) {}
    }

    final accent = ok ? c.sage : c.danger;
    final bg = ok ? c.sageBg : c.dangerBg;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: ShapeDecoration(
        color: bg,
        shape: prismSuperellipse(
          18,
          side: BorderSide(color: accent.withValues(alpha: 0.35)),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Icon(
                ok ? Icons.check_circle_rounded : Icons.error_outline_rounded,
                size: 16,
                color: accent,
              ),
              Text(
                ok ? '服务连通正常' : '双协议探测均未连通',
                style: sansStyle(
                  c,
                  size: 12.5,
                  weight: FontWeight.w600,
                  color: accent,
                ),
              ),
              if (ok && parsedBody != null && parsedBody['server_name'] != null)
                PrismPill(
                  text: '${parsedBody['server_name']}',
                  mono: false,
                  bg: c.paper2.withValues(alpha: 0.82),
                ),
            ],
          ),
          if (probes.isNotEmpty) ...[
            const SizedBox(height: 8),
            for (var i = 0; i < probes.length; i++) ...[
              if (i > 0) const SizedBox(height: 5),
              Row(
                children: [
                  PrismPill(
                    text: '${probes[i]['protocol'] ?? ''}'.toUpperCase(),
                    fg: '${probes[i]['protocol']}'.toUpperCase() == 'HTTPS'
                        ? c.sage
                        : c.clay,
                    bg: c.paper2,
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: SelectableText(
                      '${probes[i]['url'] ?? ''}',
                      maxLines: 1,
                      style: monoStyle(c, size: 11.2, color: c.inkSoft),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Builder(
                    builder: (_) {
                      final probeOk = probes[i]['ok'] == true;
                      final statusCode = probes[i]['status_code'];
                      final rawLat = probes[i]['latency_ms'];
                      final latMs = rawLat is num ? rawLat.round() : null;
                      final isSlow = probeOk && latMs != null && latMs > 800;
                      final statusText = (probes[i]['status_text'] ?? '').toString();
                      final displayText = probeOk && statusCode == 200 && latMs != null
                          ? (statusText.startsWith('↪')
                              ? '$statusText · $latMs ms'
                              : 'HTTP 200 · $latMs ms')
                          : statusText;
                      final fgColor = probeOk
                          ? (isSlow
                              ? (c.isDark
                                  ? const Color(0xFFF59E0B)
                                  : const Color(0xFFD97706))
                              : c.sage)
                          : (ok ? c.muted : c.danger);
                      return PrismPill(
                        text: '${probeOk ? "✓ " : "✕ "}$displayText',
                        mono: probeOk && latMs != null,
                        fg: fgColor,
                        bg: c.paper2,
                      );
                    },
                  ),
                ],
              ),
            ],
          ] else if (!ok && topErr.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(topErr, style: monoStyle(c, size: 11.5, color: c.danger)),
          ],
        ],
      ),
    );
  }
}