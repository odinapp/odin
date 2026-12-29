import 'dart:async';
import 'dart:io';

import 'package:dart_tui/dart_tui.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:odin_core/odin_core.dart';
import 'package:path/path.dart' as p;

import 'cli_storage.dart';

final _terminalControls = RegExp(
  r'[\x00-\x1f\x7f-\x9f\u061C\u200E\u200F\u2028\u2029\u202A-\u202E\u2066-\u2069]',
);

/// Replaces control and bidi-override characters in untrusted text (server
/// errors, manifest names, zip entry names) so they can't drive the terminal.
String safeText(String s) => s.replaceAll(_terminalControls, '\uFFFD');

/// Short plain text for a failure. Falls back to the server's own message.
String failureMessage(OdinFailure f) => switch (f.reason) {
  OdinFailureReason.notFound => "That link doesn't exist or has expired.",
  OdinFailureReason.linkUsed =>
    'That link was for one download, and it has been used.',
  OdinFailureReason.linkInUse =>
    'Someone is already downloading these files, and the link works for one '
        'download. If they stop, try again in 2 minutes.',
  OdinFailureReason.wrongCode =>
    "Those words don't open this file. Check them and try again.",
  OdinFailureReason.tooLarge =>
    "That's over the size limit for your plan. A Pro plan raises it.",
  OdinFailureReason.updateRequired =>
    'This version of Odin is too old. Update it and try again.',
  OdinFailureReason.dailyLimit =>
    "This network has reached today's free limit. Try again tomorrow.",
  OdinFailureReason.rateLimited =>
    'Too many tries. Wait a minute and try again.',
  OdinFailureReason.billingUnavailable =>
    "Couldn't check your plan. Try again in a moment.",
  OdinFailureReason.sourceChanged =>
    'A file changed while it was sending. Send it again.',
  OdinFailureReason.corrupted =>
    "The file didn't arrive intact. Try again, or ask for a new link.",
  OdinFailureReason.cancelled => 'Stopped.',
  // odin_core has no network reason yet: no status code means no reply.
  OdinFailureReason.unknown when f.statusCode == null =>
    "Couldn't reach Odin (${safeText('$f')}). Check your connection and try again.",
  _ => safeText('$f'),
};

/// Exit codes: 2 network, 3 not found or expired, 4 too large, 130 stopped.
/// Anything else is [fallback].
int failureExitCode(OdinFailure f, {int fallback = 1}) => switch (f.reason) {
  OdinFailureReason.cancelled => 130,
  OdinFailureReason.notFound || OdinFailureReason.linkUsed => 3,
  OdinFailureReason.tooLarge => 4,
  OdinFailureReason.unknown when f.statusCode == null => 2,
  _ => fallback,
};

/// True when a download that failed this way can pick up from its `.odin-part`.
bool failureIsResumable(OdinFailure f) =>
    failureExitCode(f) == 130 || failureExitCode(f) == 2;

/// "in 23 h (2026-12-18 14:30)", in local time.
String formatExpiry(DateTime at, {DateTime? now}) {
  final d = at.difference(now ?? DateTime.now());
  final span = d.inMinutes < 60
      ? '${d.inMinutes.clamp(0, 59)} min'
      : d.inHours < 48
      ? '${d.inHours} h'
      : '${d.inDays} days';
  String two(int n) => n.toString().padLeft(2, '0');
  final t = at.toLocal();
  return 'in $span (${t.year}-${two(t.month)}-${two(t.day)} '
      '${two(t.hour)}:${two(t.minute)})';
}

/// How long a link can last, in days. The server decides which your plan allows.
const expiryChoices = <int>[1, 7, 30];

String _daysText(int days) => days == 1 ? '1 day' : '$days days';

/// The first line of pasted text: a link or a typed code.
String _normalizeClipboardToToken(String raw) =>
    safeText(raw.split(RegExp(r'[\r\n]+')).first.trim());

String _pendingTimeLeft(PendingUpload u) {
  final d = u.expiresAt.difference(DateTime.now());
  if (d.isNegative) return 'expired';
  final h = d.inHours;
  final m = d.inMinutes.remainder(60);
  if (h > 0) return '${h}h ${m}m left';
  if (m > 0) return '${m}m left';
  return 'soon';
}

String _fileSummaryFromPaths(List<String> paths) {
  if (paths.isEmpty) return '';
  final parts = paths.map((x) => p.basename(x)).join(', ');
  const maxLen = 56;
  if (parts.length <= maxLen) return parts;
  return '${parts.substring(0, maxLen - 3)}...';
}

String _pendingLineLabel(PendingUpload u) {
  final summary = safeText(u.fileSummary ?? '');
  final short = summary.length > 40
      ? '${summary.substring(0, 37)}...'
      : summary;
  final time = _pendingTimeLeft(u);
  final code = u.code?.typed ?? '${safeText(u.id)} (unfinished)';
  if (short.isEmpty) return '$code  ($time)';
  return '$code  ($time)  $short';
}

/// Determinate bar matching [ProgressModel] glyphs, with a gradient on the filled segment.
String _gradientProgressView({
  required double fraction,
  required int width,
  required String label,
  required bool plainUi,
}) {
  final f = fraction.clamp(0.0, 1.0);
  final filled = (f * width).round().clamp(0, width);
  final empty = width - filled;
  final pct = (f * 100).round();
  const emptyStyle = Style(foregroundRgb: RgbColor(88, 91, 112));
  const labelStyle = Style(foregroundRgb: RgbColor(166, 173, 200));
  const pctStyle = Style(foregroundRgb: RgbColor(205, 214, 244), isBold: true);
  final filledStr = '█' * filled;
  final filledRendered = plainUi || filled == 0
      ? const Style(foregroundRgb: RgbColor(203, 166, 247)).render(filledStr)
      : gradientText(filledStr, const <RgbColor>[
          RgbColor(203, 166, 247),
          RgbColor(137, 180, 250),
          RgbColor(166, 227, 161),
        ]);
  final bar = '$filledRendered${emptyStyle.render('░' * empty)}';
  final labelPart = label.isEmpty ? '' : '${labelStyle.render(label)} ';
  return '$labelPart$bar ${pctStyle.render('$pct%')}';
}

enum TuiScreen {
  menu,
  uploadPick,
  uploadConfirm,
  uploadRunning,
  uploadDone,
  pendingPick,
  downloadToken,
  downloadPickDir,
  downloadRunning,
  downloadDone,
  error,
}

