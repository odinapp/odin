part of '../view.dart';

final _letter = RegExp('[A-Za-z]');

class _MobileReceive extends StatefulWidget {
  const _MobileReceive({super.key, this.initialCode});

  final String? initialCode;

  @override
  State<_MobileReceive> createState() => _MobileReceiveState();
}

class _MobileReceiveState extends State<_MobileReceive> with _ReceiveLogic {
  /// Keeps the text field alive when it moves from the slots to the link box.
  final _field = GlobalKey();

  /// The user tapped a word to change it: the caret stays in that word until
  /// a space or Done ends it.
  bool _editing = false;

  /// Spaces and the like in the text, to tell a typed one from a deleted word.
  int _gaps = 0;

  /// Getting files straight from a phone next to this one.
  bool _nearby = false;

  @override
  String? get initialCode => widget.initialCode;

  // Paste is the usual way in, so the keyboard waits for a tap.
  @override
  bool get focusOnOpen => false;

  @override
  void initState() {
    super.initState();
    initReceive();
    focusNode.addListener(_refresh);
  }

  @override
  void dispose() {
    focusNode.removeListener(_refresh);
    disposeReceive();
    super.dispose();
  }

  void _refresh() {
    if (!mounted) return;
    if (_editing && !focusNode.hasFocus) {
      _endEdit();
      // The changed word was still waiting to be looked up.
      if (notifier.miniApiStatus == ApiStatus.init) {
        return onInputChanged(controller.text);
      }
    }
    setState(() {});
  }

  int _countGaps() => controller.text.replaceAll(_letter, '').length;

  /// The word around the caret. Empty when its letters were deleted.
  TextRange _wordAtCaret() {
    final text = controller.text;
    var TextSelection(:start, :end) = controller.selection;
    if (start < 0) start = end = text.length;
    while (start > 0 && _letter.hasMatch(text[start - 1])) {
      start--;
    }
    while (end < text.length && _letter.hasMatch(text[end])) {
      end++;
    }
    return TextRange(start: start, end: end);
  }

  /// Selects the word drawn in slot [i], so typing replaces it.
  void _editWord(int i) {
    final text = controller.text;
    if (_editing) {
      // The edited slot can hold 0 (emptied) or more letter runs in the text.
      final at = _wordAtCaret();
      final before = _letterRuns(at.textBefore(text)).length;
      if (i > before) i += _letterRuns(at.textInside(text)).length - 1;
    }
    final runs = _letterRuns(text).toList();
    if (i < 0 || i >= runs.length) return;
    final word = runs[i];
    _debounce.dispose();
    if (notifier.miniApiStatus != ApiStatus.init) {
      notifier
        ..resetDownload()
        ..miniApiStatus = ApiStatus.init;
    }
    setState(() {
      _editing = true;
      _gaps = _countGaps();
      controller.selection = TextSelection(
        baseOffset: word.start,
        extentOffset: word.end,
      );
    });
    focusNode.requestFocus();
  }

  static Iterable<Match> _letterRuns(String text) =>
      RegExp('[A-Za-z]+').allMatches(text);

  /// Typing goes on after the last word again.
  void _endEdit() {
    _editing = false;
    controller.selection = TextSelection.collapsed(
      offset: controller.text.length,
    );
  }

  @override
  void onInputChanged(String value) {
    if (_editing) {
      if (core.ShareCode.typedWords(value) == null ||
          _letterRuns(value).isEmpty) {
        // A pasted link/v3 code or cleared field leaves word-editing mode.
        _endEdit();
      } else {
        final gaps = _countGaps();
        if (gaps > _gaps) {
          // A space ends the change. More words can follow the last one.
          final words = [for (final m in _letterRuns(value)) m[0]!];
          final more = words.length < core.shareWordCount;
          controller.text = value = '${words.join(' ')}${more ? ' ' : ''}';
          _endEdit();
        } else {
          _gaps = gaps;
          final word = _wordAtCaret().textInside(value).toLowerCase();
          if (!core.shareWords.contains(word)) {
            // Half a word: wait, instead of calling it wrong.
            _debounce.dispose();
            notifier
              ..resetDownload()
              ..miniApiStatus = ApiStatus.init;
            return setState(() {});
          }
        }
      }
      if (notifier.miniApiStatus == ApiStatus.loading) {
        notifier
          ..resetDownload()
          ..miniApiStatus = ApiStatus.init;
      }
    }
    super.onInputChanged(value);
    if (_editing && controller.text != value) {
      _endEdit();
      setState(() {});
    }
  }

