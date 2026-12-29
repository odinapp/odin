part of '../view.dart';

/// The words in [input], lowercase. Null when it reads as a link or an old
/// code instead.
List<String>? typedWords(String input) => input.contains(RegExp('[0-9/:#]'))
    ? null
    : input
          .toLowerCase()
          .split(RegExp('[^a-z]+'))
          .where((w) => w.isNotEmpty)
          .toList();

class _MobileReceive extends StatefulWidget {
  const _MobileReceive({super.key, this.initialCode});

  final String? initialCode;

  @override
  State<_MobileReceive> createState() => _MobileReceiveState();
}

class _MobileReceiveState extends State<_MobileReceive> with _ReceiveLogic {
  /// Keeps the text field alive when it moves from the slots to the link box.
  final _field = GlobalKey();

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
    if (mounted) setState(() {});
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
    final words = typedWords(text);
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
          onTap: words == null
              ? null
              : () => controller.selection = TextSelection.collapsed(
                  offset: controller.text.length,
                ),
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
              ExcludeSemantics(
                child: _WordSlots(
                  words: words,
                  typing: focusNode.hasFocus && !loading,
                  error: error ? help.text : null,
                ),
              ),
              Positioned.fill(
                child: TextSelectionTheme(
                  data: const TextSelectionThemeData(
                    selectionColor: Colors.transparent,
                    selectionHandleColor: Colors.transparent,
                  ),
                  child: field,
                ),
              ),
            ],
          ),
        const SizedBox(height: 16),
        Body(
          loading
              ? 'Checking. This takes a second.'
              : help?.text ?? (idle ? 'Tap to type the words' : ' '),
          size: 14.5,
          color: error ? Look.badText : null,
          live: true,
        ),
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
        if (names.isNotEmpty) ...[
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
          'Download',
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
      body: downloadFailureMessage(failure, neededBytes: info.size),
      onBack: () => _back(n),
      trailing: PillButton('Report', onPressed: () => showReportSheet(context)),
      actions: [
        BigButton(label, onPressed: n.download),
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

/// Five places for five words. A finished word lands as a sticker.
class _WordSlots extends StatelessWidget {
  const _WordSlots({
    required this.words,
    required this.typing,
    required this.error,
  });

  final List<String> words;
  final bool typing;

  /// The lookup's message, which quotes the word that is wrong.
  final String? error;

  @override
  Widget build(BuildContext context) {
    bool landed(int i) =>
        i < words.length - 1 ||
        error != null ||
        core.shareWords.contains(words[i]);
    final next = words.isEmpty || landed(words.length - 1)
        ? words.length
        : words.length - 1;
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
                child: WordSticker(
                  words[i],
                  i,
                  edge: true,
                  bad: error?.contains('"${words[i]}"') ?? false,
                ),
              )
            else
              Container(
                constraints: const BoxConstraints(minWidth: 94, minHeight: 47),
                padding: const EdgeInsets.symmetric(
                  horizontal: 13,
                  vertical: 8,
                ),
                decoration: ShapeDecoration(
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(16),
                    side: BorderSide(
                      width: 2,
                      color: i == next && typing
                          ? Colors.white
                          : const Color(0x4DFFFFFF),
                    ),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      i < words.length ? words[i] : '${i + 1}',
                      style: Look.title(
                        17,
                        color: i < words.length
                            ? Colors.white
                            : const Color(0x80FFFFFF),
                      ),
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
  }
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
  Future<void> _openFile(core.DownloadResult success) async {
    try {
      final published = await OdinNotifier.openPublishedDownload(
        success.path,
        extracted: success.extracted,
      );
      if (published != null) {
        if (published.isNotEmpty && mounted) _openFailed(published, success);
        return;
      }
      final result = await OpenFilex.open(success.path);
      if (result.type != ResultType.done && mounted) {
        _openFailed(result.message, success);
      }
    } on Object catch (e) {
      if (mounted) _openFailed('$e', success);
    }
  }

  void _openFailed(String why, core.DownloadResult success) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          "Couldn't open it. ${savedWhereText(success, defaultTargetPlatform)}."
          ' Tap Share to send it to another app.',
        ),
      ),
    );
  }

  Future<void> _share(
    core.DownloadResult success,
    BuildContext btnContext,
  ) async {
    if (await OdinNotifier.sharePublishedDownload(
      success.path,
      extracted: success.extracted,
    )) {
      return;
    }
    if (!btnContext.mounted) return;
    final box = btnContext.findRenderObject() as RenderBox?;
    final sharePositionOrigin = box == null
        ? null
        : box.localToGlobal(Offset.zero) & box.size;

    final xfiles = downloadedFiles(success);
    if (xfiles.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('No files to share.')));
      }
      return;
    }

    final result = await share_plus.Share.shareXFiles(
      xfiles,
      sharePositionOrigin: sharePositionOrigin,
    );

    if (result.status == share_plus.ShareResultStatus.unavailable && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Sharing is not available on this device.'),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.result;
    final lines = downloadSavedSubtitle(r, defaultTargetPlatform);
    void home() => locator<AppRouter>().popUntilRoot();
    return LookPage(
      full: true,
      overlay: const Confetti(),
      trailing: PillButton('Done', onPressed: home),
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
        BigButton(
          r.extracted ? 'Open folder' : 'Open file',
          icon: Icons.folder_open_rounded,
          onPressed: () => _openFile(r),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: Builder(
                builder: (button) => BigButton(
                  'Share',
                  kind: ButtonKind.soft,
                  onPressed: () => _share(r, button),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: BigButton('Home', kind: ButtonKind.soft, onPressed: home),
            ),
          ],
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
