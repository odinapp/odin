part of '../view.dart';

String _filesName(List<File> files) =>
    files.length == 1 ? _fileBaseName(files.first.path) : _manyText(files);

/// The card picture for [files]: the photo itself when it is one.
(ParcelKind, ImageProvider?) _filesArt(List<File> files) =>
    files.length == 1 ? _fileArt(files.first) : (ParcelKind.many, null);

(ParcelKind, ImageProvider?) _fileArt(File file) {
  if (_isFolder(file)) return (ParcelKind.many, null);
  final name = _fileBaseName(file.path);
  return (
    ParcelKind.of(name),
    ParcelKind.isImage(name)
        // Card size, not a full decode of a 48 MP photo.
        ? ResizeImage(FileImage(file), width: 720)
        : null,
  );
}

// ── Ready to send ────────────────────────────────────────────────────────────

/// What goes, how long the link lasts, and Send. Nothing leaves the phone
/// before [onSend].
class _MobileReady extends StatelessWidget {
  const _MobileReady({
    required this.files,
    required this.sizes,
    required this.measuring,
    required this.days,
    required this.tier,
    required this.canBuy,
    required this.busy,
    required this.from,
    required this.note,
    required this.once,
    required this.oneDownloadAvailable,
    required this.onEditDetails,
    required this.onToggleOnce,
    required this.onRemove,
    required this.onAdd,
    required this.onPickDays,
    required this.onSend,
    required this.onNearby,
    required this.onCancel,
  });

  final List<File> files;
  final Map<String, int> sizes;
  final bool measuring;
  final int days;
  final SharingTier tier;
  final bool canBuy;
  final bool busy;
  final String from;
  final String note;
  final bool once;
  final bool oneDownloadAvailable;
  final VoidCallback onEditDetails;
  final VoidCallback onToggleOnce;
  final ValueChanged<File> onRemove;
  final VoidCallback onAdd;
  final ValueChanged<int> onPickDays;
  final VoidCallback onSend;

  /// Null: not on this phone, or too much for it.
  final VoidCallback? onNearby;
  final VoidCallback onCancel;

  int get _total => files.fold(0, (sum, f) => sum + (sizes[f.path] ?? 0));