  @override
  void submit() {
    if (_editing) setState(_endEdit);
    super.submit();
  }

  @override
  void applyPastedText(String text) {
    _editing = false;
    if (notifier.miniApiStatus == ApiStatus.loading) {
      notifier
        ..resetDownload()
        ..miniApiStatus = ApiStatus.init;
    }
    super.applyPastedText(text);
  }

  Future<void> _back(OdinNotifier n) async {
    if (n.apiStatus == ApiStatus.loading &&
        !await stopDownloadAfterConfirm(context, n)) {
      return;
    }
    if (mounted) locator<AppRouter>().pop();
  }

  void _startOver() {
    _debounce.dispose(); // A lookup still waiting for the old text.
    controller.clear();
    _editing = false;
    notifier
      ..resetDownload()
      ..miniApiStatus = ApiStatus.init;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    if (_nearby) {
      return NearbyReceive(onBack: () => setState(() => _nearby = false));
    }
    final n = Provider.of<OdinNotifier>(context);
    final result = n.downloadResult;
    if (result != null) return _Delivered(result);

    final info = n.fileInfo;
    if (n.apiStatus == ApiStatus.loading) {
      return _MobileDownloading(
        onBack: () => _back(n),
        warning: !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS
            ? 'Keep Odin open until it’s done'
            : null,
        trailing: IconTile(
          Icons.flag_outlined,
          tooltip: 'Report this file',
          onPressed: () => showReportSheet(context),
        ),
      );
    }
    if (n.miniApiStatus == ApiStatus.success && info != null) {
      return n.downloadFailure == null ? _found(n, info) : _stopped(n, info);
    }
    final failure = n.miniApiStatus == ApiStatus.failed
        ? n.fileInfoFailure
        : null;
    final link = inputIsLink(controller.text);
    if (failure?.reason == core.OdinFailureReason.unknown) {
      return OopsPage(
        art: const Unplugged(),
        title: 'Can’t reach Odin',
        body:
            'Check your connection. Your ${link ? 'link is' : 'words are'} '
            'still here.',
        onBack: () => _back(n),
        actions: [
          BigButton('Try again', onPressed: retryLookup),
          BigButton(
            link ? 'Use a different link' : 'Start over',
            kind: ButtonKind.soft,
            onPressed: _startOver,
          ),
        ],
      );
    }
    if (failure?.reason == core.OdinFailureReason.linkUsed) {
      return OopsPage(
        art: const _GoneArt(),
        title: 'This link is used up',
        body: lookupFailureMessage(failure, isLink: link),
        onBack: () => _back(n),
        actions: [
          BigButton('Use a different link', onPressed: _startOver),
          BigButton(
            'Back to home',
            kind: ButtonKind.soft,
            onPressed: () => _back(n),
          ),
        ],
      );
    }
    if (link && failure?.reason == core.OdinFailureReason.notFound) {
      return OopsPage(
        art: const _GoneArt(),
        title: 'This link is gone',
        body:
            'It may have expired, or the sender deleted it. Ask them to send '
            'it again.',
        onBack: () => _back(n),
        actions: [
          BigButton('Try another link', onPressed: _startOver),
          BigButton(
            'Back to home',
            kind: ButtonKind.soft,
            onPressed: () => _back(n),
          ),
        ],
      );
    }
    return _entry(n);
  }

  // ── The link or the 5 words ────────────────────────────────────────────────