final class _UploadProgressMsg extends Msg {
  _UploadProgressMsg(this.opId, this.sent, this.total);
  final int opId;
  final int sent;
  final int total;
}

final class _UploadCompletedMsg extends Msg {
  _UploadCompletedMsg(this.opId, this.result);
  final int opId;
  final Result<UploadResult, OdinFailure> result;
}

final class _MetadataCompletedMsg extends Msg {
  _MetadataCompletedMsg(this.opId, this.result);
  final int opId;
  final Result<FileInfo, OdinFailure> result;
}

final class _DownloadProgressMsg extends Msg {
  _DownloadProgressMsg(this.opId, this.received, this.total);
  final int opId;
  final int received;
  final int total;
}

final class _DownloadCompletedMsg extends Msg {
  _DownloadCompletedMsg(this.opId, this.result);
  final int opId;
  final Result<DownloadResult, OdinFailure> result;
}

final class _PendingUploadsUpdatedMsg extends Msg {
  _PendingUploadsUpdatedMsg(this.items);
  final List<PendingUpload> items;
}

final class _PendingDeleteResultMsg extends Msg {
  _PendingDeleteResultMsg({required this.id, required this.ok, this.message});
  final String id;
  final bool ok;
  final String? message;
}

final class _TuiKeys implements KeyMap {
  const _TuiKeys();

  static const up = KeyBinding(
    keys: <String>['up', 'k'],
    help: (key: '↑/k', description: 'move up'),
  );
  static const down = KeyBinding(
    keys: <String>['down', 'j'],
    help: (key: '↓/j', description: 'move down'),
  );
  static const done = KeyBinding(
    keys: <String>['d'],
    help: (key: 'd', description: 'continue'),
  );
  static const selectDir = KeyBinding(
    keys: <String>['s'],
    help: (key: 's', description: 'select directory'),
  );
  static const back = KeyBinding(
    keys: <String>['esc'],
    help: (key: 'esc', description: 'back/cancel'),
  );
  static const helpKey = KeyBinding(
    keys: <String>['?'],
    help: (key: '?', description: 'toggle help'),
  );
  static const quit = KeyBinding(
    keys: <String>['q', 'ctrl+c'],
    help: (key: 'q', description: 'quit'),
  );
  static const copyToken = KeyBinding(
    keys: <String>['c'],
    help: (
      key: 'c',
      description:
          'copy link (after upload / pending list) · clear pick (upload)',
    ),
  );
  static const pasteToken = KeyBinding(
    keys: <String>['right'],
    help: (key: '→', description: 'paste clipboard at end of the code field'),
  );
  static const pendingDelete = KeyBinding(
    keys: <String>['d'],
    help: (key: 'd', description: 'delete on server (pending list)'),
  );

  @override
  List<KeyBinding> get bindings => <KeyBinding>[
    up,
    down,
    done,
    selectDir,
    copyToken,
    pasteToken,
    pendingDelete,
    back,
    helpKey,
    quit,
  ];
}

final class OdinTuiModel extends TeaModel implements OutcomeModel<int> {
  OdinTuiModel({
    required this.repo,
    required this.linkBase,
    required this.send,
    required this.screen,
    required this.menu,
    required this.help,
    this.showHelp = false,
    this.filePicker,
    this.tokenInput,
    this.metadataTable,
    this.metadataError,
    this.selectedInputs = const <String>[],
    this.downloadToken = '',
    this.lastCode,
    this.lastExpiresAt,
    this.expiryDays = 1,
    this.tokenError,
    this.lastPath,
    this.keptArchive = false,
    this.errorMessage,
    this.uploadFraction = 0,
    this.downloadFraction = 0,
    SpinnerModel? spinner,
    this.cancelToken,
    CancelToken? shutdownToken,
    this.opId = 0,
    this.deletingIds = const <String>{},
    this.outcome,
    this.plainUi = false,
    this.statusBanner,
    required this.storage,
    this.pendingUploads = const <PendingUpload>[],
    this.pendingList,
    this.pendingNotice,
  }) : spinner = spinner ?? SpinnerModel(suffix: ' Working...'),
       shutdownToken = shutdownToken ?? CancelToken();

  /// Main menu rows: Upload, Download, optional Pending uploads (N), Quit.
  static SelectListModel mainMenuFor({
    required List<PendingUpload> pendingUploads,
    int cursor = 0,
  }) {
    final items = <String>['Upload', 'Download'];
    if (pendingUploads.isNotEmpty) {
      items.add('Pending uploads (${pendingUploads.length})');
    }
    items.add('Quit');
    final c = cursor.clamp(0, items.length - 1);
    return SelectListModel(title: '', items: items, cursor: c);
  }

  factory OdinTuiModel.initial({
    required OdinRepository repo,
    required Uri linkBase,
    required void Function(Msg) send,
    required OdinStorage storage,
    List<PendingUpload> pendingUploads = const <PendingUpload>[],
    bool plainUi = false,
  }) {
    return OdinTuiModel(
      repo: repo,
      linkBase: linkBase,
      send: send,
      storage: storage,
      pendingUploads: pendingUploads,
      plainUi: plainUi,
      screen: TuiScreen.menu,
      menu: mainMenuFor(pendingUploads: pendingUploads),
      help: HelpModel.fromKeyMap(const _TuiKeys()),
    );
  }

  final OdinRepository repo;

  /// Share links are `<linkBase>/d/<id>#<secret>`.
  final Uri linkBase;
  final void Function(Msg) send;
  final TuiScreen screen;
  final SelectListModel menu;
  final HelpModel help;
  final bool showHelp;
  final FilePickerModel? filePicker;
  final TextInputModel? tokenInput;
  final TableModel? metadataTable;
  final String? metadataError;
  final List<String> selectedInputs;
  final String downloadToken;
  final ShareCode? lastCode;
  final DateTime? lastExpiresAt;

  /// Days the next upload's link lasts (`e` on the confirm screen).
  final int expiryDays;

  /// Shown under the code field; the typed text stays.
  final String? tokenError;
  final String? lastPath;

  /// The last download could not be unpacked, so the .zip was saved instead.
  final bool keptArchive;
  final String? errorMessage;
  final double uploadFraction;
  final double downloadFraction;
  final SpinnerModel spinner;
  final CancelToken? cancelToken;
  final CancelToken shutdownToken;
  final int opId;
  final Set<String> deletingIds;

