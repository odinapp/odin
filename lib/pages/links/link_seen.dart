import 'dart:async';

import 'package:flutter/material.dart';
import 'package:odin/design/design.dart';
import 'package:odin/pages/links/links.dart' show linkEnded, linkTimeLeft;
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:provider/provider.dart';

/// True once a one-download link has been downloaded and stopped working.
bool isLinkClosed(core.PendingUpload u) =>
    u.once && u.activity == core.LinkActivity.downloaded;

/// Activity-first status line for a finished link card.
String linkStatusLabel(core.PendingUpload u, [DateTime? now]) {
  if (linkEnded(u, now)) return 'Ended';
  if (isLinkClosed(u)) return 'Downloaded, link closed';
  final left = linkTimeLeft(u, now);
  return switch (u.activity) {
    core.LinkActivity.notOpened => 'Not opened yet · $left',
    core.LinkActivity.opened => 'Opened · $left',
    core.LinkActivity.downloaded => 'Downloaded · $left',
    null => left,
  };
}

/// Status line shown under the ticket on Sent, LinkPage and ShareDetails.
String? linkSeenText(core.LinkActivity? activity, {bool once = false}) =>
    switch (activity) {
      null => null,
      core.LinkActivity.notOpened => 'Not opened yet',
      core.LinkActivity.opened => 'Opened, not downloaded yet',
      core.LinkActivity.downloaded when once =>
        'Downloaded. The link has stopped working.',
      core.LinkActivity.downloaded => 'Downloaded',
    };

/// Shows whether the link has been opened or downloaded, polling every 15 s
/// while mounted and in the foreground until it is downloaded.
class LinkSeen extends StatefulWidget {
  const LinkSeen(
    this.id, {
    super.key,
    this.color,
    this.align = TextAlign.center,
  });

  final String id;
  final Color? color;
  final TextAlign align;

  @override
  State<LinkSeen> createState() => _LinkSeenState();
}

class _LinkSeenState extends State<LinkSeen> {
  static const _interval = Duration(seconds: 15);
  AppLifecycleListener? _lifecycle;
  Timer? _timer;
  bool _inForeground = true;
  OdinNotifier? _notifier;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    try {
      _notifier = Provider.of<OdinNotifier>(context, listen: false);
    } on ProviderNotFoundException {
      _notifier = null;
    }
  }

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onResume: _onResume,
      onPause: _onPause,
      onHide: _onPause,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _refresh();
      _syncTimer();
    });
  }

  @override
  void didUpdateWidget(LinkSeen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.id != widget.id) {
      _refresh();
      _syncTimer();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _lifecycle?.dispose();
    super.dispose();
  }

  core.PendingUpload? _item() {
    final notifier = _notifier;
    if (notifier == null) return null;
    final items = notifier.pendingItems;
    for (final u in items) {
      if (u.id == widget.id) return u;
    }
    return null;
  }

  bool get _isDownloaded => _item()?.activity == core.LinkActivity.downloaded;

  void _refresh() {
    final notifier = _notifier;
    if (!mounted || notifier == null || !_inForeground || _isDownloaded) return;
    unawaited(notifier.refreshActivity(widget.id));
  }

  void _onResume() {
    _inForeground = true;
    _refresh();
    _syncTimer();
  }

  void _onPause() {
    _inForeground = false;
    _timer?.cancel();
    _timer = null;
  }

  void _syncTimer() {
    if (!mounted || !_inForeground || _isDownloaded) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    _timer ??= Timer.periodic(_interval, (_) {
      if (_isDownloaded) {
        _timer?.cancel();
        _timer = null;
        return;
      }
      _refresh();
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_notifier == null) return const SizedBox.shrink();
    final state = context
        .select<OdinNotifier, ({core.LinkActivity? activity, bool once})>((n) {
          for (final u in n.pendingItems) {
            if (u.id == widget.id) {
              return (activity: u.activity, once: u.once);
            }
          }
          return (activity: null, once: false);
        });
    if (state.activity == core.LinkActivity.downloaded && _timer != null) {
      _timer?.cancel();
      _timer = null;
    }
    final text = linkSeenText(state.activity, once: state.once);
    if (text == null) return const SizedBox.shrink();
    return Body(
      text,
      size: 13.5,
      color: widget.color,
      align: widget.align,
      live: true,
    );
  }
}