  Widget _entry(OdinNotifier n) {
    final text = controller.text;
    final words = core.ShareCode.typedWords(text);
    final at = _editing ? _wordAtCaret() : null;
    final before = at == null
        ? null
        : [for (final m in _letterRuns(at.textBefore(text))) m[0]!];
    final loading = n.miniApiStatus == ApiStatus.loading;
    final help = receiveHelper(text, n.miniApiStatus, n.fileInfoFailure);
    final error = help != null && help.error;
    final idle = text.isEmpty && !focusNode.hasFocus;

    final field = KeyedSubtree(
      key: _field,
      child: Semantics(
        label: 'Paste the link or type the 5 words',
        child: TextField(
          controller: controller,
          focusNode: focusNode,
          onChanged: onInputChanged,
          onSubmitted: (_) => submit(),
          // The words hide the caret, so a tap must not move it into one.
          onTap: words == null ? null : () => setState(_endEdit),
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: TextInputType.text,
          textCapitalization: TextCapitalization.none,
          textInputAction: TextInputAction.done,
          minLines: null,
          maxLines: null,
          expands: true,
          // The slots draw the words; a link is shown as typed.
          showCursor: words == null,
          cursorColor: Colors.white,
          inputFormatters: [LengthLimitingTextInputFormatter(1024)],
          style: Look.text(
            15,
            color: words == null ? Colors.white : Colors.transparent,
            weight: FontWeight.w600,
          ),
          decoration: const InputDecoration(
            border: InputBorder.none,
            enabledBorder: InputBorder.none,
            focusedBorder: InputBorder.none,
            filled: false,
            isDense: true,
            contentPadding: EdgeInsets.symmetric(vertical: 4),
          ),
        ),
      ),
    );

    return LookPage(
      leading: IconTile.back(onPressed: () => _back(n)),
      children: [
        const SizedBox(height: 10),
        BigTitle(
          loading
              ? 'Unlocking…'
              : idle
              ? 'Got a link?'
              : words == null
              ? 'Your link'
              : 'Type the words',
          size: idle ? 42 : 32,
          align: TextAlign.start,
        ),
        if (idle) ...[
          const SizedBox(height: 9),
          const Body(
            'Paste it, or type the 5 words someone gave you.',
            align: TextAlign.start,
          ),
        ],
        SizedBox(height: idle ? 30 : 22),
        if (words == null)
          Panel(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
            child: SizedBox(height: 74, child: field),
          )
        else
          Stack(
            children: [
              Positioned.fill(
                child: TextSelectionTheme(
                  data: const TextSelectionThemeData(
                    selectionColor: Colors.transparent,
                    selectionHandleColor: Colors.transparent,
                  ),
                  child: field,
                ),
              ),
              _WordSlots(
                words: at == null
                    ? words
                    : [
                        ...before!,
                        at.textInside(text),
                        for (final m in _letterRuns(at.textAfter(text))) m[0]!,
                      ].map((w) => w.toLowerCase()).toList(),
                editing: before?.length,
                selected: !controller.selection.isCollapsed,
                typing: focusNode.hasFocus && !loading,
                error: error ? help.text : null,
                onTap: _editWord,
              ),
            ],
          ),
        const SizedBox(height: 16),
        Body(
          loading
              ? 'Checking. This takes a second.'
              : at != null && !error
              ? 'Type the new word'
              : help?.text ?? (idle ? 'Tap to type the words' : ' '),
          size: 14.5,
          color: error ? Look.badText : null,
          live: true,
        ),
        if (error && words != null) ...[
          const SizedBox(height: 8),
          const Body('Tap a word to change it.', size: 14.5),
        ],
        if (error && lookupRetryable(n.fileInfoFailure))
          BigButton(
            'Try again',
            kind: ButtonKind.quiet,
            onPressed: retryLookup,
          ),
        const Spacer(),
        if (loading)
          const Center(child: _TurningLock())
        else if (idle)
          Center(
            child: SizedBox(
              width: 230,
              height: Look.fit(context, 170),
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Sticker(
                    StickerArt.box,
                    Look.fit(context, 136),
                    angle: -6,
                    float: true,
                  ),
                  const Align(
                    alignment: Alignment(-.9, -.7),
                    child: Sticker(
                      StickerArt.link,
                      62,
                      angle: -12,
                      float: true,
                      phase: .5,
                    ),
                  ),
                ],
              ),
            ),
          ),
        const Spacer(),
        const SizedBox(height: 14),
        if (!loading) ...[
          BigButton(
            idle ? 'Paste link' : 'Paste link instead',
            icon: Icons.content_paste_rounded,
            kind: idle ? ButtonKind.primary : ButtonKind.soft,
            onPressed: paste,
          ),
          if (idle && NearbyHost.supported) ...[
            const SizedBox(height: 10),
            BigButton(
              'From a nearby iPhone',
              icon: Icons.wifi_tethering_rounded,
              kind: ButtonKind.soft,
              onPressed: () => setState(() => _nearby = true),
            ),
          ],
          if (idle) ...[
            const SizedBox(height: 10),
            const Body('Files are unlocked on this phone.', size: 13),
          ],
        ],
      ],
    );
  }

  // ── Found ──────────────────────────────────────────────────────────────────

  Widget _found(OdinNotifier n, core.FileInfo info) {
    final size = formatBytes(info.size, info.size < 1024 ? 0 : 1);
    final what =
        '${info.fileCount == 1 ? '1 file' : '${info.fileCount} files'}, $size';
    final names = info.fileCount == 1
        ? const <String>[]
        : [for (final f in info.files.take(5)) _basename(f.path)];
    final more = info.fileCount - names.length;
    return LookPage(
      leading: IconTile.back(onPressed: () => _back(n)),
      trailing: PillButton('Report', onPressed: () => showReportSheet(context)),
      children: [
        const Spacer(),
        const SizedBox(height: 10),
        Center(
          child: Enter(
            slap: .8,
            child: Stack(
              alignment: Alignment.topCenter,
              clipBehavior: Clip.none,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 22),
                  child: ParcelCard(
                    _kind(info),
                    size: Look.fit(context, 206),
                    stickers: const [
                      (
                        art: StickerArt.heart,
                        size: 56,
                        angle: -13,
                        left: -32,
                        top: null,
                        right: null,
                        bottom: 10,
                      ),
                      (
                        art: StickerArt.star,
                        size: 46,
                        angle: 10,
                        left: null,
                        top: 20,
                        right: -24,
                        bottom: null,
                      ),
                    ],
                  ),
                ),
                NameTag(_title(info)),
              ],
            ),
          ),
        ),
        const SizedBox(height: 20),
        const Spacer(),
        Enter(
          order: 1,
          child: info.from != null
              ? _SenderTitle(info.from!)
              : const BigTitle('You’ve got files', live: true),
        ),
        const SizedBox(height: 7),
        Enter(
          order: 2,
          child: Body('$what, ${expiryText(info.expiresAt)}', strong: what),
        ),
        if (info.note case final note?) ...[
          const SizedBox(height: 12),
          Panel(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: _SenderNote(
              note,
              style: Look.text(14.5, color: Colors.white),
              actionColor: Look.dim,
            ),
          ),
        ],
        if (senderAttribution(info) case final note?) ...[
          const SizedBox(height: 6),
          Body(note, size: 12.5),
        ],
        const SizedBox(height: 14),
        if (names.isNotEmpty && info.supportsSelectiveDownload) ...[
          Panel(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: ConstrainedBox(
              constraints: info.files.length > 5
                  ? const BoxConstraints(maxHeight: 280)
                  : const BoxConstraints(),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < info.files.length; i++) ...[
                      if (i > 0)
                        const Divider(height: 1, color: Color(0x26FFFFFF)),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    _basename(info.files[i].path),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Look.text(
                                      13.5,
                                      color: Colors.white,
                                      weight: FontWeight.w600,
                                    ),
                                  ),
                                  Text(
                                    formatBytes(
                                      info.files[i].size,
                                      info.files[i].size < 1024 ? 0 : 1,
                                    ),
                                    style: Look.text(12, color: Look.dim),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            Semantics(
                              label: 'Save ${_basename(info.files[i].path)}',
                              button: true,
                              child: PillButton(
                                'Save',
                                onPressed: () => n.downloadSingleFile(i),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
        ] else if (names.isNotEmpty) ...[
          Panel(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            child: Body(
              '${names.join(', ')}${more > 0 ? ' and $more more' : ''}',
              strong: names.first,
              size: 13.5,
              align: TextAlign.start,
            ),
          ),
          const SizedBox(height: 14),
        ],
        if (info.once) ...[
          const Body('This link works for one download.', size: 13.5),
          const SizedBox(height: 10),
        ],
        BigButton(
          info.supportsSelectiveDownload ? 'Download all' : 'Download',
          icon: Icons.arrow_downward_rounded,
          onPressed: n.download,
        ),
        BigButton(
          'Use a different link',
          kind: ButtonKind.quiet,
          onPressed: _startOver,
        ),
      ],
    );
  }

  // ── Stopped ───────────────────────────────────────────────────

  Widget _stopped(OdinNotifier n, core.FileInfo info) {
    final failure = n.downloadFailure!;
    if (failure.reason == core.OdinFailureReason.linkUsed) {
      return OopsPage(
        art: const _GoneArt(),
        title: 'This link is used up',
        body: downloadFailureMessage(failure, neededBytes: info.size),
        onBack: () => _back(n),
        trailing: PillButton(
          'Report',
          onPressed: () => showReportSheet(context),
        ),
        actions: [
          BigButton('Use a different link', onPressed: _startOver),
          BigButton(
            'Back to home',
            kind: ButtonKind.soft,
            onPressed: () => _back(n),
          ),
        ],
      );
    }
    final percent = n.progressPercentage;
    final label = downloadButtonLabel(failure);
    final resumable = label.startsWith('Resume');
    return OopsPage(
      art: ParcelCard(
        _kind(info),
        size: Look.fit(context, 206),
        progress: resumable && percent > 0 ? n.progress : null,
        off: true,
      ),
      title: failure.reason == core.OdinFailureReason.linkInUse
          ? 'Someone is downloading'
          : !resumable
          ? 'That didn’t work'
          : percent > 0
          ? 'Paused at $percent%'
          : 'Download stopped',
      body: downloadFailureMessage(failure, neededBytes: n.roomNeeded),
      onBack: () => _back(n),
      trailing: PillButton('Report', onPressed: () => showReportSheet(context)),
      actions: [
        BigButton(label, onPressed: n.retryDownload),
        BigButton(
          'Use a different link',
          kind: ButtonKind.quiet,
          onPressed: _startOver,
        ),
      ],
    );
  }
}