  @override
  Widget build(BuildContext context) {
    final over = !measuring && _total > tier.maxBytes;
    // Never sell Pro for files that Pro can't send either.
    final sellable = canBuy && _total <= SharingPolicy.month.maxBytes;

    final head = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TopBar(
          leading: IconTile.close(onPressed: busy ? null : onCancel),
          trailing: PillButton(
            'Add more',
            icon: Icons.add_rounded,
            onPressed: busy ? null : onAdd,
          ),
        ),
        const SizedBox(height: 8),
        BigTitle(
          over ? 'That’s a big one' : 'Ready to send',
          align: TextAlign.start,
        ),
        const SizedBox(height: 22),
        Center(child: _ReadyArt(files: files)),
        const SizedBox(height: 22),
      ],
    );

    Widget row(int i) => _MobileFileRow(
      file: files[i],
      size: sizes[files[i].path],
      onRemove: files.length == 1 || busy ? null : () => onRemove(files[i]),
    );

    final controls = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 12),
        if (over) ...[
          _LimitGauge(total: _total, tier: tier, sellable: canBuy),
          const SizedBox(height: 18),
        ],
        if (canBuy || tier.isPaid) ...[
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            spacing: 10,
            children: [
              Text('Link lasts', style: Look.text(14, weight: FontWeight.w700)),
              Body('expires ${_expires(days)}', size: 14),
            ],
          ),
          const SizedBox(height: 12),
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final d in SharingPolicy.allExpiryDays) ...[
                  if (d != SharingPolicy.allExpiryDays.first)
                    const SizedBox(width: 8),
                  Expanded(
                    child: _MobileDaysOption(
                      days: d,
                      selected: d == days,
                      locked: !tier.expiryDays.contains(d),
                      onTap: busy ? null : () => onPickDays(d),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 16),
        ],
        SendExtrasRow(
          from: from,
          note: note,
          once: once,
          oneDownloadAvailable: oneDownloadAvailable,
          enabled: !busy,
          onEditDetails: onEditDetails,
          onToggleOnce: onToggleOnce,
        ),
        const SizedBox(height: 12),
        BigButton(
          over && sellable
              ? 'Send with Odin Pro'
              : !measuring && _total > 0
              ? 'Send ${_sizeLabel(_total)}'
              : 'Send',
          busy: busy,
          onPressed: busy || measuring || (over && !sellable) ? null : onSend,
        ),
        if (onNearby case final nearby?) ...[
          const SizedBox(height: 10),
          BigButton(
            'Send to a nearby iPhone',
            icon: Icons.wifi_tethering_rounded,
            kind: ButtonKind.soft,
            onPressed: busy || measuring ? null : nearby,
          ),
        ],
        const SizedBox(height: 10),
        Body(_line(over: over, sellable: sellable), size: 13, live: true),
        const SizedBox(height: 14),
      ],
    );

    return Glow(
      child: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(22, 4, 22, 0),
              child: LayoutBuilder(
                builder: (context, box) {
                  // Landscape, or very large text: everything scrolls, so the
                  // controls never squeeze the list away.
                  final pinned =
                      box.maxHeight >=
                      492 +
                          (onNearby != null ? 72 : 0) +
                          (over ? 72 : 0) +
                          MediaQuery.textScalerOf(context).scale(200);
                  final list = CustomScrollView(
                    slivers: [
                      SliverToBoxAdapter(child: head),
                      SliverList.builder(
                        itemCount: files.length,
                        itemBuilder: (_, i) => row(i),
                      ),
                      if (!pinned) SliverToBoxAdapter(child: controls),
                    ],
                  );
                  return pinned
                      ? Column(
                          children: [
                            Expanded(child: list),
                            controls,
                          ],
                        )
                      : list;
                },
              ),
            ),
          ),
        ),
      ),
    );
  }

  String _expires(int days) =>
      linkExpiryLabel(DateTime.now().add(Duration(days: days)));

  String _line({required bool over, required bool sellable}) {
    final count = _countText(files);
    if (measuring) return '$count. Checking the size…';
    if (!over) return '$count. Encrypted on this phone first.';
    return _overLimitText(
      files: files,
      total: _total,
      tier: tier,
      canBuy: canBuy,
      sellable: sellable,
    );
  }
}

/// One card, or a fan of the first three.
class _ReadyArt extends StatelessWidget {
  const _ReadyArt({required this.files});

  final List<File> files;

  @override
  Widget build(BuildContext context) {
    Widget card(File file, double size) {
      final (kind, image) = _fileArt(file);
      return ParcelCard(kind, image: image, size: Look.fit(context, size));
    }

    if (files.length == 1) return card(files.single, 176);
    final width = Look.fit(context, 330);
    return SizedBox(
      width: width,
      height: Look.fit(context, 166),
      child: Stack(
        children: [
          for (final (file, x, turn) in [
            (files[0], -1.0, -.19),
            if (files.length > 2) (files[2], 1.0, .19),
          ])
            Align(
              alignment: Alignment(files.length == 2 ? -.6 : x, .6),
              child: Transform.rotate(angle: turn, child: card(file, 132)),
            ),
          Align(
            alignment: Alignment(files.length == 2 ? .5 : 0, 0),
            child: card(files[1], 156),
          ),
        ],
      ),
    );
  }
}

class _MobileFileRow extends StatelessWidget {
  const _MobileFileRow({
    required this.file,
    required this.size,
    required this.onRemove,
  });