  /// When true (e.g. `NO_COLOR`), skip RGB gradients in the view.
  final bool plainUi;

  /// Short-lived hint (e.g. after copying token to clipboard).
  final String? statusBanner;

  final OdinStorage storage;

  /// Non-expired uploads persisted for this CLI (`~/.odin/pending_uploads.json`).
  final List<PendingUpload> pendingUploads;

  /// Set on [pendingPick] only; labels from [_pendingLineLabel].
  final SelectListModel? pendingList;

  /// Status line on the pending screen (copy/delete feedback).
  final String? pendingNotice;

  @override
  final int? outcome;

  OdinTuiModel copyWith({
    TuiScreen? screen,
    SelectListModel? menu,
    HelpModel? help,
    bool? showHelp,
    FilePickerModel? filePicker,
    TextInputModel? tokenInput,
    TableModel? metadataTable,
    String? metadataError,
    List<String>? selectedInputs,
    String? downloadToken,
    ShareCode? lastCode,
    DateTime? lastExpiresAt,
    int? expiryDays,
    String? tokenError,
    bool clearTokenError = false,
    String? lastPath,
    bool? keptArchive,
    String? errorMessage,
    double? uploadFraction,
    double? downloadFraction,
    SpinnerModel? spinner,
    CancelToken? cancelToken,
    int? opId,
    Set<String>? deletingIds,
    int? outcome,
    bool? plainUi,
    String? statusBanner,
    bool clearFilePicker = false,
    bool clearTokenInput = false,
    bool clearMetadata = false,
    bool clearError = false,
    bool clearStatusBanner = false,
    List<PendingUpload>? pendingUploads,
    SelectListModel? pendingList,
    String? pendingNotice,
    bool clearPendingList = false,
    bool clearPendingNotice = false,
  }) {
    return OdinTuiModel(
      repo: repo,
      linkBase: linkBase,
      send: send,
      screen: screen ?? this.screen,
      menu: menu ?? this.menu,
      help: help ?? this.help,
      showHelp: showHelp ?? this.showHelp,
      filePicker: clearFilePicker ? null : (filePicker ?? this.filePicker),
      tokenInput: clearTokenInput ? null : (tokenInput ?? this.tokenInput),
      metadataTable:
          metadataTable ?? (clearMetadata ? null : this.metadataTable),
      metadataError:
          metadataError ?? (clearMetadata ? null : this.metadataError),
      selectedInputs: selectedInputs ?? this.selectedInputs,
      downloadToken: downloadToken ?? this.downloadToken,
      lastCode: lastCode ?? this.lastCode,
      lastExpiresAt: lastExpiresAt ?? this.lastExpiresAt,
      expiryDays: expiryDays ?? this.expiryDays,
      tokenError: clearTokenError ? null : (tokenError ?? this.tokenError),
      lastPath: lastPath ?? this.lastPath,
      keptArchive: keptArchive ?? this.keptArchive,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      uploadFraction: uploadFraction ?? this.uploadFraction,
      downloadFraction: downloadFraction ?? this.downloadFraction,
      spinner: spinner ?? this.spinner,
      cancelToken: cancelToken ?? this.cancelToken,
      shutdownToken: shutdownToken,
      opId: opId ?? this.opId,
      deletingIds: deletingIds ?? this.deletingIds,
      outcome: outcome ?? this.outcome,
      plainUi: plainUi ?? this.plainUi,
      statusBanner: clearStatusBanner
          ? null
          : (statusBanner ?? this.statusBanner),
      pendingUploads: pendingUploads ?? this.pendingUploads,
      pendingList: clearPendingList ? null : (pendingList ?? this.pendingList),
      pendingNotice: clearPendingNotice
          ? null
          : (pendingNotice ?? this.pendingNotice),
      storage: storage,
    );
  }

  @override
  Cmd? init() => null;

  (Model, Cmd?) _quitTui() {
    cancelToken?.cancel('Cancelled by user');
    if (!shutdownToken.isCancelled) {
      shutdownToken.cancel('Quit');
    }
    return (copyWith(outcome: 0), () => quit());
  }

  @override
  (Model, Cmd?) update(Msg msg) {
    if (msg is KeyMsg) {
      if (msg.key == 'ctrl+c' ||
          (msg.key == 'q' && screen != TuiScreen.downloadToken)) {
        return _quitTui();
      }
      if (msg.key == '?' && screen != TuiScreen.downloadToken) {
        return (copyWith(showHelp: !showHelp), null);
      }
    }

    if (msg is TickMsg) {
      final (nextSpinner, _) = spinner.update(msg);
      return (copyWith(spinner: nextSpinner as SpinnerModel), null);
    }

    if (msg is _PendingUploadsUpdatedMsg) {
      final next = msg.items;
      if (screen == TuiScreen.pendingPick) {
        if (next.isEmpty) {
          return (
            copyWith(
              pendingUploads: next,
              screen: TuiScreen.menu,
              clearPendingList: true,
              clearPendingNotice: true,
              menu: OdinTuiModel.mainMenuFor(
                pendingUploads: next,
                cursor: menu.cursor,
              ),
            ),
            null,
          );
        }
        final pl = pendingList!;
        var nc = pl.cursor;
        if (nc >= next.length) {
          nc = next.length - 1;
        }
        return (
          copyWith(
            pendingUploads: next,
            pendingList: SelectListModel(
              title: '',
              items: next.map(_pendingLineLabel).toList(),
              cursor: nc,
            ),
          ),
          null,
        );
      }
      if (screen == TuiScreen.menu) {
        return (
          copyWith(
            pendingUploads: next,
            menu: OdinTuiModel.mainMenuFor(
              pendingUploads: next,
              cursor: menu.cursor,
            ),
          ),
          null,
        );
      }
      return (copyWith(pendingUploads: next), null);
    }

    if (msg is _PendingDeleteResultMsg) {
      final nextDeleting = deletingIds.where((id) => id != msg.id).toSet();
      if (screen != TuiScreen.pendingPick) {
        return (copyWith(deletingIds: nextDeleting), null);
      }
      return copyWith(deletingIds: nextDeleting)._updatePendingPick(msg);
    }

    switch (screen) {
      case TuiScreen.menu:
        if (msg is KeyMsg && statusBanner != null) {
          return copyWith(clearStatusBanner: true)._updateMenu(msg);
        }
        return _updateMenu(msg);
      case TuiScreen.uploadPick:
        return _updateUploadPick(msg);
      case TuiScreen.uploadConfirm:
        return _updateUploadConfirm(msg);
      case TuiScreen.uploadRunning:
        return _updateUploadRunning(msg);
      case TuiScreen.uploadDone:
        return _updateUploadDone(msg);
      case TuiScreen.pendingPick:
        return _updatePendingPick(msg);
      case TuiScreen.downloadToken:
        return _updateDownloadToken(msg);
      case TuiScreen.downloadPickDir:
        return _updateDownloadPickDir(msg);
      case TuiScreen.downloadRunning:
        return _updateDownloadRunning(msg);
      case TuiScreen.downloadDone:
        return _updateDownloadDone(msg);
      case TuiScreen.error:
        return _updateError(msg);
    }
  }

