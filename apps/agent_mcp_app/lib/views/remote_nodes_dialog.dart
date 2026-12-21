import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/console_backend.dart';
import '../theme/prism_theme.dart';

Future<void> showRemoteNodesManagerDialog(
  BuildContext context, {
  required ConsoleBackend backend,
  required ValueChanged<String> onToast,
  required Future<void> Function(String nodeId) onSwitchNode,
}) {
  return showPrismDialog<void>(
    context: context,
    builder: (ctx) => _RemoteNodesDialog(
      backend: backend,
      onToast: onToast,
      onSwitchNode: onSwitchNode,
    ),
  );
}

class _RemoteNodesDialog extends StatefulWidget {
  final ConsoleBackend backend;
  final ValueChanged<String> onToast;
  final Future<void> Function(String nodeId) onSwitchNode;

  const _RemoteNodesDialog({
    required this.backend,
    required this.onToast,
    required this.onSwitchNode,
  });

  @override
  State<_RemoteNodesDialog> createState() => _RemoteNodesDialogState();
}

class _RemoteNodesDialogState extends State<_RemoteNodesDialog> {
  final _nameCtrl = TextEditingController();
  final _urlCtrl = TextEditingController();
  final _pwdCtrl = TextEditingController();
  final _bearerCtrl = TextEditingController();

  bool _formOpen = false;
  String? _editingId;
  bool _probing = false;
  bool _probingAll = false;
  bool _saving = false;
  String? _probeMsg;
  bool _probeOk = false;
  final Map<String, Map<String, dynamic>> _nodeHeartbeats = {};

  @override
  void initState() {
    super.initState();
    if (widget.backend.savedNodes.where((n) => !n.isLocal).isEmpty) {
      _formOpen = true;
    }
    unawaited(_probeAllNodes());
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _urlCtrl.dispose();
    _pwdCtrl.dispose();
    _bearerCtrl.dispose();
    super.dispose();
  }

  Future<void> _probeAllNodes() async {
    if (_probingAll) return;
    setState(() => _probingAll = true);
    try {
      final nodes = widget.backend.savedNodes;
      await Future.wait(
        nodes.map((node) async {
          final res = await widget.backend.probeRemoteNodeHealth(node);
          if (mounted) {
            setState(() => _nodeHeartbeats[node.id] = res);
          }
        }),
      );
    } finally {
      if (mounted) setState(() => _probingAll = false);
    }
  }

  void _startAdd() {
    setState(() {
      _editingId = null;
      _nameCtrl.clear();
      _urlCtrl.clear();
      _pwdCtrl.clear();
      _bearerCtrl.clear();
      _probeMsg = null;
      _formOpen = true;
    });
  }

  void _startEdit(ConsoleNodeProfile node) {
    setState(() {
      _editingId = node.id;
      _nameCtrl.text = node.name;
      _urlCtrl.text = node.baseUrl;
      _pwdCtrl.text = node.savedPassword;
      _bearerCtrl.text = node.bearerToken;
      _probeMsg = null;
      _formOpen = true;
    });
  }

  Future<void> _probeDraft() async {
    final cleanUrl = normalizeRemoteBaseUrl(_urlCtrl.text);
    if (cleanUrl.isEmpty) {
      setState(() {
        _probeOk = false;
        _probeMsg = '请先输入远程服务器、电脑或手机节点的域名 / Tailscale / 局域网地址';
      });
      return;
    }
    setState(() {
      _probing = true;
      _probeMsg = null;
    });
    try {
      final tempNode = ConsoleNodeProfile(
        id: 'draft',
        name: _nameCtrl.text.trim(),
        baseUrl: cleanUrl,
        savedPassword: _pwdCtrl.text,
        bearerToken: _bearerCtrl.text.trim(),
      );
      final res = await widget.backend.probeRemoteNodeHealth(tempNode);
      final ok = res['ok'] == true;
      final ms = res['latency_ms'];
      final ver = (res['version'] ?? '').toString();
      if (mounted) {
        setState(() {
          _probeOk = ok;
          _probeMsg = ok
              ? '连通成功${ms != null ? " · ${ms}ms" : ""}${ver.isNotEmpty ? " · v$ver" : ""}'
              : '未连通：${res['error'] ?? "HTTP ${res['status_code'] ?? "-"}"}';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _probeOk = false;
          _probeMsg = '探测失败：$e';
        });
      }
    } finally {
      if (mounted) setState(() => _probing = false);
    }
  }

