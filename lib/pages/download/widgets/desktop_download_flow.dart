part of '../view.dart';

// ── Desktop: scaled card + the same link-or-code field as mobile ────────────

class _DesktopDownloadBody extends StatefulWidget {
  const _DesktopDownloadBody({
    super.key,
    required this.color,
    this.initialCode,
  });

  final OColor color;
  final String? initialCode;

  @override
  State<_DesktopDownloadBody> createState() => _DesktopDownloadBodyState();
}

class _DesktopDownloadBodyState extends State<_DesktopDownloadBody>
    with _ReceiveLogic {
  OColor get color => widget.color;

  @override
  String? get initialCode => widget.initialCode;

  static const double _kInputW = 520;

  @override
  void initState() {
    super.initState();
    initReceive();
  }

  @override
  void dispose() {
    disposeReceive();
    super.dispose();
  }

  Future<void> _back(OdinNotifier n) async {
    if (n.apiStatus == ApiStatus.loading &&
        !await stopDownloadAfterConfirm(context, n)) {
      return;
    }
    if (mounted) locator<AppRouter>().pop();
  }

  @override
  Widget build(BuildContext context) {
    final notifier = Provider.of<OdinNotifier>(context);
    final miniStatus = notifier.miniApiStatus;
    final apiStatus = notifier.apiStatus;

    if (notifier.downloadResult != null) {
      return _DesktopDownloadSuccessCard(color: color);
    }

    const tokenRowWidth = _kInputW;

    return desktopClampedTextScale(
      context,
      child: Center(
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 24.toAutoScaledWidth),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
            child: Container(
              width: 1040.toAutoScaledWidth,
              height: 688.toAutoScaledHeight,
              decoration: BoxDecoration(
                color: color.cardOnBackground,
                borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
                border: Border.all(color: color.borderSubtleOnBackground),
              ),
              child: Stack(
                children: [
                  Positioned(
                    top: 4.toAutoScaledHeight,
                    left: 19.toAutoScaledWidth,
                    child: _DesktopCardBackLink(
                      color: color,
                      onBack: () => _back(notifier),
                    ),
                  ),
                  Positioned.fill(
                    child: Padding(
                      padding: EdgeInsets.only(top: 44.toAutoScaledHeight),
                      child: Column(
                        children: [
                          Expanded(
                            child: SingleChildScrollView(
                              padding: EdgeInsets.symmetric(
                                horizontal: 60.toAutoScaledWidth,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  SizedBox(height: 28.toAutoScaledHeight),
                                  Text(
                                    'Receive files',
                                    style: color.textStyle(
                                      color: color.secondary,
                                      fontSize: 48.toAutoScaledFont,
                                      fontWeight: FontWeight.w900,
                                      height: 1.1,
                                      letterSpacing: -0.4,
                                    ),
                                  ),
                                  SizedBox(height: 16.toAutoScaledHeight),
                                  ConstrainedBox(
                                    constraints: BoxConstraints(
                                      maxWidth: 640.toAutoScaledWidth,
                                    ),
                                    child: Text(
                                      'Paste the link, or type the 5 words '
                                      'someone sent you. The file is '
                                      'decrypted on this device.',
                                      style: color.textStyle(
                                        color: color.secondaryOnBackground,
                                        fontSize: 22.toAutoScaledFont,
                                        fontWeight: FontWeight.w400,
                                        height: 1.45,
                                      ),
                                    ),
                                  ),
                                  SizedBox(height: 36.toAutoScaledHeight),
                                  if (!hideInput(notifier)) ...[
                                    SizedBox(
                                      width: tokenRowWidth,
                                      child: _CodeInput(
                                        color: color,
                                        controller: controller,
                                        focusNode: focusNode,
                                        miniStatus: miniStatus,
                                        enabled: apiStatus != ApiStatus.loading,
                                        fontSize: 18,
                                        onChanged: onInputChanged,
                                        onSubmitted: (_) => submit(),
                                        onPaste: paste,
                                      ),
                                    ),
                                    SizedBox(
                                      width: tokenRowWidth,
                                      child: helper(color, notifier),
                                    ),
                                  ] else if (miniStatus == ApiStatus.loading)
                                    helper(color, notifier),
                                  if (miniStatus == ApiStatus.success &&
                                      notifier.fileInfo != null) ...[
                                    SizedBox(height: 16.toAutoScaledHeight),
                                    SizedBox(
                                      width: tokenRowWidth,
                                      child: _ReadyCard(
                                        color: color,
                                        info: notifier.fileInfo!,
                                      ),
                                    ),
                                    changeLink(color, notifier),
                                    ReportButton(color: color, fontSize: 16),
                                  ],
                                  SizedBox(height: 16.toAutoScaledHeight),
                                  if (apiStatus == ApiStatus.loading) ...[
                                    SizedBox(
                                      width: tokenRowWidth,
                                      child: _ReceiveProgress(
                                        color: color,
                                        notifier: notifier,
                                        onCancel: () =>
                                            stopDownloadAfterConfirm(
                                              context,
                                              notifier,
                                            ),
                                      ),
                                    ),
                                    SizedBox(height: 12.toAutoScaledHeight),
                                  ],
                                  if (miniStatus == ApiStatus.success &&
                                      notifier.fileInfo != null &&
                                      notifier.fileInfo!.once) ...[
                                    Text(
                                      'This link works for one download.',
                                      style: color.textStyle(
                                        color: color.secondaryOnBackground,
                                        fontSize: 14.toAutoScaledFont,
                                      ),
                                    ),
                                    SizedBox(height: 8.toAutoScaledHeight),
                                  ],
                                  SizedBox(
                                    width: tokenRowWidth,
                                    child:
                                        notifier.downloadFailure?.reason ==
                                            core.OdinFailureReason.linkUsed
                                        ? SizedBox(
                                            height: 72.toAutoScaledHeight,
                                            child: ElevatedButton(
                                              onPressed: () {
                                                _debounce.dispose();
                                                controller.clear();
                                                notifier
                                                  ..resetDownload()
                                                  ..miniApiStatus =
                                                      ApiStatus.init;
                                                setState(
                                                  () => editingLink = true,
                                                );
                                              },
                                              style: ElevatedButton.styleFrom(
                                                backgroundColor: color
                                                    .secondaryContainerOnBackground,
                                                shape: RoundedRectangleBorder(
                                                  borderRadius:
                                                      BorderRadius.circular(20),
                                                ),
                                                elevation: 0,
                                              ),
                                              child: Text(
                                                downloadButtonLabel(
                                                  notifier.downloadFailure,
                                                ),
                                                style: color.textStyle(
                                                  color: color.secondary,
                                                  fontSize: 24.toAutoScaledFont,
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                            ),
                                          )
                                        : _DownloadButton(
                                            color: color,
                                            notifier: notifier,
                                            height: 72.toAutoScaledHeight,
                                          ),
                                  ),
                                  SizedBox(
                                    width: tokenRowWidth,
                                    child: _DownloadFailureNote(
                                      color: color,
                                      notifier: notifier,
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
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DesktopCardBackLink extends StatelessWidget {
  const _DesktopCardBackLink({required this.color, required this.onBack});

  final OColor color;
  final VoidCallback onBack;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      onPressed: onBack,
      style: ButtonStyle(
        overlayColor: WidgetStateProperty.all(Colors.transparent),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SvgPicture.asset(
            oImage.arrowLeft,
            width: 16.toAutoScaledWidth,
            height: 16.toAutoScaledHeight,
            colorFilter: ColorFilter.mode(
              color.secondaryOnBackground,
              BlendMode.srcIn,
            ),
          ),
          SizedBox(width: 16.toAutoScaledWidth),
          Text(
            'Back',
            style: color.textStyle(
              color: color.secondaryOnBackground,
              fontSize: 24.toAutoScaledFont,
              fontWeight: FontWeight.w500,
              height: 1.2,
            ),
          ),
        ],
      ),
    );
  }
}

class _DesktopDownloadSuccessCard extends StatefulWidget {
  const _DesktopDownloadSuccessCard({required this.color});

  final OColor color;

  @override
  State<_DesktopDownloadSuccessCard> createState() =>
      _DesktopDownloadSuccessCardState();
}

class _DesktopDownloadSuccessCardState
    extends State<_DesktopDownloadSuccessCard> {
  OColor get color => widget.color;

  String _subtitle(core.DownloadResult r) =>
      downloadSavedSubtitle(r, defaultTargetPlatform);

  void _savedAtNote(core.DownloadResult success) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text("Couldn't open it. Saved at ${success.path}")),
    );
  }

  Future<void> _openFile(core.DownloadResult success) async {
    try {
      final published = await OdinNotifier.openPublishedDownload(
        success.path,
        extracted: success.extracted,
      );
      if (published != null) {
        if (published.isNotEmpty) _savedAtNote(success);
        return;
      }
      final result = await OpenFilex.open(success.path);
      if (result.type != ResultType.done) _savedAtNote(success);
    } on Object {
      _savedAtNote(success);
    }
  }

  Future<void> _showInFolder(core.DownloadResult success) async {
    final path = success.path;
    try {
      final ProcessResult r;
      if (Platform.isMacOS) {
        r = await Process.run('open', ['-R', path]);
      } else if (Platform.isWindows) {
        // Separate args: Dart quotes an arg with spaces, and explorer ignores
        // a quoted "/select,<path>". Explorer exits 1 even on success.
        await Process.run('explorer', ['/select,', path]);
        return;
      } else {
        r = await Process.run('xdg-open', [File(path).parent.path]);
      }
      if (r.exitCode != 0) _savedAtNote(success);
    } on Object {
      _savedAtNote(success);
    }
  }

  @override
  Widget build(BuildContext context) {
    final success = Provider.of<OdinNotifier>(context).downloadResult;

    return desktopClampedTextScale(
      context,
      child: Center(
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 24.toAutoScaledWidth),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
            child: Container(
              width: 1040.toAutoScaledWidth,
              height: 688.toAutoScaledHeight,
              decoration: BoxDecoration(
                color: color.cardOnBackground,
                borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
                border: Border.all(color: color.borderSubtleOnBackground),
              ),
              child: Stack(
                children: [
                  Positioned(
                    top: 4.toAutoScaledHeight,
                    left: 19.toAutoScaledWidth,
                    child: TextButton(
                      onPressed: () => locator<AppRouter>().popUntilRoot(),
                      style: ButtonStyle(
                        overlayColor: WidgetStateProperty.all(
                          Colors.transparent,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SvgPicture.asset(
                            oImage.arrowLeft,
                            width: 16.toAutoScaledWidth,
                            height: 16.toAutoScaledHeight,
                            colorFilter: ColorFilter.mode(
                              color.secondaryOnBackground,
                              BlendMode.srcIn,
                            ),
                          ),
                          SizedBox(width: 16.toAutoScaledWidth),
                          Text(
                            'Back',
                            style: color.textStyle(
                              color: color.secondaryOnBackground,
                              fontSize: 24.toAutoScaledFont,
                              fontWeight: FontWeight.w500,
                              height: 1.2,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      60.toAutoScaledWidth,
                      56.toAutoScaledHeight,
                      60.toAutoScaledWidth,
                      40.toAutoScaledHeight,
                    ),
                    child: Column(
                      children: [
                        const Spacer(),
                        const _SuccessMarkWithDelight(),
                        SizedBox(height: 28.toAutoScaledHeight),
                        Text(
                          'Download complete',
                          textAlign: TextAlign.center,
                          style: color.textStyle(
                            color: color.secondary,
                            fontSize: 36.toAutoScaledFont,
                            fontWeight: FontWeight.w900,
                            letterSpacing: -0.35,
                            height: 1.15,
                          ),
                        ),
                        SizedBox(height: 12.toAutoScaledHeight),
                        Text(
                          success != null
                              ? _subtitle(success)
                              : 'Your files are saved on this device.',
                          textAlign: TextAlign.center,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: color.textStyle(
                            color: color.secondaryOnBackground,
                            fontSize: 20.toAutoScaledFont,
                            fontWeight: FontWeight.w400,
                            height: 1.45,
                          ),
                        ),
                        const Spacer(),
                        if (success != null) ...[
                          SizedBox(
                            width: double.infinity,
                            height: 96.toAutoScaledHeight,
                            child: ElevatedButton(
                              onPressed: () => _openFile(success),
                              style:
                                  ElevatedButton.styleFrom(
                                    backgroundColor: color.primary,
                                    foregroundColor: Colors.white,
                                    elevation: 0,
                                    shadowColor: Colors.transparent,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(
                                        20.toAutoScaledWidth,
                                      ),
                                    ),
                                  ).copyWith(
                                    overlayColor:
                                        WidgetStateProperty.resolveWith((
                                          states,
                                        ) {
                                          if (states.contains(
                                            WidgetState.hovered,
                                          )) {
                                            return Colors.white.withValues(
                                              alpha: 0.14,
                                            );
                                          }
                                          return null;
                                        }),
                                  ),
                              child: Text(
                                success.extracted ? 'Open folder' : 'Open file',
                                style: color.textStyle(
                                  color: Colors.white,
                                  fontSize: 28.toAutoScaledFont,
                                  fontWeight: FontWeight.w800,
                                  height: 1.1,
                                ),
                              ),
                            ),
                          ),
                          SizedBox(height: 12.toAutoScaledHeight),
                          Row(
                            children: [
                              Expanded(
                                child: SizedBox(
                                  height: 76.toAutoScaledHeight,
                                  child: OutlinedButton(
                                    onPressed: () => _showInFolder(success),
                                    style: OutlinedButton.styleFrom(
                                      side: BorderSide(
                                        color: color.borderSubtleOnBackground,
                                      ),
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(
                                          20.toAutoScaledWidth,
                                        ),
                                      ),
                                    ),
                                    child: Text(
                                      'Show in folder',
                                      style: color.textStyle(
                                        color: color.secondaryOnBackground,
                                        fontSize: 20.toAutoScaledFont,
                                        fontWeight: FontWeight.w600,
                                        height: 1.1,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              SizedBox(width: 12.toAutoScaledWidth),
                              Expanded(
                                child: SizedBox(
                                  height: 76.toAutoScaledHeight,
                                  child: OutlinedButton(
                                    onPressed: () => sendSomethingBack(context),
                                    style: OutlinedButton.styleFrom(
                                      side: BorderSide(
                                        color: color.borderSubtleOnBackground,
                                      ),
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(
                                          20.toAutoScaledWidth,
                                        ),
                                      ),
                                    ),
                                    child: Text(
                                      'Send something back',
                                      textAlign: TextAlign.center,
                                      style: color.textStyle(
                                        color: color.secondaryOnBackground,
                                        fontSize: 20.toAutoScaledFont,
                                        fontWeight: FontWeight.w600,
                                        height: 1.1,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              SizedBox(width: 12.toAutoScaledWidth),
                              Expanded(
                                child: SizedBox(
                                  height: 76.toAutoScaledHeight,
                                  child: TextButton(
                                    onPressed: () =>
                                        locator<AppRouter>().popUntilRoot(),
                                    style: TextButton.styleFrom(
                                      shape: RoundedRectangleBorder(
                                        borderRadius: BorderRadius.circular(
                                          20.toAutoScaledWidth,
                                        ),
                                      ),
                                    ),
                                    child: Text(
                                      'Back to home',
                                      style: color.textStyle(
                                        color: color.secondaryOnBackground,
                                        fontSize: 20.toAutoScaledFont,
                                        fontWeight: FontWeight.w600,
                                        height: 1.1,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ] else ...[
                          SizedBox(
                            width: double.infinity,
                            height: 96.toAutoScaledHeight,
                            child: ElevatedButton(
                              onPressed: () =>
                                  locator<AppRouter>().popUntilRoot(),
                              style:
                                  ElevatedButton.styleFrom(
                                    backgroundColor: color.primary,
                                    foregroundColor: Colors.white,
                                    elevation: 0,
                                    shadowColor: Colors.transparent,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(
                                        20.toAutoScaledWidth,
                                      ),
                                    ),
                                  ).copyWith(
                                    overlayColor:
                                        WidgetStateProperty.resolveWith((
                                          states,
                                        ) {
                                          if (states.contains(
                                            WidgetState.hovered,
                                          )) {
                                            return Colors.white.withValues(
                                              alpha: 0.14,
                                            );
                                          }
                                          return null;
                                        }),
                                  ),
                              child: Text(
                                'Back to home',
                                style: color.textStyle(
                                  color: Colors.white,
                                  fontSize: 28.toAutoScaledFont,
                                  fontWeight: FontWeight.w800,
                                  height: 1.1,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  Positioned(
                    top: 4.toAutoScaledHeight,
                    right: 19.toAutoScaledWidth,
                    child: ReportButton(color: color, fontSize: 16),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Subtle entrance.
class _SuccessMarkWithDelight extends StatelessWidget {
  const _SuccessMarkWithDelight();

  @override
  Widget build(BuildContext context) {
    final double side = 220.toAutoScaledWidth;
    final child = Image.asset(
      oImage.success,
      width: side,
      height: 220.toAutoScaledHeight,
      excludeFromSemantics: true,
    );

    if (MediaQuery.disableAnimationsOf(context)) {
      return child;
    }

    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 420),
      curve: Curves.easeOutCubic,
      builder: (context, t, _) {
        return Opacity(
          opacity: t,
          child: Transform.scale(scale: 0.92 + 0.08 * t, child: child),
        );
      },
    );
  }
}
