import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:auto_route/auto_route.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/svg.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:intl/intl.dart';
import 'package:odin/constants/app.dart';
import 'package:odin/constants/colors.dart';
import 'package:odin/constants/images.dart';
import 'package:odin/constants/sharing_policy.dart';
import 'package:odin/design/design.dart';
import 'package:odin/design/nearby_parts.dart';
import 'package:odin/design/stickers.dart';
import 'package:odin/design/transfer_pages.dart';
import 'package:odin/pages/home/home_page.dart'
    show pickFilesToSend, showOdinHomeSnackBar;
import 'package:odin/pages/links/link_seen.dart';
import 'package:odin/pages/links/links.dart';
import 'package:odin/pages/pro/paywall_sheet.dart';
import 'package:odin/pages/upload/widgets/send_extras.dart';
import 'package:odin/providers/odin_notifier.dart';
import 'package:odin_core/odin_core.dart' as core;
import 'package:odin/router/router.dart';
import 'package:odin/services/billing_service.dart';
import 'package:odin/services/locator.dart';
import 'package:odin/services/nearby_host.dart';
import 'package:odin/services/rating_prompt.dart';
import 'package:odin/widgets/keep_transfer_on_back.dart';
import 'package:odin/constants/size.dart';
import 'package:odin/utilities/byte_formatter.dart';
import 'package:odin/utilities/networking.dart';
import 'package:odin/utilities/mobile_a11y.dart';
import 'package:odin/utilities/responsive.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart' as share_plus;

part 'widgets/main_container.dart';
part 'widgets/mobile_upload.dart';
part 'widgets/nearby_send.dart';
part 'widgets/back_button.dart';
part 'widgets/cross_button.dart';
part 'widgets/header_text.dart';
part 'widgets/info_text.dart';
part 'widgets/progress_bar.dart';
part 'widgets/success_body.dart';
part 'widgets/failure_body.dart';
part 'widgets/ready_body.dart';
part 'widgets/share_details.dart';

String _fileBaseName(String path) => path.split(RegExp(r'[/\\]')).last;

final _isFolderCache = Expando<bool>('isFolder');

bool _isFolder(File file) =>
    !kIsWeb &&
    (_isFolderCache[file] ??= FileSystemEntity.isDirectorySync(file.path));

String _countText(List<File> files) => files.length == 1
    ? _isFolder(files.single)
          ? '1 folder'
          : '1 file'
    : _manyText(files);

String _manyText(List<File> files) =>
    '${files.length} ${files.any(_isFolder) ? 'items' : 'files'}';

String _turnText(Duration left) {
  final seconds = math.max(1, (left.inMilliseconds / 1000).ceil());
  return 'Your turn in $seconds second${seconds == 1 ? '' : 's'}';
}

/// Why [files] can't go, and what would help.
String _overLimitText({
  required List<File> files,
  required int total,
  required SharingTier tier,
  required bool canBuy,
  required bool sellable,
}) {
  final max = SharingPolicy.month;
  final single = files.length == 1;
  if (single && total > max.maxBytes) {
    final noun = _isFolder(files.single) ? 'folders' : 'files';
    return 'Odin can’t send $noun over ${max.maxLabel} yet.';
  }
  final sends =
      '${tier.isPaid ? 'Odin Pro' : 'Free'} sends up to ${tier.maxLabel}.';
  if (single || sellable) return sends;
  return '$sends${canBuy ? ' Odin Pro sends up to ${max.maxLabel}.' : ''}'
      ' Remove some files to send the rest.';
}

/// Set once the page starts leaving, so a double tap pops only once.
bool _leaving = false;

void _snack(ScaffoldMessengerState messenger, OColor color, String text) {
  messenger.showSnackBar(
    SnackBar(
      content: Text(
        text,
        style: GoogleFonts.inter(
          color: color.secondary,
          fontSize: 14,
          fontWeight: FontWeight.w500,
        ),
      ),
      backgroundColor: color.cardOnBackground,
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      duration: const Duration(seconds: 4),
    ),
  );
}

/// Back (arrow or system): a running upload keeps going in the background.
void _leaveRunning(
  ScaffoldMessengerState? messenger,
  OColor color, {
  required bool mobile,
}) {
  if (_leaving) return;
  _leaving = true;
  final notifier = locator<OdinNotifier>();
  // Not apiStatus: it still says loading after an earlier upload was left.
  if (!notifier.hasForegroundTransfer) return;
  notifier.leaveUpload();
  if (messenger == null) return;
  if (!mobile) {
    _snack(messenger, color, "Still sending. It's on Odin's home screen.");
  } else if (!notifier.pendingItems.any(notifier.isUploading)) {
    // Home says so itself once the upload has reached the server.
    messenger.showSnackBar(
      const SnackBar(content: Text('Still sending. You can keep using Odin.')),
    );
  }
}