String _title(core.FileInfo info) =>
    info.fileCount == 1 && info.files.isNotEmpty
    ? _basename(info.files.first.path)
    : info.name;

ParcelKind _kind(core.FileInfo info) =>
    info.fileCount == 1 ? ParcelKind.of(_title(info)) : ParcelKind.many;

class _MobileDownloading extends StatelessWidget {
  const _MobileDownloading({
    required this.onBack,
    this.onCancel,
    this.trailing,
    this.warning,
  });

  final VoidCallback onBack;
  final VoidCallback? onCancel;
  final Widget? trailing;
  final String? warning;

  @override
  Widget build(BuildContext context) {
    final n = Provider.of<OdinNotifier>(context);
    final info = n.fileInfo;
    final done = n.transferDone, total = n.transferTotal;
    final saving = total > 0 && done >= total;
    final text = downloadProgressText(
      done,
      total,
      zipped: info?.zipped ?? false,
    );
    final (left, speed) = splitStats(saving ? null : n.transferStats);
    return TransferPage(
      name: info == null ? 'Your files' : _title(info),
      kind: info == null ? ParcelKind.many : _kind(info),
      progress: n.progress,
      percent: n.progressPercentage,
      headline: saving || total <= 0 ? text : left ?? 'Downloading…',
      detail: saving || total <= 0 ? null : [text, ?speed].join(' · '),
      label: 'Download progress',
      warning: warning,
      trailing: trailing,
      onBack: onBack,
      onCancel: saving
          ? null
          : onCancel ?? () => stopDownloadAfterConfirm(context, n),
    );
  }
}