  final File file;
  final int? size;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final name = _fileBaseName(file.path);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Panel(
        padding: const EdgeInsets.fromLTRB(12, 5, 6, 5),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 50),
          child: Row(
            children: [
              Sticker(
                _isFolder(file)
                    ? StickerArt.folder
                    : ParcelKind.of(name).sticker,
                36,
              ),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Look.text(15, weight: FontWeight.w600),
                    ),
                    if (size case final bytes?)
                      Body(_sizeLabel(bytes), size: 13),
                  ],
                ),
              ),
              if (onRemove != null)
                IconTile(
                  Icons.close_rounded,
                  tooltip: 'Remove $name',
                  bare: true,
                  onPressed: onRemove,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MobileDaysOption extends StatelessWidget {
  const _MobileDaysOption({
    required this.days,
    required this.selected,
    required this.locked,
    required this.onTap,
  });

  final int days;
  final bool selected;
  final bool locked;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final label = SharingPolicy.expiryLabel(days);
    final ends = DateTime.now().add(Duration(days: days));
    return Semantics(
      selected: selected,
      inMutuallyExclusiveGroup: true,
      button: true,
      label: locked ? '$label, needs Odin Pro' : label,
      onTap: onTap,
      excludeSemantics: true,
      child: Press(
        child: Stack(
          clipBehavior: Clip.none,
          fit: StackFit.passthrough,
          children: [
            Panel(
              padding: EdgeInsets.zero,
              selected: selected,
              child: InkWell(
                customBorder: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(26),
                ),
                onTap: onTap,
                child: Container(
                  constraints: const BoxConstraints(minHeight: 66),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 10,
                  ),
                  alignment: Alignment.center,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        label,
                        textAlign: TextAlign.center,
                        style: Look.text(
                          15,
                          weight: FontWeight.w700,
                          height: 1.2,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Body(
                        days == 1
                            ? 'Tomorrow'
                            : DateFormat('MMM d').format(ends),
                        size: 12,
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (locked) const Positioned(right: 8, top: -9, child: _ProTag()),
          ],
        ),
      ),
    );
  }
}

class _ProTag extends StatelessWidget {
  const _ProTag();

  @override
  Widget build(BuildContext context) => Transform.rotate(
    angle: .087,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        gradient: const LinearGradient(
          colors: [Look.mainButton, Color(0xFFBF477E)],
        ),
      ),
      child: Text(
        'Pro',
        style: Look.text(11, weight: FontWeight.w800, height: 1.3),
      ),
    ),
  );
}

/// How the files compare with the limits, to scale.
class _LimitGauge extends StatelessWidget {
  const _LimitGauge({
    required this.total,
    required this.tier,
    required this.sellable,
  });

  final int total;
  final SharingTier tier;

  /// Pro is an option here, so its limit is on the scale.
  final bool sellable;

  @override
  Widget build(BuildContext context) {
    final top = math.max(
      sellable ? SharingPolicy.month.maxBytes : tier.maxBytes,
      total,
    );
    final mine = total / top, limit = tier.maxBytes / top;
    return Semantics(
      label:
          'Your files are ${_sizeLabel(total)}. '
          '${tier.isPaid ? 'Odin Pro' : 'Free'} sends up to ${tier.maxLabel}.',
      excludeSemantics: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 30,
            child: LayoutBuilder(
              builder: (_, box) => Stack(
                alignment: Alignment.centerLeft,
                children: [
                  Container(
                    height: 18,
                    decoration: BoxDecoration(
                      color: const Color(0x24FFFFFF),
                      borderRadius: BorderRadius.circular(9),
                    ),
                  ),
                  TweenAnimationBuilder<double>(
                    tween: Tween(begin: limit, end: mine),
                    duration: Look.calm(context)
                        ? Duration.zero
                        : const Duration(milliseconds: 700),
                    curve: Look.easeOut,
                    builder: (_, v, _) => Container(
                      width: box.maxWidth * v,
                      height: 18,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(9),
                        gradient: const LinearGradient(
                          colors: [Look.main, Look.third],
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    left: box.maxWidth * limit - 1.5,
                    top: 0,
                    bottom: 0,
                    child: Container(
                      width: 3,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 4),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            children: [
              Body(
                '${tier.maxLabel} ${tier.isPaid ? 'Pro' : 'free'}',
                size: 13,
              ),
              Body(
                'yours is ${_sizeLabel(total)}',
                strong: _sizeLabel(total),
                size: 13,
              ),
              if (sellable && !tier.isPaid)
                Body('${SharingPolicy.month.maxLabel} Pro', size: 13),
            ],
          ),
        ],
      ),
    );
  }
}

// ── Sending ──────────────────────────────────────────────────────────────────

class _MobileSending extends StatelessWidget {
  const _MobileSending();

  @override
  Widget build(BuildContext context) {
    final notifier = Provider.of<OdinNotifier>(context);
    final files = notifier.selectedFiles;
    final turnIn = notifier.uploadTurnIn;
    if (turnIn != null) {
      return _waiting(context, turnIn, keepsSending: notifier.keepsSending);
    }
    if (notifier.uploadPhase == UploadPhase.preparing || files.isEmpty) {
      return _packing(context, files);
    }
    final (kind, image) = _filesArt(files);
    final total = notifier.transferTotal;
    final finishing = notifier.uploadPhase == UploadPhase.finishing;
    final (left, speed) = splitStats(notifier.transferStats);
    return TransferPage(
      name: _filesName(files),
      kind: kind,
      image: image,
      progress: notifier.progress,
      percent: notifier.progressPercentage,
      headline: finishing
          ? uploadPhaseText(notifier.uploadPhase)
          : left ?? uploadPhaseText(notifier.uploadPhase),
      detail: total <= 0
          ? null
          : [
              '${formatBytes(notifier.transferDone, 0)} of '
                  '${formatBytes(total, 0)}',
              if (!finishing) ?speed,
            ].join(' · '),
      label: 'Upload progress',
      phase: uploadPhaseText(notifier.uploadPhase),
      warning: !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS
          ? notifier.keepsSending
                ? 'You can leave, it keeps sending'
                : 'Keep Odin open until it’s done'
          : null,
      onBack: () => _leave(context),
      onCancel: () => _confirmCancel(context),
    );
  }

  Widget _waiting(
    BuildContext context,
    Duration turnIn, {
    required bool keepsSending,
  }) {
    final keepOpen =
        !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS && !keepsSending;
    return LookPage(
      leading: IconTile.back(onPressed: () => _leave(context)),
      children: [
        const Spacer(),
        Center(
          child: Sticker(
            StickerArt.clock,
            Look.fit(context, 176),
            angle: -6,
            float: true,
          ),
        ),
        const Spacer(),
        const SizedBox(height: 20),
        BigTitle(_turnText(turnIn), size: Look.fit(context, 42)),
        const SizedBox(height: 10),
        Body(
          'Several people on this network are sending right now. '
          'Odin sends yours by itself when it’s your turn.'
          '${keepOpen ? ' Keep Odin open until then.' : ''}',
          live: true,
        ),
        const SizedBox(height: 28),
        BigButton(
          'Cancel',
          kind: ButtonKind.soft,
          onPressed: () => _confirmCancel(context),
        ),
      ],
    );
  }

  Widget _packing(BuildContext context, List<File> files) {
    final many = files.length > 1;
    final folder = files.length == 1 && _isFolder(files.single);
    return LookPage(
      leading: IconTile.back(onPressed: () => _leave(context)),
      children: [
        const Spacer(),
        SizedBox(
          height: Look.fit(context, 290),
          child: Stack(
            alignment: Alignment.center,
            clipBehavior: Clip.none,
            children: [
              Align(
                alignment: const Alignment(0, .8),
                child: Sticker(StickerArt.box, Look.fit(context, 172)),
              ),
              for (final (i, (art, x, angle)) in const [
                (StickerArt.photo, -.62, -15.0),
                (StickerArt.doc, 0.0, -5.0),
                (StickerArt.film, .62, 13.0),
              ].indexed)
                Align(
                  alignment: Alignment(x, i == 1 ? -1 : -.62),
                  child: Enter(
                    order: i,
                    slap: 1.5,
                    child: Sticker(
                      art,
                      60,
                      angle: angle,
                      float: true,
                      phase: i * .33,
                    ),
                  ),
                ),
            ],
          ),
        ),
        const Spacer(),
        const SizedBox(height: 20),
        BigTitle('Packing your files', size: Look.fit(context, 42), live: true),
        const SizedBox(height: 10),
        Body(
          'Encrypting them on this phone. '
          '${many
              ? 'They go as one ZIP, and the link'
              : folder
              ? 'It goes as one ZIP, and the link'
              : 'The link'} lasts '
          '${_linkLife()}.',
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(60, 20, 60, 28),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: const LinearProgressIndicator(
              minHeight: 8,
              color: Look.main,
              backgroundColor: Color(0x33FFFFFF),
              semanticsLabel: 'Upload progress',
            ),
          ),
        ),
        BigButton(
          'Cancel',
          kind: ButtonKind.soft,
          onPressed: () => _confirmCancel(context),
        ),
      ],
    );
  }
}

// ── Sent ─────────────────────────────────────────────────────────────────────

class _MobileSent extends StatelessWidget {
  const _MobileSent();

  @override
  Widget build(BuildContext context) {
    final notifier = Provider.of<OdinNotifier>(context);
    final files = notifier.selectedFiles;
    final result = notifier.uploadResult!;
    final closed = notifier.pendingItems.any(
      (u) => u.id == result.code.id && isLinkClosed(u),
    );
    return ExpiryClock(
      builder: (context) {
        final now = DateTime.now();
        final ended = !result.expiresAt.isAfter(now);
        return LookPage(
          full: true,
          overlay: const Confetti(),
          leading: IconTile.close(onPressed: () => _leave(context)),
          trailing: PillButton('Done', onPressed: () => _leave(context)),
          children: [
            const SizedBox(height: 4),
            const BigTitle('Your link is ready', live: true),
            const Spacer(),
            const SizedBox(height: 28),
            LinkTicket(
              result: result,
              name: files.isEmpty ? 'Your files' : _filesName(files),
              bytes: notifier.selectedFilesSize,
              now: now,
              stickers: const [
                Positioned(
                  left: -14,
                  top: -20,
                  child: Enter(
                    order: 4,
                    slap: 1.7,
                    child: Sticker(StickerArt.photo, 60, angle: -14),
                  ),
                ),
                Positioned(
                  right: -14,
                  top: 34,
                  child: Enter(
                    order: 6,
                    slap: 1.7,
                    child: Sticker(StickerArt.film, 58, angle: 13),
                  ),
                ),
                Positioned(
                  left: -12,
                  bottom: 100,
                  child: Enter(
                    order: 8,
                    slap: 1.7,
                    child: Sticker(StickerArt.heart, 46, angle: -10),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            LinkSeen(result.code.id),
            const SizedBox(height: 14),
            const Spacer(),
            if (!closed && !ended) LinkButtons(result),
            BigButton(
              'Send more files',
              kind: ButtonKind.quiet,
              onPressed: () => locator<AppRouter>().pop(),
            ),
          ],
        );
      },
    );
  }
}

// ── Not sent ─────────────────────────────────────────────────────────────────

class _MobileNotSent extends StatelessWidget {
  const _MobileNotSent({required this.onPickAgain, required this.onEdit});

  /// Choose other files, then back to "Ready to send".
  final VoidCallback onPickAgain;

  /// Back to "Ready to send" with the same files.
  final VoidCallback onEdit;

  @override
  Widget build(BuildContext context) {
    final notifier = Provider.of<OdinNotifier>(context);
    final failure = notifier.uploadFailure;
    final reason = failure?.reason;
    final percent = notifier.progressPercentage;
    final canRetry = uploadCanRetry(failure);
    final tooBig = reason == core.OdinFailureReason.tooLarge;
    final limited = reason == core.OdinFailureReason.dailyLimit;
    final single = notifier.selectedFiles.length == 1;
    final overMax = notifier.selectedFilesSize > SharingPolicy.month.maxBytes;
    final offerPro = ((tooBig && !overMax) || limited) && _canBuyPro();
    final gone =
        reason == core.OdinFailureReason.sourceMissing ||
        reason == core.OdinFailureReason.invalidRequest ||
        reason == core.OdinFailureReason.sourceChanged;
    final message = uploadFailureMessage(
      failure,
      percent: percent,
      bytes: notifier.selectedFilesSize,
      single: single,
      resumable: notifier.uploadSaved,
    );
    final offline = message.startsWith('Lost connection');

    final (String title, Widget art) = switch (reason) {
      _ when limited => ('This network is done for today', const _Asleep()),
      _ when tooBig => (
        uploadFailureTitle(failure, bytes: notifier.selectedFilesSize),
        Sticker(StickerArt.box, Look.fit(context, 210), angle: -5, float: true),
      ),
      core.OdinFailureReason.sourceMissing => (
        'That file vanished',
        const _Vanished(),
      ),
      _ when gone => (uploadFailureTitle(failure), const _Vanished()),
      _ when offline => ('We got cut off', const Unplugged()),
      _ => (
        uploadFailureTitle(failure),
        Sticker(
          StickerArt.clock,
          Look.fit(context, 170),
          angle: -6,
          float: true,
        ),
      ),
    };

    void home() => _leave(context);
    var first = true;
    BigButton action(String label, VoidCallback onPressed) {
      final kind = first ? ButtonKind.primary : ButtonKind.soft;
      first = false;
      return BigButton(label, kind: kind, onPressed: onPressed);
    }

    return OopsPage(
      art: art,
      title: title,
      body: message,
      strong: percent > 0 && message.contains('saved at')
          ? 'saved at $percent%'
          : limited
          ? 'mobile data'
          : null,
      onBack: home,
      actions: [
        if (offerPro)
          action(
            limited ? 'Keep going with Odin Pro' : 'See Odin Pro',
            () async {
              final bought = await showPaywall(
                context,
                neededBytes: tooBig ? notifier.selectedFilesSize : null,
              );
              if (bought && notifier.apiStatus == ApiStatus.failed) {
                unawaited(notifier.retryUpload());
              }
            },
          ),
        if (tooBig)
          action(
            !single
                ? 'Choose fewer files'
                : _isFolder(notifier.selectedFiles.single)
                ? 'Pick another folder'
                : 'Pick another file',
            single ? onPickAgain : onEdit,
          ),
        if (reason == core.OdinFailureReason.oneDownloadUnavailable)
          action('Back to ready', onEdit),
        if (gone) action('Pick it again', onPickAgain),
        if (canRetry)
          action(limited ? 'I switched, try again' : 'Try again', () {
            // A second tap before the screen changes must not start twice.
            if (notifier.apiStatus != ApiStatus.failed) return;
            unawaited(notifier.retryUpload());
          }),
        action('Back to home', home),
      ],
    );
  }
}

class _Vanished extends StatelessWidget {
  const _Vanished();

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 220,
    height: Look.fit(context, 190),
    child: Stack(
      alignment: Alignment.center,
      children: [
        Sticker(
          StickerArt.ghost,
          Look.fit(context, 176),
          angle: -4,
          float: true,
        ),
        const Align(
          alignment: Alignment(.95, .85),
          child: Sticker(StickerArt.doc, 56, angle: 16, float: true, phase: .5),
        ),
      ],
    ),
  );
}

/// The parcel naps on the moon until tomorrow.
class _Asleep extends StatelessWidget {
  const _Asleep();

  @override
  Widget build(BuildContext context) {
    final size = Look.fit(context, 190);
    return ExcludeSemantics(
      child: SizedBox(
        width: size + 70,
        height: size + 34,
        child: Stack(
          alignment: Alignment.topCenter,
          children: [
            Sticker(StickerArt.moon, size),
            Align(
              alignment: const Alignment(-.05, 1),
              child: Sticker(StickerArt.box, size * .5, angle: -8, float: true),
            ),
            for (final phase in const [0.0, .5])
              Align(
                alignment: const Alignment(.72, -.35),
                child: Loop(
                  period: const Duration(milliseconds: 3200),
                  reverse: false,
                  phase: phase,
                  child: Text('z', style: Look.title(24)),
                  builder: (_, t, child) => Opacity(
                    opacity: (t < .3 ? t / .3 : (1 - t) / .7).clamp(0, 1),
                    child: Transform.translate(
                      offset: Offset(18 * t, -38 * t),
                      child: Transform.scale(scale: .7 + .5 * t, child: child),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