void _leave(BuildContext context) {
  if (_leaving) return;
  _leaveRunning(
    ScaffoldMessenger.maybeOf(context),
    OColor.withContext(context),
    mobile: isMobileLayout(context),
  );
  locator<AppRouter>().pop();
}

/// Cancel is the one destructive action, so it asks first.
Future<void> _confirmCancel(BuildContext context) async {
  if (_leaving) return;
  final bool? sure;
  if (isMobileLayout(context)) {
    sure = await confirmSheet(
      context,
      hero: const Sticker(StickerArt.box, 100, angle: -6),
      heroHeight: 100,
      title: 'Cancel this upload?',
      body: 'You’ll need to send the files again.',
      yes: 'Cancel upload',
      no: 'Keep sending',
    );
  } else {
    sure = await _cancelDialog(context);
  }
  if (sure != true || _leaving) return;
  _leaving = true;
  unawaited(locator<OdinNotifier>().cancelUpload());
  locator<AppRouter>().pop();
}

Future<bool?> _cancelDialog(BuildContext context) {
  final color = OColor.withContext(context);
  return showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      backgroundColor: color.cardOnBackground,
      title: Text(
        'Cancel this upload?',
        style: GoogleFonts.inter(
          color: color.secondary,
          fontWeight: FontWeight.w700,
        ),
      ),
      content: Text(
        "You'll need to send the files again.",
        style: GoogleFonts.inter(color: color.secondaryOnBackground),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('Keep sending'),
        ),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          child: const Text('Cancel upload'),
        ),
      ],
    ),
  );
}

/// Scrolls when the screen is short (landscape), fills it when it is tall.
class _ScrollFill extends StatelessWidget {
  const _ScrollFill({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) => SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: constraints.maxHeight),
          child: IntrinsicHeight(child: child),
        ),
      ),
    );
  }
}

_UploadPageState? _readyPage;

/// The open upload page is handing its files to a nearby iPhone, which a new
/// upload page would end.
bool get isSendingNearby => _readyPage?._nearby ?? false;

/// Adds files shared from another app to the open "Ready to send" list. False
/// when there is none, or its upload already started.
bool addToReadySend(List<File> files) {
  final page = _readyPage;
  if (page == null || page._started || page._nearby) return false;
  unawaited(page._addFiles(files));
  return true;
}

@RoutePage()
class UploadPage extends StatefulWidget {
  const UploadPage({super.key, required this.uploadFiles});

  final List<File> uploadFiles;

  @override
  State<UploadPage> createState() => _UploadPageState();
}

class _UploadPageState extends State<UploadPage> {
  bool _started = false;
  bool _busy = false;
  bool _measuring = true;

  /// Handing the files straight to a phone next to this one, without a link.
  bool _nearby = false;

  /// The link duration picked on this screen. Null: the user's default.
  int? _days;
  String _from = '';
  String _note = '';
  bool _once = false;
  bool _fromEdited = false;
  late List<File> _files = List.of(widget.uploadFiles);
  final _sizes = <String, int>{};
  ScaffoldMessengerState? _messenger;
  late final OdinNotifier _notifier = locator<OdinNotifier>();

  BillingService? get _billing =>
      locator.isRegistered<BillingService>() ? locator<BillingService>() : null;

  SharingTier get _tier => _billing?.tier ?? SharingPolicy.free;

  int get _total => _files.fold(0, (sum, f) => sum + (_sizes[f.path] ?? 0));

  @override
  void initState() {
    super.initState();
    _leaving = false;
    _readyPage = this;
    _notifier.resetUpload(_files);
    unawaited(_measure());
    unawaited(_loadSavedName());
  }

  Future<void> _loadSavedName() async {
    final saved = await _notifier.loadSenderName();
    if (!mounted || _fromEdited || saved == null || saved.isEmpty) return;
    setState(() => _from = saved);
  }

  Future<void> _editDetails(
    BuildContext context,
    OColor color,
    bool mobile,
  ) async {
    void keep(String from, String note) {
      if (!mounted) return;
      setState(() {
        _fromEdited = true;
        _from = from;
        _note = note;
      });
    }

    if (mobile) {
      return showSendExtrasSheet(
        context,
        from: _from,
        note: _note,
        onChanged: keep,
      );
    }
    final res = await showSendExtrasDialog(
      context,
      color: color,
      from: _from,
      note: _note,
    );
    if (res != null) keep(res.from, res.note);
  }