/// Five places for five words. A finished word lands as a sticker, and a tap
/// on it changes it. Taps anywhere else reach the text field underneath.
class _WordSlots extends StatelessWidget {
  const _WordSlots({
    required this.words,
    required this.editing,
    required this.selected,
    required this.typing,
    required this.error,
    required this.onTap,
  });

  final List<String> words;

  /// The word being changed, and whether none of it was typed yet.
  final int? editing;
  final bool selected;
  final bool typing;
  final ValueChanged<int>? onTap;

  /// The lookup's message, which quotes the word that is wrong.
  final String? error;

  @override
  Widget build(BuildContext context) {
    bool landed(int i) => i == editing
        ? !selected && core.shareWords.contains(words[i])
        : i < words.length - 1 ||
              error != null ||
              core.shareWords.contains(words[i]);
    final next =
        editing ??
        (words.isEmpty || landed(words.length - 1)
            ? words.length
            : words.length - 1);
    return SizedBox(
      width: double.infinity,
      child: Wrap(
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 9,
        runSpacing: 10,
        children: [
          for (var i = 0; i < core.shareWordCount; i++)
            if (i < words.length && landed(i))
              Enter(
                key: ValueKey('$i ${words[i]}'),
                slap: 1.3,
                child: Semantics(
                  button: true,
                  enabled: onTap != null,
                  label: 'Change word ${i + 1}, ${words[i]}',
                  excludeSemantics: true,
                  onTap: onTap == null ? null : () => onTap!(i),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: onTap == null ? null : () => onTap!(i),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        minWidth: 48,
                        minHeight: 48,
                      ),
                      child: Center(
                        widthFactor: 1,
                        heightFactor: 1,
                        child: WordSticker(
                          words[i],
                          i,
                          edge: true,
                          bad: error?.contains('"${words[i]}"') ?? false,
                        ),
                      ),
                    ),
                  ),
                ),
              )
            else
              _slot(i, active: i == next && typing),
        ],
      ),
    );
  }

  Widget _slot(int i, {required bool active}) => IgnorePointer(
    child: ExcludeSemantics(
      child: Container(
        constraints: const BoxConstraints(minWidth: 94, minHeight: 48),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8),
        decoration: ShapeDecoration(
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(16),
            side: BorderSide(
              width: 2,
              color: active ? Colors.white : const Color(0x4DFFFFFF),
            ),
          ),
        ),
        child: Center(
          widthFactor: 1,
          heightFactor: 1,
          child: Text(
            i < words.length && words[i].isNotEmpty ? words[i] : '${i + 1}',
            textAlign: TextAlign.center,
            style: Look.title(
              17,
              color: i < words.length && !(selected && i == editing)
                  ? Colors.white
                  : const Color(0x80FFFFFF),
            ),
          ),
        ),
      ),
    ),
  );
}