  Future<void> _saveAndConnect() async {
    final cleanUrl = normalizeRemoteBaseUrl(_urlCtrl.text);
    if (cleanUrl.isEmpty) {
      widget.onToast('请输入有效的远程节点地址');
      return;
    }
    setState(() => _saving = true);
    try {
      final entry = await widget.backend.upsertRemoteNode(
        id: _editingId,
        name: _nameCtrl.text.trim(),
        baseUrl: cleanUrl,
        savedPassword: _pwdCtrl.text,
        bearerToken: _bearerCtrl.text.trim(),
      );
      if (!mounted) return;
      Navigator.of(context).pop();
      await widget.onSwitchNode(entry.id);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _confirmDeleteNode(
    ConsoleNodeProfile node,
    String activeId,
  ) async {
    final ok = await showPrismConfirmDialog(
      context,
      title: '移除远程节点',
      message: '确认移除远程节点「${node.name}」吗？（不会影响远端正在运行的服务）',
      confirmText: '移除节点',
      destructive: true,
    );
    if (!ok || !mounted) return;
    final wasActive = node.id == activeId;
    await widget.backend.deleteRemoteNode(node.id);
    if (!mounted) return;
    setState(() => _nodeHeartbeats.remove(node.id));
    widget.onToast('已移除节点「${node.name}」');
    if (wasActive) {
      await widget.onSwitchNode('local');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = PrismPalette.of(context);
    final nodes = widget.backend.savedNodes;
    final activeId = widget.backend.activeNode.id;
    final lanIps = widget.backend.deviceLanIps;

    return SafeArea(
      child: Dialog(
        backgroundColor: c.paper,
        elevation: 0,
        insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        shape: prismSuperellipse(
          28,
          side: BorderSide(color: c.hairline.withValues(alpha: 0.72)),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 540, maxHeight: 700),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 16, 14),
                child: Row(
                  children: [
                    Container(
                      width: 38,
                      height: 38,
                      decoration: ShapeDecoration(
                        color: c.sageBg,
                        shape: prismSuperellipse(13),
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        Icons.hub_rounded,
                        size: 18,
                        color: c.sage,
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '节点切换与实时心跳监控',
                            style: serifTitleStyle(c, size: 17),
                          ),
                          Text(
                            '并行探测本机与多台远程服务器、电脑或手机节点的在线延迟',
                            style: sansStyle(c, size: 11.8, color: c.muted),
                          ),
                        ],
                      ),
                    ),
                    PrismButton(
                      label: '',
                      compact: true,
                      loading: _probingAll,
                      tooltip: '并行刷新全部节点心跳',
                      variant: PrismBtnVariant.ghost,
                      leading: const Icon(Icons.refresh_rounded, size: 17),
                      onPressed: _probingAll ? null : _probeAllNodes,
                    ),
                    PrismButton(
                      label: '关闭',
                      compact: true,
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),
              ),
              Divider(color: c.hairline, height: 1),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      PrismListGroup(
                        dividerIndent: 46,
                        children: [
                          for (final node in nodes)
                            _NodeProfileTile(
                              node: node,
                              isActive: node.id == activeId,
                              lanIps: node.isLocal ? lanIps : const [],
                              heartbeat: _nodeHeartbeats[node.id],
                              onConnect: () async {
                                Navigator.of(context).pop();
                                await widget.onSwitchNode(node.id);
                              },
                              onEdit:
                                  node.isLocal ? null : () => _startEdit(node),
                              onDelete: node.isLocal
                                  ? null
                                  : () => _confirmDeleteNode(node, activeId),
                              onCopyEndpoint: (txt) {
                                Clipboard.setData(ClipboardData(text: txt));
                                widget.onToast('已复制地址：$txt');
                              },
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      if (!_formOpen)
                        Align(
                          alignment: Alignment.centerLeft,
                          child: PrismButton(
                            label: '添加远程节点（服务器 / 电脑 / 手机）',
                            compact: true,
                            leading: const Icon(Icons.add_rounded),
                            onPressed: _startAdd,
                          ),
                        ),
                      PrismCollapsible(
                        expanded: _formOpen,
                        builder: (_) => Container(
                          margin: const EdgeInsets.only(top: 4),
                          padding: const EdgeInsets.all(14),
                          decoration: ShapeDecoration(
                            color: c.paper2,
                            shape: prismSuperellipse(
                              20,
                              side: BorderSide(
                                color: c.hairline.withValues(alpha: 0.65),
                              ),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      _editingId == null
                                          ? '新增远程节点连接'
                                          : '编辑远程节点连接',
                                      style: sansStyle(
                                        c,
                                        size: 13.2,
                                        weight: FontWeight.w600,
                                        color: c.ink,
                                      ),
                                    ),
                                  ),
                                  if (nodes.length > 1)
                                    PrismButton(
                                      label: '收起',
                                      compact: true,
                                      variant: PrismBtnVariant.ghost,
                                      onPressed: () =>
                                          setState(() => _formOpen = false),
                                    ),
                                ],
                              ),
                              const SizedBox(height: 10),
                              TextField(
                                controller: _nameCtrl,
                                style: sansStyle(c, size: 13, color: c.ink),
                                decoration: const InputDecoration(
                                  labelText: '节点名称',
                                  hintText: '例如：Omen 主力电脑 / 云端服务器 / 手机节点',
                                ),
                              ),
                              const SizedBox(height: 10),
                              TextField(
                                controller: _urlCtrl,
                                style: monoStyle(c, size: 12.5, color: c.ink),
                                decoration: const InputDecoration(
                                  labelText: '远程地址（公网 HTTPS / Tailscale / 局域网）',
                                  hintText:
                                      'https://omen-mcp.example.com 或 100.x.y.z:8000',
                                ),
                              ),
                              const SizedBox(height: 10),
                              PrismPasswordField(
                                controller: _pwdCtrl,
                                hintText: '管理密码（可选保存，免重复登录）',
                              ),
                              const SizedBox(height: 10),
                              PrismPasswordField(
                                controller: _bearerCtrl,
                                hintText: 'Bearer Token 网关令牌（可选，自动附带 Authorization 头）',
                              ),
                              if (_probeMsg != null) ...[
                                const SizedBox(height: 10),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 7,
                                  ),
                                  decoration: ShapeDecoration(
                                    color: _probeOk ? c.sageBg : c.dangerBg,
                                    shape: prismSuperellipse(14),
                                  ),
                                  child: Text(
                                    _probeMsg!,
                                    style: sansStyle(
                                      c,
                                      size: 12,
                                      weight: FontWeight.w500,
                                      color: _probeOk ? c.sage : c.danger,
                                    ),
                                  ),
                                ),
                              ],
                              const SizedBox(height: 12),
                              Wrap(
                                alignment: WrapAlignment.end,
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  PrismButton(
                                    label: _probing ? '探测中...' : '测试连通',
                                    compact: true,
                                    loading: _probing,
                                    leading: const Icon(
                                      Icons.network_check_rounded,
                                    ),
                                    onPressed: _saving ? null : _probeDraft,
                                  ),
                                  PrismButton(
                                    label: _saving ? '连接中...' : '保存并切换连接',
                                    compact: true,
                                    loading: _saving,
                                    variant: PrismBtnVariant.clay,
                                    leading: const Icon(Icons.link_rounded),
                                    onPressed:
                                        _probing ? null : _saveAndConnect,
                                  ),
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
            ],
          ),
        ),
      ),
    );
  }
}

