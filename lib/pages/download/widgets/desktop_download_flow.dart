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

class _DesktopDownloadBodyState extends State<_DesktopDownloadBody> {
  late final TextEditingController _controller;
  late final FocusNode _focusNode;
  final ODebounce _debounce = ODebounce(const Duration(milliseconds: 400));

  OColor get color => widget.color;

  static const double _kInputW = 520;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialCode);
    _focusNode = FocusNode();
    locator<OdinNotifier>().resetDownload();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final n = locator<OdinNotifier>();
      n.apiStatus = ApiStatus.init;
      n.miniApiStatus = ApiStatus.init;
      if (_controller.text.isNotEmpty) {
        n.lookUp(_controller.text);
      } else {
        _focusNode.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _debounce.dispose();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    _debounce.call(() => locator<OdinNotifier>().lookUp(value));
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
                      onBack: () {
                        if (apiStatus == ApiStatus.loading) {
                          notifier.cancelCurrentRequest();
                        }
                        locator<AppRouter>().pop();
                      },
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
                                      'Paste the link or type the code '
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
                                  SizedBox(
                                    width: double.infinity,
                                    child: LayoutBuilder(
                                      builder: (context, constraints) {
                                        final token = SizedBox(
                                          width: tokenRowWidth,
                                          child: _CodeInput(
                                            color: color,
                                            controller: _controller,
                                            focusNode: _focusNode,
                                            miniStatus: miniStatus,
                                            enabled:
                                                apiStatus != ApiStatus.loading,
                                            fontSize: 18,
                                            onChanged: _onChanged,
                                          ),
                                        );
                                        final cta = _DesktopDownloadCta(
                                          color: color,
                                          enabled:
                                              miniStatus == ApiStatus.success,
                                          loading:
                                              apiStatus == ApiStatus.loading,
                                          onPressed: notifier.download,
                                        );
                                        final gap = 32.toAutoScaledWidth;
                                        if (constraints.maxWidth <
                                            tokenRowWidth +
                                                gap +
                                                300.toAutoScaledWidth) {
                                          return Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.center,
                                            children: [
                                              Center(child: token),
                                              SizedBox(
                                                height: 24.toAutoScaledHeight,
                                              ),
                                              Center(child: cta),
                                            ],
                                          );
                                        }
                                        return Row(
                                          mainAxisAlignment:
                                              MainAxisAlignment.center,
                                          crossAxisAlignment:
                                              CrossAxisAlignment.center,
                                          children: [
                                            token,
                                            SizedBox(width: gap),
                                            cta,
                                          ],
                                        );
                                      },
                                    ),
                                  ),
                                  SizedBox(height: 20.toAutoScaledHeight),
                                  if (apiStatus == ApiStatus.loading) ...[
                                    _DesktopDownloadProgress(
                                      color: color,
                                      progress: notifier.progress,
                                      percentage: notifier.progressPercentage,
                                      onCancel: notifier.cancelCurrentRequest,
                                    ),
                                    SizedBox(height: 16.toAutoScaledHeight),
                                  ],
                                  _DesktopCardMetadataLine(
                                    color: color,
                                    miniStatus: miniStatus,
                                    errorMessage: lookupFailureMessage(
                                      notifier.fileInfoFailure,
                                    ),
                                  ),
                                  if (miniStatus == ApiStatus.success)
                                    ReportButton(color: color, fontSize: 16),
                                  if (notifier.downloadFailure != null) ...[
                                    SizedBox(height: 12.toAutoScaledHeight),
                                    Text(
                                      downloadFailureMessage(
                                        notifier.downloadFailure,
                                      ),
                                      style: color.textStyle(
                                        color: color.error,
                                        fontSize: 16.toAutoScaledFont,
                                        fontWeight: FontWeight.w500,
                                        height: 1.4,
                                      ),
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

class _DesktopDownloadCta extends StatelessWidget {
  const _DesktopDownloadCta({
    required this.color,
    required this.enabled,
    required this.loading,
    required this.onPressed,
  });

  final OColor color;
  final bool enabled;
  final bool loading;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final miniOk = enabled;
    return SizedBox(
      width: 300.toAutoScaledWidth,
      height: 96.toAutoScaledHeight,
      child: ElevatedButton(
        onPressed: miniOk && !loading ? onPressed : null,
        style:
            ElevatedButton.styleFrom(
              backgroundColor: color.primary,
              disabledBackgroundColor: color.secondaryContainerOnBackground,
              foregroundColor: Colors.white,
              disabledForegroundColor: color.secondaryOnBackground,
              elevation: 0,
              shadowColor: Colors.transparent,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
              ),
            ).copyWith(
              overlayColor: WidgetStateProperty.resolveWith((states) {
                if (states.contains(WidgetState.hovered) &&
                    miniOk &&
                    !loading) {
                  return Colors.white.withValues(alpha: 0.14);
                }
                if (states.contains(WidgetState.focused) && miniOk) {
                  return Colors.white.withValues(alpha: 0.18);
                }
                return null;
              }),
            ),
        child: loading
            ? SizedBox(
                width: 28.toAutoScaledWidth,
                height: 28.toAutoScaledHeight,
                child: const CircularProgressIndicator(
                  strokeWidth: 2.5,
                  color: Colors.white,
                ),
              )
            : Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Flexible(
                    child: Text(
                      'Download files',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: color.textStyle(
                        color: miniOk
                            ? Colors.white
                            : color.secondaryOnBackground,
                        fontSize: 28.toAutoScaledFont,
                        fontWeight: FontWeight.w800,
                        height: 1.1,
                      ),
                    ),
                  ),
                  SizedBox(width: 12.toAutoScaledWidth),
                  SvgPicture.asset(
                    oImage.cloudDownload,
                    width: 28.toAutoScaledWidth,
                    height: 28.toAutoScaledHeight,
                    colorFilter: ColorFilter.mode(
                      miniOk ? Colors.white : color.secondaryOnBackground,
                      BlendMode.srcIn,
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

class _DesktopDownloadProgress extends StatelessWidget {
  const _DesktopDownloadProgress({
    required this.color,
    required this.progress,
    required this.percentage,
    required this.onCancel,
  });

  final OColor color;
  final double progress;
  final int percentage;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final hasProgress = progress > 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(
              'Downloading',
              style: color.textStyle(
                color: color.secondaryOnBackground,
                fontSize: 14.toAutoScaledFont,
                fontWeight: FontWeight.w500,
                height: 1.4,
              ),
            ),
            const Spacer(),
            if (hasProgress)
              Text(
                '$percentage%',
                style: color.textStyle(
                  color: color.primary,
                  fontSize: 14.toAutoScaledFont,
                  fontWeight: FontWeight.w600,
                  height: 1.4,
                ),
              ),
            TextButton(
              onPressed: onCancel,
              child: Text(
                'Cancel',
                style: color.textStyle(
                  color: color.secondaryOnBackground,
                  fontSize: 14.toAutoScaledFont,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        SizedBox(height: 8.toAutoScaledHeight),
        ClipRRect(
          borderRadius: BorderRadius.circular(4.toAutoScaledWidth),
          child: LinearProgressIndicator(
            value: hasProgress ? progress : null,
            minHeight: 4.toAutoScaledHeight,
            backgroundColor: color.borderSubtleOnBackground,
            valueColor: AlwaysStoppedAnimation(color.primary),
          ),
        ),
      ],
    );
  }
}

class _DesktopCardMetadataLine extends StatelessWidget {
  const _DesktopCardMetadataLine({
    required this.color,
    required this.miniStatus,
    this.errorMessage,
  });

  final OColor color;
  final ApiStatus? miniStatus;
  final String? errorMessage;

  @override
  Widget build(BuildContext context) {
    if (miniStatus == ApiStatus.success) {
      final info = Provider.of<OdinNotifier>(context).fileInfo;
      if (info == null) return SizedBox(height: 24.toAutoScaledHeight);

      final fileCount = info.fileCount;
      final names = info.fileCount == 1
          ? const <String>[]
          : info.files.map((f) => f.path).take(5).toList(growable: false);

      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.check_circle_rounded, color: color.primary, size: 20),
              SizedBox(width: 10.toAutoScaledWidth),
              Expanded(
                child: Text(
                  '${fileInfoSummary(info)} — ready to download',
                  style: color.textStyle(
                    color: color.primary,
                    fontSize: 18.toAutoScaledFont,
                    fontWeight: FontWeight.w600,
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ),
          if (names.isNotEmpty) ...[
            SizedBox(height: 8.toAutoScaledHeight),
            ...names.map(
              (name) => Padding(
                padding: EdgeInsets.only(left: 30.toAutoScaledWidth),
                child: Text(
                  '• $name',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: color.textStyle(
                    color: color.secondaryOnBackground,
                    fontSize: 14.toAutoScaledFont,
                    fontWeight: FontWeight.w400,
                    height: 1.35,
                  ),
                ),
              ),
            ),
            if (fileCount > names.length)
              Padding(
                padding: EdgeInsets.only(left: 30.toAutoScaledWidth),
                child: Text(
                  '+${fileCount - names.length} more',
                  style: color.textStyle(
                    color: color.secondaryOnBackground,
                    fontSize: 14.toAutoScaledFont,
                    fontWeight: FontWeight.w500,
                    height: 1.35,
                  ),
                ),
              ),
          ],
        ],
      );
    }
    if (miniStatus == ApiStatus.failed) {
      return Text(
        errorMessage ?? '',
        style: color.textStyle(
          color: color.error,
          fontSize: 18.toAutoScaledFont,
          fontWeight: FontWeight.w500,
          height: 1.4,
        ),
      );
    }
    return SizedBox(height: 24.toAutoScaledHeight);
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

  String _subtitle(core.DownloadResult r) {
    // Android moves finished downloads into the public Downloads folder.
    final where = r.path.contains('/Download/') ? ' in Downloads' : '';
    if (r.extractionFailed) {
      return "Couldn't unpack the folder, so Odin saved the .zip instead.";
    }
    if (!r.extracted) return 'Saved as ${_basename(r.path)}$where';
    final count = r.info.fileCount;
    return count == 1
        ? 'Extracted 1 file to ${_basename(r.path)}$where'
        : 'Extracted $count files to ${_basename(r.path)}$where';
  }

  Future<void> _openFile(core.DownloadResult success) async {
    final published = await OdinNotifier.openPublishedDownload(
      success.path,
      extracted: success.extracted,
    );
    if (published != null) {
      if (published.isNotEmpty && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Could not open: $published')));
      }
      return;
    }
    await OpenFilex.open(success.path);
  }

  Future<void> _showInFolder(core.DownloadResult success) async {
    final path = success.path;
    if (Platform.isMacOS) {
      await Process.run('open', ['-R', path]);
    } else if (Platform.isWindows) {
      // Separate args: Dart quotes an arg with spaces, and explorer ignores a
      // quoted "/select,<path>".
      await Process.run('explorer', ['/select,', path]);
    } else if (Platform.isLinux) {
      await Process.run('xdg-open', [File(path).parent.path]);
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
                        const _SuccessMarkWithDelight(desktopScale: true),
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
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: color.textStyle(
                            color: color.secondaryOnBackground,
                            fontSize: 20.toAutoScaledFont,
                            fontWeight: FontWeight.w400,
                            height: 1.45,
                          ),
                        ),
                        if (success != null) ...[
                          SizedBox(height: 6.toAutoScaledHeight),
                          Text(
                            success.path,
                            textAlign: TextAlign.center,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: color.textStyle(
                              color: color.secondaryOnBackground.withValues(
                                alpha: 0.6,
                              ),
                              fontSize: 13.toAutoScaledFont,
                              fontWeight: FontWeight.w400,
                              height: 1.3,
                            ),
                          ),
                        ],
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

/// Subtle entrance; [desktopScale] uses auto-scaled dimensions for the card.
class _SuccessMarkWithDelight extends StatelessWidget {
  const _SuccessMarkWithDelight({this.desktopScale = false});

  final bool desktopScale;

  @override
  Widget build(BuildContext context) {
    final double side = desktopScale ? 220.toAutoScaledWidth : 120;
    final child = Image.asset(
      oImage.success,
      width: side,
      height: desktopScale ? 220.toAutoScaledHeight : side,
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
