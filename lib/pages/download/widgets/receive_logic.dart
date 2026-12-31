part of '../view.dart';

/// Input, lookup and retry logic shared by the phone and desktop bodies.
mixin _ReceiveLogic<T extends StatefulWidget> on State<T> {
  late final TextEditingController controller;
  late final FocusNode focusNode;
  final ODebounce _debounce = ODebounce(const Duration(milliseconds: 400));
  StreamSubscription<List<ConnectivityResult>>? _connectivitySub;
  String? _lastPrewarmedWords;

  /// True once the user asks to change a deep-linked link.
  bool editingLink = false;

  String? get initialCode;

  /// Opens the keyboard with the page.
  bool get focusOnOpen => true;

  OdinNotifier get notifier => locator<OdinNotifier>();

  void initReceive() {
    controller = TextEditingController(text: _onlyWords(initialCode ?? ''));
    focusNode = FocusNode();
    notifier.resetDownload();
    if (controller.text.isNotEmpty) {
      _prewarmWords(controller.text);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final n = notifier;
      n.apiStatus = ApiStatus.init;
      n.miniApiStatus = ApiStatus.init;
      if (controller.text.isNotEmpty) {
        n.lookUp(controller.text);
      } else if (focusOnOpen) {
        focusNode.requestFocus();
      }
    });
    // Try again by itself when the network comes back.
    try {
      _connectivitySub = Connectivity().onConnectivityChanged.listen((r) {
        if (!mounted || r.isEmpty || r.contains(ConnectivityResult.none)) {
          return;
        }
        final n = notifier;
        if (n.miniApiStatus == ApiStatus.failed &&
            lookupRetryable(n.fileInfoFailure)) {
          retryLookup();
        }
      }, onError: (_) {});
    } on Object {
      // No connectivity plugin (tests): skip the auto retry.
    }
  }

  void disposeReceive() {
    _connectivitySub?.cancel();
    _debounce.dispose();
    controller.dispose();
    focusNode.dispose();
  }

  void _prewarmWords(String input) {
    try {
      final checked = core.ShareCode.check(input);
      if (checked.id != null || checked.secret == _lastPrewarmedWords) return;
      _lastPrewarmedWords = checked.secret;
      unawaited(
        core.ShareCode.wordsIdFor(checked.secret).catchError((_) => ''),
      );
    } on FormatException {
      // Partial or invalid input: wait until 5 valid words are present.
    }
  }

  /// The 5 words of a pasted message or numbered list. Anything else, and
  /// words typed one by one, stay as they are.
  static String _onlyWords(String text) {
    final words = core.ShareCode.typedWords(text);
    if (words == null ||
        words.length != core.shareWordCount ||
        !words.every(core.shareWords.contains) ||
        words.join() ==
            text.replaceAll(RegExp('[^0-9A-Za-z]'), '').toLowerCase()) {
      return text;
    }
    return words.join(' ');
  }

  void onInputChanged(String value) {
    // The last lookup no longer matches the text: nothing to download until
    // the new one lands.
    if (notifier.miniApiStatus == ApiStatus.success) {
      notifier
        ..resetDownload()
        ..miniApiStatus = ApiStatus.init;
    }
    final words = _onlyWords(value);
    if (words != value) {
      value = words;
      controller.value = TextEditingValue(
        text: value,
        selection: TextSelection.collapsed(offset: value.length),
      );
    }
    setState(() {});
    _prewarmWords(value);
    _debounce.call(() => notifier.lookUp(value));
  }

  void retryLookup() => notifier.lookUp(controller.text);

  /// Enter or Done on the keyboard: download when the link is ready.
  void submit() {
    final n = notifier;
    if (n.miniApiStatus == ApiStatus.success &&
        n.apiStatus != ApiStatus.loading) {
      n.download();
    } else if (n.miniApiStatus != ApiStatus.loading) {
      _debounce.dispose();
      // Done means done: say what is wrong even if the last word could still
      // become one.
      n.lookUp(controller.text, done: true);
    }
  }

  Future<void> paste() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim();
    if (!mounted) return;
    if (text == null || text.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Nothing to paste')));
      return;
    }
    applyPastedText(text);
  }

  void applyPastedText(String text) {
    controller.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    onInputChanged(text);
  }

  /// A deep-linked arrival keeps the raw URL behind the ready card.
  bool hideInput(OdinNotifier n) =>
      initialCode != null &&
      !editingLink &&
      (n.miniApiStatus == ApiStatus.success ||
          n.miniApiStatus == ApiStatus.loading);

  /// The helper under the field: words counter, "Unlocking…" or the error,
  /// with "Try again" when it can help.
  Widget helper(OColor color, OdinNotifier n) {
    final h = receiveHelper(
      controller.text,
      n.miniApiStatus,
      n.fileInfoFailure,
    );
    if (h == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Semantics(
        liveRegion: true,
        child: Row(
          children: [
            Expanded(
              child: Text(
                h.text,
                style: color.textStyle(
                  color: h.error ? color.error : color.secondaryOnBackground,
                  fontSize: 14.toAutoScaledFont,
                  height: 1.4,
                ),
              ),
            ),
            if (h.error && lookupRetryable(n.fileInfoFailure))
              TextButton(
                onPressed: retryLookup,
                style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
                child: const Text('Try again'),
              ),
          ],
        ),
      ),
    );
  }

  /// "Change link" under the ready card of a deep-linked arrival.
  Widget changeLink(OColor color, OdinNotifier n) {
    if (initialCode == null || editingLink || !hideInput(n)) {
      return const SizedBox.shrink();
    }
    return Align(
      alignment: Alignment.centerLeft,
      child: TextButton(
        onPressed: () => setState(() => editingLink = true),
        style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
        child: Text(
          'Use a different link',
          style: color.textStyle(color: color.secondaryOnBackground),
        ),
      ),
    );
  }
}

/// The main button: "Download", or "Resume download" after a failure.
class _DownloadButton extends StatelessWidget {
  const _DownloadButton({
    required this.color,
    required this.notifier,
    required this.height,
  });

  final OColor color;
  final OdinNotifier notifier;
  final double height;

  @override
  Widget build(BuildContext context) {
    final ready = notifier.miniApiStatus == ApiStatus.success;
    final loading = notifier.apiStatus == ApiStatus.loading;
    final failed = notifier.downloadFailure != null;
    final label = downloadButtonLabel(notifier.downloadFailure);
    final action = failed ? notifier.retryDownload : notifier.download;
    final fg = !ready
        ? color.secondaryOnBackground
        : failed
        ? color.secondary
        : Colors.white;
    return SizedBox(
      width: double.infinity,
      height: height,
      child: Semantics(
        button: true,
        label: loading ? 'Downloading' : label,
        enabled: ready && !loading,
        onTap: ready && !loading ? action : null,
        excludeSemantics: true,
        child: ElevatedButton(
          onPressed: ready && !loading ? action : null,
          style: ElevatedButton.styleFrom(
            backgroundColor: failed
                ? color.secondaryContainerOnBackground
                : color.primary,
            disabledBackgroundColor: color.secondaryContainerOnBackground,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
            elevation: 0,
          ),
          child: loading
              ? SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                )
              : Text(
                  label,
                  style: color.textStyle(
                    color: fg,
                    fontSize: 24.toAutoScaledFont,
                    fontWeight: FontWeight.w700,
                  ),
                ),
        ),
      ),
    );
  }
}