class _TurningLock extends StatelessWidget {
  const _TurningLock();

  @override
  Widget build(BuildContext context) {
    final size = Look.fit(context, 190);
    return ExcludeSemantics(
      child: SizedBox.square(
        dimension: size,
        child: Stack(
          alignment: Alignment.center,
          children: [
            SizedBox.expand(
              child: Padding(
                padding: const EdgeInsets.all(5),
                child: CircularProgressIndicator(
                  strokeWidth: 9,
                  strokeCap: StrokeCap.round,
                  color: Look.main,
                  backgroundColor: const Color(0x1FFFFFFF),
                ),
              ),
            ),
            Sticker(StickerArt.lock, size * .52, angle: -6, float: true),
          ],
        ),
      ),
    );
  }
}

class _GoneArt extends StatelessWidget {
  const _GoneArt();

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 230,
    height: Look.fit(context, 190),
    child: Stack(
      alignment: Alignment.center,
      children: [
        Sticker(
          StickerArt.clock,
          Look.fit(context, 166),
          angle: -6,
          float: true,
        ),
        const Align(
          alignment: Alignment(.95, .9),
          child: Sticker(
            StickerArt.ghost,
            70,
            angle: 14,
            float: true,
            phase: .5,
          ),
        ),
      ],
    ),
  );
}

// ── Downloaded ───────────────────────────────────────────────────────────────

class _Delivered extends StatefulWidget {
  const _Delivered(this.result, {this.canReport = true});

  final core.DownloadResult result;

  /// False for a nearby share: Odin's server never had it.
  final bool canReport;

  @override
  State<_Delivered> createState() => _DeliveredState();
}

