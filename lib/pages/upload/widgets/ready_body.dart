part of '../view.dart';

/// Bytes in [file]; a folder is walked. Null when it can't be read (the
/// upload reports that itself).
Future<int?> _sizeOf(File file) async {
  try {
    if (FileSystemEntity.typeSync(file.path) !=
        FileSystemEntityType.directory) {
      return file.lengthSync(); // One stat, cheaper than an async round trip.
    }
    var total = 0;
    await for (final e in Directory(
      file.path,
    ).list(recursive: true, followLinks: false)) {
      if (e is File) total += await e.length();
    }
    return total;
  } on Object {
    return null;
  }
}

String _sizeLabel(int bytes) => formatBytes(bytes, bytes < 1 << 30 ? 0 : 1);

/// "Ready to send": what goes, how long the link lasts, and Send. Nothing
/// leaves the device before [onSend].
class _ReadyBody extends StatelessWidget {
  const _ReadyBody({
    required this.color,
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
    required this.onCancel,
  });

  final OColor color;
  final List<File> files;

  /// Path to bytes, for the files measured so far.
  final Map<String, int> sizes;
  final bool measuring;
  final int days;
  final SharingTier tier;

  /// True when this device can sell a bigger plan.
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
  final VoidCallback onCancel;

  int get _total => files.fold(0, (sum, f) => sum + (sizes[f.path] ?? 0));