  OdinTuiModel _withMainMenu() => copyWith(
    screen: TuiScreen.menu,
    clearPendingList: true,
    clearPendingNotice: true,
    menu: OdinTuiModel.mainMenuFor(
      pendingUploads: pendingUploads,
      cursor: menu.cursor,
    ),
  );

  (Model, Cmd?) _updateMenu(Msg msg) {
    if (msg is KeyMsg && msg.key == 'enter') {
      final quitIdx = menu.items.length - 1;
      if (menu.cursor == quitIdx) {
        return _quitTui();
      }
      if (menu.cursor == 0) {
        final picker = FilePickerModel(
          currentDir: Directory.current.path,
          allowedExtensions: const <String>[],
          height: 12,
        );
        return (
          copyWith(
            screen: TuiScreen.uploadPick,
            filePicker: picker,
            selectedInputs: const <String>[],
          ),
          picker.init(),
        );
      }
      if (menu.cursor == 1) {
        return (
          copyWith(
            screen: TuiScreen.downloadToken,
            tokenInput: TextInputModel(
              label: 'Link or words:',
              placeholder: 'Paste a link or type the 5 words, then press Enter',
              value: '',
              cursorPos: 0,
            ),
            clearMetadata: true,
            clearError: true,
            clearTokenError: true,
          ),
          null,
        );
      }
      if (pendingUploads.isNotEmpty && menu.cursor == 2) {
        return (
          copyWith(
            screen: TuiScreen.pendingPick,
            pendingList: SelectListModel(
              title: '',
              items: pendingUploads.map(_pendingLineLabel).toList(),
            ),
            clearPendingNotice: true,
          ),
          null,
        );
      }
      return _quitTui();
    }

    final (nextMenu, cmd) = menu.update(msg);
    return (copyWith(menu: nextMenu as SelectListModel), cmd);
  }

  (Model, Cmd?) _updatePendingPick(Msg msg) {
    final pl = pendingList;
    if (pl == null || pendingUploads.isEmpty) {
      return (
        copyWith(
          screen: TuiScreen.menu,
          clearPendingList: true,
          clearPendingNotice: true,
          menu: OdinTuiModel.mainMenuFor(
            pendingUploads: pendingUploads,
            cursor: menu.cursor,
          ),
        ),
        null,
      );
    }

    if (msg is _PendingDeleteResultMsg) {
      if (!msg.ok) {
        return (copyWith(pendingNotice: msg.message ?? 'Delete failed'), null);
      }
      return (copyWith(pendingNotice: 'Deleted on server.'), null);
    }

    if (msg is KeyMsg && msg.key == 'esc') {
      return (
        copyWith(
          screen: TuiScreen.menu,
          clearPendingList: true,
          clearPendingNotice: true,
          menu: OdinTuiModel.mainMenuFor(
            pendingUploads: pendingUploads,
            cursor: menu.cursor,
          ),
        ),
        null,
      );
    }

    if (msg is KeyMsg && msg.key == 'c') {
      final i = pl.cursor.clamp(0, pendingUploads.length - 1);
      final code = pendingUploads[i].code;
      if (code == null) {
        return (copyWith(pendingNotice: 'This upload did not finish.'), null);
      }
      return (
        copyWith(pendingNotice: 'Copied link for ${code.typed}'),
        setClipboard(code.link(linkBase).toString()),
      );
    }

    if (msg is KeyMsg && msg.key == 'd') {
      final i = pl.cursor.clamp(0, pendingUploads.length - 1);
      final upload = pendingUploads[i];
      if (deletingIds.contains(upload.id)) {
        return (this, null);
      }
      _deletePendingOnServer(upload);
      return (
        copyWith(
          deletingIds: <String>{...deletingIds, upload.id},
          pendingNotice: 'Deleting ${upload.id}...',
        ),
        null,
      );
    }

    final (nextList, cmd) = pl.update(msg);
    return (copyWith(pendingList: nextList as SelectListModel), cmd);
  }

  void _deletePendingOnServer(PendingUpload upload) {
    Future<void>(() async {
      try {
        final ownerSecret = upload.ownerSecret;
        if (ownerSecret == null) {
          send(
            _PendingDeleteResultMsg(
              id: upload.id,
              ok: false,
              message: 'This upload never reached the server.',
            ),
          );
          return;
        }
        final result = await repo.delete(
          upload.id,
          ownerSecret,
          createdAt: upload.createdAt,
          cancelToken: shutdownToken,
        );
        if (result case Failure(:final value)) {
          send(
            _PendingDeleteResultMsg(
              id: upload.id,
              ok: false,
              message: '$value',
            ),
          );
          return;
        }
        try {
          await storage.init();
          final list = (await storage.loadPendingUploads())
              .where((u) => u.id != upload.id)
              .toList();
          await storage.savePendingUploads(list);
          send(
            _PendingUploadsUpdatedMsg(
              list.where((u) => u.expiresAt.isAfter(DateTime.now())).toList(),
            ),
          );
        } on Object {
          // Deleted on the server; the local list is only a convenience.
        }
        send(_PendingDeleteResultMsg(id: upload.id, ok: true));
      } on Object catch (e) {
        send(_PendingDeleteResultMsg(id: upload.id, ok: false, message: '$e'));
      }
    });
  }