  void _toggleOnce() => setState(() => _once = !_once);

  @override
  void dispose() {
    if (identical(_readyPage, this)) _readyPage = null;
    // Left without sending, or after a failure: the copies in Odin's cache can
    // go, except those a saved upload still needs.
    if (!_started || _notifier.uploadFailure != null) {
      unawaited(_discard(_files));
    }
    super.dispose();
  }

  Future<void> _discard(List<File> files) =>
      _notifier.discardSharedCopies(files).catchError((Object _) {});

  Future<void> _measure() async {
    if (!_measuring) setState(() => _measuring = true);
    final files = _files;
    for (final f in files) {
      if (_sizes.containsKey(f.path)) continue;
      final size = await _sizeOf(f);
      if (!mounted) return;
      if (size != null) _sizes[f.path] = size;
    }
    // The selection changed meanwhile (a file removed or added): measure what
    // is there now. Sizes already known are not read again.
    if (!identical(files, _files)) return _measure();
    setState(() => _measuring = false);
    // Over the free limit: find out early whether this is a subscriber whose
    // plan the store hasn't confirmed yet. Free-sized shares never wait on it.
    final billing = _billing;
    if (_total > _tier.maxBytes &&
        billing != null &&
        billing.isAvailable &&
        !billing.tierConfirmed) {
      unawaited(billing.configure());
    }
    // The free limit may have moved since launch: ask before any paywall.
    if (_total > _tier.maxBytes && !_tier.isPaid) {
      await _notifier.checkMinVersion();
      if (mounted) setState(() {});
    }
  }

  void _remove(File file) {
    setState(() {
      _files = [..._files]..remove(file);
      _sizes.remove(file.path);
    });
    unawaited(_discard([file]));
  }

  Future<void> _add() async {
    final pick = await pickFilesToSend(context);
    if (!mounted || pick == null) return;
    if (pick.errorMessage case final message?) {
      showOdinHomeSnackBar(context, message);
      return;
    }
    await _addFiles(pick.files ?? const []);
  }

  Future<void> _addFiles(List<File> files) async {
    final have = {for (final f in _files) f.path};
    final added = [
      for (final f in files)
        if (have.add(f.path)) f,
    ];
    if (added.isEmpty) return;
    _files = [..._files, ...added];
    _measuring = false; // [_measure] turns it on and rebuilds.
    await _measure();
  }

  Future<void> _pickDays(int days) async {
    if (!_tier.expiryDays.contains(days)) {
      await showPaywall(context, billing: _billing, days: days);
      if (!mounted || !_tier.expiryDays.contains(days)) return;
    }
    setState(() => _days = days);
  }

  Future<void> _send() async {
    if (_busy || _started) return;
    final billing = _billing;
    if (_total > _tier.maxBytes && billing != null) {
      setState(() => _busy = true);
      if (!billing.tierConfirmed) await billing.configure();
      if (!mounted) return;
      setState(() => _busy = false);
      if (_total > _tier.maxBytes) {
        // True also for "Send anyway" when plans can't load: the server
        // decides.
        final ok = await showPaywall(
          context,
          billing: billing,
          neededBytes: _total,
        );
        if (!ok || !mounted) return;
      }
    }
    if (_started) return;
    setState(() => _started = true);
    if (_files.every((f) => _sizes.containsKey(f.path))) {
      knownUploadBytes[_files] = _total;
    }
    await _notifier.upload(
      _files,
      expiryDays: _effectiveDays,
      from: _from,
      note: _note,
      once: _once,
    );
  }

  int get _effectiveDays => SharingPolicy.clampExpiry(
    _days ?? _billing?.defaultExpiryDays ?? 1,
    _tier,
  );

  /// Back to "Ready to send" after a failure, with [files] or the same ones.
  void _backToReady([List<File>? files]) {
    _notifier.resetUpload(files ?? _files);
    if (files != null) {
      final kept = {for (final f in files) f.path};
      final gone = _files.where((f) => !kept.contains(f.path)).toList();
      unawaited(_discard(gone));
    }
    setState(() {
      if (files != null) {
        _files = files;
        _sizes.clear();
      }
      _started = false;
      _measuring = true;
    });
    unawaited(_measure());
  }

  Future<void> _pickAgain() async {
    final pick = await pickFilesToSend(context);
    if (!mounted || pick == null) return;
    if (pick.errorMessage case final message?) {
      showOdinHomeSnackBar(context, message);
      return;
    }
    if (pick.files case final files? when files.isNotEmpty) {
      _backToReady(files);
    }
  }