class _DeliveredState extends State<_Delivered> {
  /// What Photos can take, on iPhone.
  late final _media = PhotoLibrary.supported(
    downloadedFiles(
      widget.result.path,
      extracted: widget.result.extracted,
    ).map((f) => f.path),
  );
  bool _savingPhotos = false;
  bool _photosSaved = false;

  @override
  void initState() {
    super.initState();
    unawaited(ReceivedFiles.instance.add(widget.result));
  }

  Future<void> _saveToPhotos() async {
    setState(() => _savingPhotos = true);
    final saved = await PhotoLibrary.save(_media);
    if (!mounted) return;
    setState(() {
      _savingPhotos = false;
      _photosSaved = saved == _media.length;
    });
    final all = widget.result.extracted ? widget.result.info.fileCount : 1;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(switch (saved) {
            null => 'Odin isn’t allowed to add to Photos.',
            0 => 'Photos couldn’t add this. It’s still in Files.',
            _ when saved < all =>
              'Saved $saved of $all to Photos. All of them are in Files.',
            _ => 'Saved to Photos',
          }),
          action: saved == null
              ? SnackBarAction(
                  label: 'Settings',
                  onPressed: () => launchUrl(Uri.parse('app-settings:')),
                )
              : null,
        ),
      );
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.result;
    final lines = downloadSavedSubtitle(r, defaultTargetPlatform);
    Widget open(ButtonKind kind) => BigButton(
      r.extracted ? 'Open folder' : 'Open file',
      icon: kind == ButtonKind.primary ? Icons.folder_open_rounded : null,
      kind: kind,
      onPressed: () => openDownload(context, r.path, extracted: r.extracted),
    );
    final share = Builder(
      builder: (button) => BigButton(
        'Share',
        kind: ButtonKind.soft,
        onPressed: () => shareDownload(button, r.path, extracted: r.extracted),
      ),
    );
    return LookPage(
      full: true,
      overlay: const Confetti(),
      trailing: PillButton(
        'Done',
        onPressed: () => locator<AppRouter>().popUntilRoot(),
      ),
      children: [
        const Spacer(),
        const SizedBox(height: 16),
        Center(
          child: Enter(
            slap: .7,
            child: ParcelCard(
              r.info.fileCount == 1
                  ? ParcelKind.of(_basename(r.path))
                  : ParcelKind.many,
              size: Look.fit(context, 214),
              stickers: const [
                (
                  art: StickerArt.check,
                  size: 76,
                  angle: 8,
                  left: null,
                  top: null,
                  right: -28,
                  bottom: -16,
                ),
                (
                  art: StickerArt.star,
                  size: 48,
                  angle: -10,
                  left: -24,
                  top: 14,
                  right: null,
                  bottom: null,
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 34),
        const Spacer(),
        Enter(
          order: 1,
          child: BigTitle(
            'Delivered!',
            size: Look.fit(context, 42),
            live: true,
          ),
        ),
        const SizedBox(height: 8),
        Enter(order: 2, child: Body(lines, strong: lines.split('\n').first)),
        const SizedBox(height: 24),
        if (_media.isEmpty) ...[
          open(ButtonKind.primary),
          const SizedBox(height: 10),
          share,
        ] else ...[
          BigButton(
            _photosSaved ? 'Saved to Photos' : 'Save to Photos',
            icon: _photosSaved ? Icons.check_rounded : Icons.photo_outlined,
            busy: _savingPhotos,
            onPressed: _savingPhotos || _photosSaved ? null : _saveToPhotos,
          ),
          const SizedBox(height: 10),
          if (MediaQuery.textScalerOf(context).scale(10) > 13) ...[
            open(ButtonKind.soft),
            const SizedBox(height: 10),
            share,
          ] else
            Row(
              children: [
                Expanded(child: open(ButtonKind.soft)),
                const SizedBox(width: 10),
                Expanded(child: share),
              ],
            ),
        ],
        const SizedBox(height: 10),
        BigButton(
          'Send something back',
          kind: ButtonKind.soft,
          onPressed: () => sendSomethingBack(context),
        ),
        if (widget.canReport)
          BigButton(
            'Report this file',
            kind: ButtonKind.quiet,
            onPressed: () => showReportSheet(context),
          ),
      ],
    );
  }
}