  (Model, Cmd?) _updateUploadPick(Msg msg) {
    final picker = filePicker;
    if (picker == null) {
      return (
        _withMainMenu().copyWith(errorMessage: 'File picker unavailable.'),
        null,
      );
    }

    if (msg is KeyMsg) {
      if (msg.key == 'esc') return (_withMainMenu(), null);
      if (msg.key == 'd' && selectedInputs.isNotEmpty) {
        return (copyWith(screen: TuiScreen.uploadConfirm), null);
      }
      if (msg.key == 's') {
        final currentDir = picker.currentDir;
        if (!selectedInputs.contains(currentDir)) {
          return (
            copyWith(selectedInputs: <String>[...selectedInputs, currentDir]),
            null,
          );
        }
      }
      if (msg.key == 'c') {
        return (copyWith(selectedInputs: const <String>[]), null);
      }
    }

    final (nextPickerModel, cmd) = picker.update(msg);
    final nextPicker = nextPickerModel as FilePickerModel;
    final selected = nextPicker.selected;
    if (selected != null && !selectedInputs.contains(selected)) {
      final resetPicker = FilePickerModel(
        currentDir: nextPicker.currentDir,
        entries: nextPicker.entries,
        cursor: nextPicker.cursor,
        scrollOffset: nextPicker.scrollOffset,
        height: nextPicker.height,
        showHidden: nextPicker.showHidden,
        allowedExtensions: nextPicker.allowedExtensions,
        loading: nextPicker.loading,
      );
      return (
        copyWith(
          filePicker: resetPicker,
          selectedInputs: <String>[...selectedInputs, selected],
        ),
        cmd,
      );
    }

    return (copyWith(filePicker: nextPicker), cmd);
  }

  (Model, Cmd?) _updateUploadConfirm(Msg msg) {
    if (msg is! KeyMsg) return (this, null);
    if (msg.key == 'esc') return (copyWith(screen: TuiScreen.uploadPick), null);
    if (msg.key == 'e') {
      final next =
          expiryChoices[(expiryChoices.indexOf(expiryDays) + 1) %
              expiryChoices.length];
      return (copyWith(expiryDays: next), null);
    }
    if (msg.key == 'enter') {
      final nextOpId = opId + 1;
      final token = CancelToken();
      _startUpload(token, nextOpId);
      return (
        copyWith(
          screen: TuiScreen.uploadRunning,
          uploadFraction: 0,
          cancelToken: token,
          opId: nextOpId,
          spinner: SpinnerModel(suffix: ' Uploading...'),
        ),
        null,
      );
    }
    return (this, null);
  }

  (Model, Cmd?) _updateUploadRunning(Msg msg) {
    if (msg is KeyMsg && msg.key == 'esc') {
      cancelToken?.cancel('Cancelled by user');
      return (
        _withMainMenu().copyWith(
          clearError: true,
          cancelToken: CancelToken(),
          opId: opId + 1,
        ),
        null,
      );
    }

    if (msg case _UploadProgressMsg(
      opId: final msgOpId,
      :final sent,
      :final total,
    )) {
      if (msgOpId != opId) return (this, null);
      if (total <= 0) return (this, null);
      final fraction = (sent / total).clamp(0, 1).toDouble();
      return (copyWith(uploadFraction: fraction), null);
    }

    if (msg case _UploadCompletedMsg(opId: final msgOpId, :final result)) {
      if (msgOpId != opId) return (this, null);
      return result.resolve(
        (success) {
          _persistPendingUpload(success);
          return (
            copyWith(
              screen: TuiScreen.uploadDone,
              lastCode: success.code,
              lastExpiresAt: success.expiresAt,
              clearError: true,
              cancelToken: CancelToken(),
            ),
            null,
          );
        },
        (failure) {
          return (
            copyWith(
              screen: TuiScreen.error,
              errorMessage: 'Upload failed: ${failureMessage(failure)}',
              cancelToken: CancelToken(),
            ),
            null,
          );
        },
      );
    }

    return (this, null);
  }

  (Model, Cmd?) _updateUploadDone(Msg msg) {
    if (msg is! KeyMsg) return (this, null);
    if (msg.key == 'c' && lastCode != null) {
      return (
        copyWith(statusBanner: 'Link copied to clipboard.'),
        setClipboard(lastCode!.link(linkBase).toString()),
      );
    }
    if (msg.key == 'enter' || msg.key == 'esc') {
      return (_withMainMenu().copyWith(clearStatusBanner: true), null);
    }
    if (statusBanner != null) {
      return (copyWith(clearStatusBanner: true), null);
    }
    return (this, null);
  }

  (Model, Cmd?) _updateDownloadToken(Msg msg) {
    final input = tokenInput;
    if (input == null) return (_withMainMenu(), null);

    if (msg is ClipboardMsg) {
      final fragment = _normalizeClipboardToToken(msg.content);
      if (fragment.isEmpty) return (this, null);
      final merged = _mergeIntoTextInput(input, fragment);
      return (copyWith(tokenInput: merged), null);
    }

    if (msg is KeyMsg && msg.key == 'esc') {
      return (_withMainMenu(), null);
    }
    if (msg is KeyMsg &&
        msg.key == 'right' &&
        input.cursorPos >= input.value.length) {
      return (this, () => readClipboard());
    }
    if (msg is KeyMsg && msg.key == 'enter') {
      final token = input.value.trim();
      try {
        ShareCode.check(token);
      } on FormatException catch (e) {
        return (copyWith(tokenError: e.message), null);
      }
      final picker = FilePickerModel(
        currentDir: Directory.current.path,
        allowedExtensions: const <String>[],
        height: 10,
      );
      final nextOpId = opId + 1;
      _startFetchMetadata(token, nextOpId);
      return (
        copyWith(
          screen: TuiScreen.downloadPickDir,
          downloadToken: token,
          filePicker: picker,
          opId: nextOpId,
          clearMetadata: true,
          clearTokenError: true,
        ),
        picker.init(),
      );
    }

    final (updatedInput, cmd) = input.update(msg);
    return (
      copyWith(
        tokenInput: updatedInput as TextInputModel,
        clearTokenError: true,
      ),
      cmd,
    );
  }