  void _cancel() {
    if (_leaving) return;
    _leaving = true;
    locator<AppRouter>().pop();
  }

  Widget _ready(BuildContext context, OColor color, bool mobile) {
    if (_nearby) {
      return NearbySend(
        files: _files,
        onBack: () => setState(() => _nearby = false),
        onDone: _cancel,
      );
    }
    final canBuy = (_billing?.isAvailable ?? false) && !_tier.isPaid;
    Widget body(BuildContext context) => mobile
        ? mobileClampedTextScale(
            context,
            child: _MobileReady(
              files: _files,
              sizes: _sizes,
              measuring: _measuring,
              days: _effectiveDays,
              tier: _tier,
              canBuy: canBuy,
              busy: _busy,
              from: _from,
              note: _note,
              once: _once,
              oneDownloadAvailable: _notifier.oneDownloadAvailable || _once,
              onEditDetails: () =>
                  unawaited(_editDetails(context, color, true)),
              onToggleOnce: _toggleOnce,
              onRemove: _remove,
              onAdd: _add,
              onPickDays: _pickDays,
              onSend: _send,
              onNearby: NearbyHost.supported && _total <= core.nearbyMaxBytes
                  ? () => setState(() => _nearby = true)
                  : null,
              onCancel: _cancel,
            ),
          )
        : desktopClampedTextScale(
            context,
            child: _ReadyBody(
              color: color,
              files: _files,
              sizes: _sizes,
              measuring: _measuring,
              days: _effectiveDays,
              tier: _tier,
              canBuy: canBuy,
              busy: _busy,
              from: _from,
              note: _note,
              once: _once,
              oneDownloadAvailable: _notifier.oneDownloadAvailable || _once,
              onEditDetails: () =>
                  unawaited(_editDetails(context, color, false)),
              onToggleOnce: _toggleOnce,
              onRemove: _remove,
              onAdd: _add,
              onPickDays: _pickDays,
              onSend: _send,
              onCancel: _cancel,
            ),
          );

    final billing = _billing;
    return ListenableBuilder(
      listenable: Listenable.merge([
        _notifier,
        if (billing != null) ...[
          billing.currentTier,
          billing.preferredExpiryDays,
        ],
      ]),
      builder: (context, _) => body(context),
    );
  }

  @override
  Widget build(BuildContext context) {
    oApp.currentContext = context;
    final OColor color = OColor.withContext(context);
    final mobile = isMobileLayout(context);
    _messenger = ScaffoldMessenger.maybeOf(context);

    return KeepTransferOnBack(
      child: PopScope(
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop || !_started) return;
          if (_notifier.uploadResult != null) {
            unawaited(RatingPrompt.sendFinished());
          }
          _leaveRunning(_messenger, color, mobile: mobile);
        },
        child: Scaffold(
          backgroundColor: color.background,
          body: Container(
            // The colours reach the bottom under short content too.
            constraints: const BoxConstraints.expand(),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [color.background, color.backgroundContainer],
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
              ),
            ),
            child: () {
              if (!_started) return _ready(context, color, mobile);
              final notifier = Provider.of<OdinNotifier>(context);
              switch (notifier.apiStatus) {
                case ApiStatus.init:
                case ApiStatus.loading:
                  return mobile ? const _MobileSending() : const _Body();
                case ApiStatus.failed:
                  return mobile
                      ? _MobileNotSent(
                          onPickAgain: _pickAgain,
                          onEdit: _backToReady,
                        )
                      : _FailedBody(onEdit: _backToReady);
                case ApiStatus.success:
                  if (notifier.uploadResult == null) {
                    return mobile ? const _MobileSending() : const _Body();
                  }
                  return mobile ? const _MobileSent() : const _SuccessBody();
                default:
                  return mobile ? const _MobileSending() : const _Body();
              }
            }(),
          ),
        ),
      ),
    );
  }
}

// ── Desktop bodies ───────────────────────────────────────────────────────────

class _Body extends StatelessWidget {
  const _Body();

  @override
  Widget build(BuildContext context) {
    final OColor color = OColor.withContext(context);
    return Center(child: MainContainer(color: color));
  }
}

class _FailedBody extends StatelessWidget {
  const _FailedBody({this.onEdit});

  final VoidCallback? onEdit;

  @override
  Widget build(BuildContext context) {
    final OColor color = OColor.withContext(context);
    return Center(
      child: FailedBody(color: color, onEdit: onEdit),
    );
  }
}

class _SuccessBody extends StatelessWidget {
  const _SuccessBody();

  @override
  Widget build(BuildContext context) {
    final OColor color = OColor.withContext(context);
    return Center(child: SuccessBody(color: color));
  }
}