  @override
  Widget build(BuildContext context) {
    final over = _total > tier.maxBytes;
    // Never sell Pro for files that Pro can't send either.
    final sellable = canBuy && _total <= SharingPolicy.month.maxBytes;
    final muted = GoogleFonts.inter(
      color: color.secondaryOnBackground,
      fontSize: 13,
      height: 1.4,
    );
    final count = files.length == 1 ? '1 file' : '${files.length} files';

    final header = Row(
      children: [
        TextButton(
          onPressed: busy ? null : onCancel,
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 48),
            padding: const EdgeInsets.only(right: 16),
            foregroundColor: color.secondaryOnBackground,
          ),
          child: Text(
            'Cancel',
            style: GoogleFonts.inter(fontSize: 15, fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
    final title = Semantics(
      header: true,
      child: Text(
        'Ready to send',
        style: GoogleFonts.inter(
          color: color.secondary,
          fontSize: 28,
          fontWeight: FontWeight.w900,
          letterSpacing: -0.3,
        ),
      ),
    );

    final addMore = Align(
      alignment: Alignment.centerLeft,
      child: TextButton.icon(
        onPressed: busy ? null : onAdd,
        style: TextButton.styleFrom(
          minimumSize: const Size(48, 48),
          padding: const EdgeInsets.only(right: 16),
          foregroundColor: color.primaryText,
        ),
        icon: const Icon(Icons.add_rounded, size: 20),
        label: Text(
          'Add more',
          style: GoogleFonts.inter(fontSize: 15, fontWeight: FontWeight.w600),
        ),
      ),
    );

    Widget row(BuildContext context, int i) => _FileRow(
      color: color,
      file: files[i],
      size: sizes[files[i].path],
      onRemove: files.length == 1 || busy ? null : () => onRemove(files[i]),
    );

    final controls = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(height: 12),
        if (canBuy || tier.isPaid) ...[
          Text(
            'How long should the link last?',
            style: GoogleFonts.inter(
              color: color.secondary,
              fontSize: 15,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 10),
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final d in SharingPolicy.allExpiryDays) ...[
                  if (d != SharingPolicy.allExpiryDays.first)
                    const SizedBox(width: 8),
                  Expanded(
                    child: _DaysOption(
                      color: color,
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
        DesktopSendExtras(
          color: color,
          from: from,
          note: note,
          once: once,
          oneDownloadAvailable: oneDownloadAvailable,
          enabled: !busy,
          onEditDetails: onEditDetails,
          onToggleOnce: onToggleOnce,
        ),
        const SizedBox(height: 8),
        Semantics(
          liveRegion: true,
          child: Text(
            measuring
                ? '$count. Checking the size…'
                : over
                ? "That's ${_sizeLabel(_total)}. "
                      '${tier.isPaid ? 'Odin Pro' : 'Free'} sends up to '
                      '${tier.maxLabel}.'
                      '${canBuy && !sellable ? ' Odin Pro sends up to '
                                '${SharingPolicy.month.maxLabel}.' : ''}'
                      '${sellable ? '' : ' Remove some files to send the rest.'}'
                : '$count${_total > 0 ? ', ${_sizeLabel(_total)}' : ''}. '
                      'Encrypted on this device first.',
            textAlign: TextAlign.center,
            style: over && !measuring
                ? muted.copyWith(color: color.secondary)
                : muted,
          ),
        ),
        const SizedBox(height: 12),
        ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 56),
          child: ElevatedButton(
            onPressed: busy || measuring || (over && !sellable) ? null : onSend,
            style: ElevatedButton.styleFrom(
              backgroundColor: color.primary,
              foregroundColor: Colors.white,
              disabledBackgroundColor: color.primary.withValues(alpha: 0.4),
              disabledForegroundColor: Colors.white.withValues(alpha: 0.7),
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
            ),
            child: busy
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                      semanticsLabel: 'Working',
                    ),
                  )
                : Text(
                    over && sellable ? 'Send with Odin Pro' : 'Send',
                    style: GoogleFonts.inter(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
          ),
        ),
        const SizedBox(height: 16),
      ],
    );

    return SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: LayoutBuilder(
              builder: (context, box) {
                // Landscape, or very large text: everything scrolls, so the
                // controls never squeeze the list away.
                final pinned =
                    box.maxHeight >=
                    476 + MediaQuery.textScalerOf(context).scale(200);
                return CustomScrollView(
                  slivers: [
                    SliverToBoxAdapter(child: header),
                    SliverToBoxAdapter(child: title),
                    const SliverToBoxAdapter(child: SizedBox(height: 16)),
                    if (pinned)
                      SliverFillRemaining(
                        child: Column(
                          children: [
                            Expanded(
                              child: ListView.builder(
                                padding: EdgeInsets.zero,
                                itemCount: files.length + 1,
                                itemBuilder: (context, i) => i == files.length
                                    ? addMore
                                    : row(context, i),
                              ),
                            ),
                            controls,
                          ],
                        ),
                      )
                    else ...[
                      SliverList.builder(
                        itemCount: files.length,
                        itemBuilder: row,
                      ),
                      SliverToBoxAdapter(child: addMore),
                      SliverToBoxAdapter(child: controls),
                    ],
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _FileRow extends StatelessWidget {
  const _FileRow({
    required this.color,
    required this.file,
    required this.size,
    required this.onRemove,
  });

  final OColor color;
  final File file;
  final int? size;

  /// Null: this file can't be removed.
  final VoidCallback? onRemove;

  static final _image = RegExp(
    r'\.(jpe?g|png|gif|webp|bmp|heic|heif)$',
    caseSensitive: false,
  );
  static final _video = RegExp(
    r'\.(mov|mp4|m4v|mkv|webm|avi|3gp)$',
    caseSensitive: false,
  );

  @override
  Widget build(BuildContext context) {
    final name = _fileBaseName(file.path);
    final bytes = size;
    final icon = ColoredBox(
      color: color.background,
      child: Icon(
        _video.hasMatch(name)
            ? Icons.movie_outlined
            : _image.hasMatch(name)
            ? Icons.image_outlined
            : Icons.insert_drive_file_outlined,
        size: 20,
        color: color.secondaryOnBackground,
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        constraints: const BoxConstraints(minHeight: 60),
        padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
        decoration: BoxDecoration(
          color: color.cardOnBackground,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            ExcludeSemantics(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: SizedBox.square(
                  dimension: 44,
                  child: _image.hasMatch(name)
                      ? Image.file(
                          file,
                          fit: BoxFit.cover,
                          // A thumbnail, not a full decode of a 48 MP photo.
                          cacheWidth: 132,
                          errorBuilder: (_, _, _) => icon,
                        )
                      : icon,
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: GoogleFonts.inter(
                      color: color.secondary,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (bytes != null)
                    Text(
                      _sizeLabel(bytes),
                      style: GoogleFonts.inter(
                        color: color.secondaryOnBackground,
                        fontSize: 13,
                      ),
                    ),
                ],
              ),
            ),
            if (onRemove != null)
              IconButton(
                onPressed: onRemove,
                tooltip: 'Remove $name',
                style: IconButton.styleFrom(minimumSize: const Size(48, 48)),
                icon: Icon(
                  Icons.close_rounded,
                  size: 20,
                  color: color.secondaryOnBackground,
                ),
              )
            else
              const SizedBox(width: 8),
          ],
        ),
      ),
    );
  }
}

class _DaysOption extends StatelessWidget {
  const _DaysOption({
    required this.color,
    required this.days,
    required this.selected,
    required this.locked,
    required this.onTap,
  });

  final OColor color;
  final int days;
  final bool selected;
  final bool locked;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final label = SharingPolicy.expiryLabel(days);
    return Semantics(
      selected: selected,
      inMutuallyExclusiveGroup: true,
      button: true,
      label: locked ? '$label, needs Odin Pro' : label,
      onTap: onTap,
      excludeSemantics: true,
      child: Material(
        color: selected ? color.cardOnBackground : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: selected ? color.primary : color.borderSubtleOnBackground,
            width: selected ? 2 : 1,
          ),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 56),
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
            alignment: Alignment.center,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  textAlign: TextAlign.center,
                  style: GoogleFonts.inter(
                    color: color.secondary,
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (locked)
                  Text(
                    'Pro',
                    style: GoogleFonts.inter(
                      color: color.primaryText,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