  (Model, Cmd?) _updateDownloadPickDir(Msg msg) {
    final picker = filePicker;
    if (picker == null) return (_withMainMenu(), null);

    if (msg case _MetadataCompletedMsg(opId: final msgOpId, :final result)) {
      if (msgOpId != opId) return (this, null);
      return result.resolve(
        (success) {
          final rows = <List<String>>[
            for (final file in success.files)
              <String>[
                safeText(p.basename(file.path)),
                safeText(file.path),
                formatBytes(file.size),
              ],
          ];
          final table = TableModel(
            columns: const <TableColumn>[
              TableColumn(title: 'Name', width: 24),
              TableColumn(title: 'Path', width: 36),
              TableColumn(title: 'Size', width: 12),
            ],
            rows: rows,
            height: 6,
          );
          return (copyWith(metadataTable: table, clearMetadata: true), null);
        },
        (failure) {
          return (
            copyWith(metadataError: '$failure', clearMetadata: true),
            null,
          );
        },
      );
    }

    if (msg is KeyMsg) {
      if (msg.key == 'esc') {
        return (_withMainMenu().copyWith(opId: opId + 1), null);
      }
      if (msg.key == 's') return _beginDownloadFromDir(picker.currentDir);
    }

    final (nextPickerModel, cmd) = picker.update(msg);
    var nextPicker = nextPickerModel as FilePickerModel;

    if (nextPicker.selected != null) {
      if (msg is KeyMsg && msg.key == 'enter') {
        final selected = nextPicker.selected!;
        final dir = FileSystemEntity.isDirectorySync(selected)
            ? selected
            : p.dirname(selected);
        return _beginDownloadFromDir(dir);
      }
      nextPicker = FilePickerModel(
        currentDir: nextPicker.currentDir,
        entries: nextPicker.entries,
        cursor: nextPicker.cursor,
        scrollOffset: nextPicker.scrollOffset,
        height: nextPicker.height,
        showHidden: nextPicker.showHidden,
        allowedExtensions: nextPicker.allowedExtensions,
        loading: nextPicker.loading,
      );
    }

    TableModel? nextTable = metadataTable;
    Cmd? nextCmd = cmd;
    if (msg is KeyMsg && metadataTable != null) {
      final (updatedTableModel, tableCmd) = metadataTable!.update(msg);
      nextTable = updatedTableModel as TableModel;
      nextCmd = batch(<Cmd?>[cmd, tableCmd]);
    }

    return (
      copyWith(filePicker: nextPicker, metadataTable: nextTable),
      nextCmd,
    );
  }

  (Model, Cmd?) _beginDownloadFromDir(String dir) {
    final nextOpId = opId + 1;
    final token = CancelToken();
    _startDownload(dir, token, nextOpId);
    return (
      copyWith(
        screen: TuiScreen.downloadRunning,
        downloadFraction: 0,
        cancelToken: token,
        opId: nextOpId,
        spinner: SpinnerModel(suffix: ' Downloading...'),
      ),
      null,
    );
  }

  (Model, Cmd?) _updateDownloadRunning(Msg msg) {
    if (msg is KeyMsg && msg.key == 'esc') {
      cancelToken?.cancel('Cancelled by user');
      return (
        _withMainMenu().copyWith(
          cancelToken: CancelToken(),
          opId: opId + 1,
          statusBanner:
              'Download stopped. Pick the same link and folder to resume.',
        ),
        null,
      );
    }
    if (msg case _DownloadProgressMsg(
      opId: final msgOpId,
      :final received,
      :final total,
    )) {
      if (msgOpId != opId) return (this, null);
      if (total <= 0) return (this, null);
      final fraction = (received / total).clamp(0, 1).toDouble();
      return (copyWith(downloadFraction: fraction), null);
    }
    if (msg case _DownloadCompletedMsg(opId: final msgOpId, :final result)) {
      if (msgOpId != opId) return (this, null);
      return result.resolve(
        (success) {
          return (
            copyWith(
              screen: TuiScreen.downloadDone,
              lastPath: success.path,
              keptArchive: success.extractionFailed,
              clearError: true,
              cancelToken: CancelToken(),
            ),
            null,
          );
        },
        (failure) {
          return (
            copyWith(
              screen: TuiScreen.error,
              errorMessage: 'Download failed: ${failureMessage(failure)}',
              cancelToken: CancelToken(),
            ),
            null,
          );
        },
      );
    }
    return (this, null);
  }

  (Model, Cmd?) _updateDownloadDone(Msg msg) {
    if (msg is! KeyMsg) return (this, null);
    if (msg.key == 'enter' || msg.key == 'esc') {
      return (_withMainMenu(), null);
    }
    return (this, null);
  }

  (Model, Cmd?) _updateError(Msg msg) {
    if (msg is! KeyMsg) return (this, null);
    if (msg.key == 'enter' || msg.key == 'esc') {
      return (_withMainMenu().copyWith(clearError: true), null);
    }
    return (this, null);
  }

  void _persistPendingUpload(UploadResult success) {
    final summary = _fileSummaryFromPaths(selectedInputs);
    Future<void>(() async {
      try {
        final fresh = await recordPendingUpload(
          storage,
          success,
          summary.isEmpty ? null : summary,
        );
        send(_PendingUploadsUpdatedMsg(fresh));
      } on Object {
        // Ignore persistence failures (read-only home, etc.).
      }
    });
  }

  void _startUpload(CancelToken token, int opId) {
    Future<void>(() async {
      final job = await repo.prepareUpload(
        selectedInputs,
        expiryDays: expiryDays,
      );
      final Result<UploadResult, OdinFailure> result;
      switch (job) {
        case Failure(:final value):
          result = Failure<UploadResult, OdinFailure>(value);
        case Success(:final value):
          if (token.isCancelled) {
            try {
              await repo.abortUpload(value, cancelToken: shutdownToken);
            } on Object {
              // Best-effort cleanup of temp zip / server record.
            } finally {
              if (value.isTempZip) await deleteTempZip(value.sourcePath);
            }
            result = const Failure<UploadResult, OdinFailure>(
              OdinFailure(OdinFailureReason.cancelled, message: 'Cancelled'),
            );
          } else {
            final progressClock = Stopwatch()..start();
            var lastProgressMs = -50;
            final runResult = await repo.runUpload(
              value,
              cancelToken: token,
              onProgress: (sent, total) {
                final nowMs = progressClock.elapsedMilliseconds;
                if (sent < total && nowMs - lastProgressMs < 50) return;
                lastProgressMs = nowMs;
                send(_UploadProgressMsg(opId, sent, total));
              },
            );
            if (runResult is Failure) {
              try {
                await repo.abortUpload(value, cancelToken: shutdownToken);
              } on Object {
                // Best-effort cleanup of temp zip / server record.
              } finally {
                if (value.isTempZip) await deleteTempZip(value.sourcePath);
              }
            }
            result = runResult;
          }
      }
      send(_UploadCompletedMsg(opId, result));
    });
  }