class _NodeProfileTile extends StatelessWidget {
  final ConsoleNodeProfile node;
  final bool isActive;
  final List<String> lanIps;
  final Map<String, dynamic>? heartbeat;
  final VoidCallback onConnect;
  final VoidCallback? onEdit;
  final VoidCallback? onDelete;
  final ValueChanged<String> onCopyEndpoint;

  const _NodeProfileTile({
    required this.node,
    required this.isActive,
    required this.lanIps,
    this.heartbeat,
    required this.onConnect,
    required this.onCopyEndpoint,
    this.onEdit,
    this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    final c = PrismPalette.of(context);
    final subText = node.isLocal
        ? (lanIps.isNotEmpty
            ? '本机内置引擎 · 局域网 ${lanIps.first}'
            : '本机内置 Dart 原生 MCP 服务引擎')
        : node.baseUrl;

    final hb = heartbeat;
    final hbOk = hb?['ok'] == true;
    final hbMs = hb?['latency_ms'];
    final hbVer = (hb?['version'] ?? '').toString();

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
      color: isActive ? c.clay.withValues(alpha: 0.06) : Colors.transparent,
      child: Row(
        children: [
          Stack(
            clipBehavior: Clip.none,
            children: [
              Icon(
                node.isLocal ? Icons.dns_rounded : Icons.computer_rounded,
                size: 18,
                color: isActive ? c.clay : c.muted,
              ),
              if (hb != null)
                Positioned(
                  right: -3,
                  bottom: -2,
                  child: Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      color: hbOk ? c.sage : c.danger,
                      shape: BoxShape.circle,
                      border: Border.all(color: c.paper2, width: 1.5),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      node.name,
                      style: sansStyle(
                        c,
                        size: 13.2,
                        weight: FontWeight.w600,
                        color: c.ink,
                      ),
                    ),
                    PrismPill(
                      text: node.isLocal ? '本机' : '远程',
                      mono: false,
                      fg: isActive ? c.clay : c.muted,
                      bg: c.paper3,
                    ),
                    if (hb != null)
                      PrismPill(
                        text: hbOk
                            ? (node.isLocal
                                ? '运行中${hbVer.isNotEmpty ? " · v$hbVer" : ""}'
                                : '${hbMs ?? 0}ms${hbVer.isNotEmpty ? " · v$hbVer" : ""}')
                            : '离线',
                        mono: !node.isLocal && hbOk,
                        fg: hbOk ? c.sage : c.danger,
                        bg: hbOk ? c.sageBg : c.dangerBg,
                      ),
                    if (!node.isLocal &&
                        (node.savedPassword.isNotEmpty ||
                            node.bearerToken.isNotEmpty))
                      PrismPill(
                        text: node.bearerToken.isNotEmpty ? 'Bearer' : '免密记忆',
                        mono: false,
                        fg: c.sage,
                        bg: c.sageBg,
                      ),
                  ],
                ),
                const SizedBox(height: 2),
                GestureDetector(
                  onTap: node.isLocal
                      ? null
                      : () => onCopyEndpoint(node.baseUrl),
                  child: Text(
                    subText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: monoStyle(c, size: 11.4, color: c.muted),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          if (onEdit != null)
            PrismButton(
              label: '',
              compact: true,
              variant: PrismBtnVariant.ghost,
              tooltip: '编辑节点',
              leading: const Icon(Icons.edit_outlined, size: 15.5),
              onPressed: onEdit,
            ),
          if (onDelete != null)
            PrismButton(
              label: '',
              compact: true,
              variant: PrismBtnVariant.ghost,
              tooltip: '移除节点',
              leading: Icon(
                Icons.delete_outline_rounded,
                size: 16,
                color: c.danger,
              ),
              onPressed: onDelete,
            ),
          const SizedBox(width: 4),
          PrismButton(
            label: isActive ? '当前' : '切换',
            compact: true,
            variant: isActive ? PrismBtnVariant.ghost : PrismBtnVariant.clay,
            onPressed: isActive ? null : onConnect,
          ),
        ],
      ),
    );
  }
}