  void _startFetchMetadata(String token, int opId) {
    Future<void>(() async {
      if (repo case final OdinRepositoryImpl impl) {
        unawaited(impl.prewarmConnection());
      }
      final code = await ShareCode.parse(token);
      send(_MetadataCompletedMsg(opId, await repo.fetchInfo(code)));
    });
  }

  /// Inserts [fragment] at [input]'s cursor (used after clipboard read).
  TextInputModel _mergeIntoTextInput(TextInputModel input, String fragment) {
    final limit = input.charLimit;
    var insert = fragment;
    if (limit > 0) {
      final room = limit - input.value.length;
      if (room <= 0) return input;
      if (insert.length > room) insert = insert.substring(0, room);
    }
    final newValue =
        input.value.substring(0, input.cursorPos) +
        insert +
        input.value.substring(input.cursorPos);
    final newPos = input.cursorPos + insert.length;
    return input.copyWith(value: newValue, cursorPos: newPos);
  }

  void _startDownload(String dir, CancelToken token, int opId) {
    Future<void>(() async {
      final progressClock = Stopwatch()..start();
      var lastProgressMs = -50;
      final result = await repo.download(
        await ShareCode.parse(downloadToken),
        dir,
        cancelToken: token,
        onProgress: (received, total) {
          final nowMs = progressClock.elapsedMilliseconds;
          if (received < total && nowMs - lastProgressMs < 50) return;
          lastProgressMs = nowMs;
          send(_DownloadProgressMsg(opId, received, total));
        },
      );
      send(_DownloadCompletedMsg(opId, result));
    });
  }

  String _brandTitle() {
    if (plainUi) {
      return const Style(isBold: true).render('ODIN CLI');
    }
    return gradientText('ODIN CLI', const <RgbColor>[
      RgbColor(203, 166, 247),
      RgbColor(137, 180, 250),
      RgbColor(166, 227, 161),
    ]);
  }

  String _sectionTitle(String text) {
    if (plainUi) {
      return const Style(
        foregroundRgb: RgbColor(203, 166, 247),
        isBold: true,
      ).render(text);
    }
    return gradientText(text, const <RgbColor>[
      RgbColor(203, 166, 247),
      RgbColor(137, 180, 250),
    ]);
  }

  @override
  View view() {
    final body = StringBuffer();

    switch (screen) {
      case TuiScreen.menu:
        final tagline = const Style(
          isDim: true,
        ).render('Encrypted share · pick an action');
        final listBlock = menu.view().content;
        final navHint = const Style(
          isDim: true,
        ).render('Arrow keys to move · Enter to choose');
        body.writeln(
          joinHorizontal(0.0, <String>[
            joinVertical(0.0, <String>[tagline, '', listBlock]),
            navHint,
          ]),
        );
        if (pendingUploads.isNotEmpty) {
          body.writeln();
          body.writeln(
            const Style(isDim: true).render(
              'Open "Pending uploads" to copy a link (C) or delete it from the server (D).',
            ),
          );
        }
        final menuBanner = statusBanner;
        if (menuBanner != null) {
          body.writeln();
          body.writeln(
            const Style(
              foregroundRgb: RgbColor(249, 226, 175),
            ).render(safeText(menuBanner)),
          );
        }
      case TuiScreen.uploadPick:
        body.writeln(_sectionTitle('Upload'));
        body.writeln(
          const Style(isDim: true).render(
            'Pick files or folders. Enter adds a file, S adds this folder, D when you are done.',
          ),
        );
        body.writeln();
        body.write(filePicker?.view().content ?? '');
        body.writeln();
        body.writeln();
        body.writeln(
          const Style(
            isBold: true,
          ).render('Selected (${selectedInputs.length})'),
        );
        if (selectedInputs.isEmpty) {
          body.writeln(const Style(isDim: true).render('  (none)'));
        } else {
          for (final input in selectedInputs.take(8)) {
            final isDir = FileSystemEntity.isDirectorySync(input);
            body.writeln(
              '  ${const Style(foregroundRgb: RgbColor(166, 227, 161)).render('-')} '
              '${safeText(p.basename(input))}${isDir ? '/' : ''}',
            );
          }
          if (selectedInputs.length > 8) {
            body.writeln(
              const Style(
                isDim: true,
              ).render('  ... ${selectedInputs.length - 8} more'),
            );
          }
        }
        body.writeln();
        body.writeln(
          const Style(isDim: true).render(
            'Enter to open · S to add this folder · D when done · C to clear · Esc to go back',
          ),
        );
      case TuiScreen.uploadConfirm:
        final hasDirectory = selectedInputs.any(
          FileSystemEntity.isDirectorySync,
        );
        final totalBytes = selectedInputs.fold<int>(0, (sum, path) {
          if (File(path).existsSync()) return sum + File(path).lengthSync();
          return sum;
        });
        body.writeln(_sectionTitle('Confirm upload'));
        body.writeln('Items: ${selectedInputs.length}');
        if (selectedInputs.length == 1 && hasDirectory) {
          body.writeln(const Style(isDim: true).render('Folder → .zip'));
        } else if (selectedInputs.length > 1) {
          body.writeln(
            const Style(isDim: true).render('Items → combined .zip'),
          );
          if (!hasDirectory) {
            body.writeln('Size: ${formatBytes(totalBytes)}');
          }
        } else {
          body.writeln('Size: ${formatBytes(totalBytes)}');
        }
        body.writeln('Link lasts: ${_daysText(expiryDays)}');
        body.writeln();
        body.writeln(
          const Style(isDim: true).render(
            'Enter to send · E to change how long the link lasts · Esc to go back',
          ),
        );
        body.writeln(
          const Style(isDim: true).render('Links over 1 day need a Pro plan.'),
        );
      case TuiScreen.uploadRunning:
        body.writeln(_sectionTitle('Uploading'));
        body.writeln();
        body.writeln(spinner.view().content);
        body.writeln();
        body.writeln(
          _gradientProgressView(
            fraction: uploadFraction,
            width: 48,
            label: 'Progress',
            plainUi: plainUi,
          ),
        );
        body.writeln();
        body.writeln(const Style(isDim: true).render('Esc to cancel'));
      case TuiScreen.uploadDone:
        body.writeln(_sectionTitle('Upload complete'));
        body.writeln();
        final tok = safeText(lastCode?.link(linkBase).toString() ?? '');
        final tokenLine = joinHorizontal(0.0, <String>[
          const Style(isBold: true).render('Link  '),
          if (plainUi)
            Style(foregroundRgb: const RgbColor(166, 227, 161)).render(tok)
          else
            gradientText(tok, const <RgbColor>[
              RgbColor(166, 227, 161),
              RgbColor(137, 180, 250),
            ]),
        ]);
        body.writeln(tokenLine);
        body.writeln(
          '${const Style(isBold: true).render(lastCode?.isWords ?? true ? 'Words ' : 'Code  ')}${lastCode?.typed ?? ''}',
        );
        final expires = lastExpiresAt;
        if (expires != null) {
          body.writeln(
            '${const Style(isBold: true).render('Expires')} ${formatExpiry(expires)}',
          );
        }
        final banner = statusBanner;
        if (banner != null) {
          body.writeln();
          body.writeln(
            const Style(
              foregroundRgb: RgbColor(166, 227, 161),
            ).render(safeText(banner)),
          );
        }
        body.writeln();
        body.writeln(
          const Style(
            isDim: true,
          ).render('C to copy the link · Enter for the menu'),
        );
      case TuiScreen.pendingPick:
        body.writeln(_sectionTitle('Pending uploads'));
        body.writeln(
          const Style(isDim: true).render(
            'Arrow keys to move · C to copy the link · D to delete from the server · Esc to go back',
          ),
        );
        body.writeln();
        if (pendingList != null) {
          body.write(pendingList!.view().content);
        }
        final notice = pendingNotice;
        if (notice != null && notice.isNotEmpty) {
          body.writeln();
          body.writeln(
            const Style(
              foregroundRgb: RgbColor(166, 227, 161),
            ).render(safeText(notice)),
          );
        }
      case TuiScreen.downloadToken:
        body.writeln(_sectionTitle('Download'));
        body.writeln(
          const Style(isDim: true).render(
            'Paste a link or type the 5 words. Right arrow at the end pastes from the clipboard.',
          ),
        );
        body.writeln();
        body.write(tokenInput?.view().content ?? '');
        final tokenErr = tokenError;
        if (tokenErr != null) {
          body.writeln();
          body.writeln(
            const Style(
              foregroundRgb: RgbColor(243, 139, 168),
            ).render(safeText(tokenErr)),
          );
        }
        body.writeln();
        body.writeln();
        body.writeln(
          const Style(
            isDim: true,
          ).render('Enter to continue · Esc for the menu'),
        );
      case TuiScreen.downloadPickDir:
        body.writeln(_sectionTitle('Save to folder'));
        body.writeln();
        body.write(filePicker?.view().content ?? '');
        body.writeln();
        body.writeln();
        body.writeln(const Style(isBold: true).render('Metadata'));
        if (metadataTable != null) {
          body.writeln(metadataTable!.view().content);
        } else if (metadataError != null) {
          body.writeln('  ${safeText(metadataError!)}');
        } else {
          body.writeln(const Style(isDim: true).render('  Loading...'));
        }
        body.writeln();
        body.writeln(
          const Style(isDim: true).render(
            'S to save here · Enter on a file saves beside it · Esc to go back',
          ),
        );
      case TuiScreen.downloadRunning:
        body.writeln(_sectionTitle('Downloading'));
        body.writeln();
        body.writeln(spinner.view().content);
        body.writeln();
        body.writeln(
          _gradientProgressView(
            fraction: downloadFraction,
            width: 48,
            label: 'Progress',
            plainUi: plainUi,
          ),
        );
        body.writeln();
        body.writeln(
          const Style(
            isDim: true,
          ).render('Esc to stop. Pick the same link and folder to resume.'),
        );
      case TuiScreen.downloadDone:
        body.writeln(_sectionTitle('Download complete'));
        body.writeln();
        if (keptArchive) {
          body.writeln(
            "Couldn't unpack the folder, so Odin saved the .zip instead.",
          );
        }
        body.writeln('Saved to: ${safeText(lastPath ?? '')}');
        body.writeln();
        body.writeln(const Style(isDim: true).render('Enter for the menu'));
      case TuiScreen.error:
        body.writeln(
          const Style(
            foregroundRgb: RgbColor(243, 139, 168),
            isBold: true,
          ).render('Error'),
        );
        body.writeln();
        body.writeln(safeText(errorMessage ?? 'Unknown error'));
        body.writeln();
        body.writeln(const Style(isDim: true).render('Enter for the menu'));
    }

    final footer = showHelp
        ? help.view().content
        : const Style(isDim: true).render('Press ? for key help.');

    final composed = joinVertical(0.0, <String>[
      _brandTitle(),
      '',
      body.toString().trimRight(),
      '',
      footer,
    ]);

    return newView(composed);
  }
}

Future<int> runTui({
  required OdinRepository repo,
  required Uri linkBase,
  required bool isJson,
  required bool noColor,
  OdinStorage? storage,
}) async {
  final options = <ProgramOption>[
    withCellRenderer(),
    if (noColor) withColorProfile(ColorProfile.noColor),
  ];

  final program = Program(
    options: const ProgramOptions(
      altScreen: true,
      tickInterval: Duration(milliseconds: 100),
    ),
    programOptions: options,
  );
  final activeStorage = storage ?? CliOdinStorage();
  await activeStorage.init();
  final loaded = await activeStorage.loadPendingUploads();
  final pending = loaded
      .where((u) => u.expiresAt.isAfter(DateTime.now()))
      .toList();

  final model = OdinTuiModel.initial(
    repo: repo,
    linkBase: linkBase,
    send: program.send,
    storage: activeStorage,
    pendingUploads: pending,
    plainUi: noColor,
  );
  try {
    final code = await program.runForResult<int>(model);
    return code ?? 0;
  } finally {
    if (!model.shutdownToken.isCancelled) {
      model.shutdownToken.cancel('Quit');
    }
  }
}
