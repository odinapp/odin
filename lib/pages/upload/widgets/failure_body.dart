part of '../view.dart';

class FailedBody extends StatelessWidget {
  const FailedBody({super.key, required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
      child: Container(
        width: 1040.toAutoScaledWidth,
        height: 688.toAutoScaledHeight,
        decoration: BoxDecoration(
          color: color.cardOnBackground,
          borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
        ),
        child: _FailureContent(color: color),
      ),
    );
  }
}

class _FailureContent extends StatelessWidget {
  const _FailureContent({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Spacer(),
        Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: EdgeInsets.symmetric(vertical: 34.0.toAutoScaledHeight),
              child: Image.asset(
                oImage.faliure,
                width: 264.toAutoScaledWidth,
                height: 264.toAutoScaledHeight,
              ),
            ),
            _InfoText(
              color: color,
              text: uploadFailureMessage(
                Provider.of<OdinNotifier>(context).uploadFailure,
              ),
              center: true,
            ),
          ],
        ),
        const Spacer(),
        Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minWidth: 354.toAutoScaledWidth,
              minHeight: 96.toAutoScaledHeight,
              maxWidth: 960.toAutoScaledWidth,
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: const Color(0xFF242424),
                borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
              ),
              child: TextButton(
                onPressed: () => locator<AppRouter>().pop(),
                style: ButtonStyle(
                  overlayColor: WidgetStateProperty.all(Colors.transparent),
                  padding: WidgetStateProperty.all(
                    EdgeInsets.symmetric(horizontal: 32.toAutoScaledWidth),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    SvgPicture.asset(
                      oImage.arrowLeft,
                      width: 16.toAutoScaledWidth,
                      height: 16.toAutoScaledHeight,
                    ),
                    16.toAutoScaledWidth.toHorizontalSizedBox,
                    Flexible(
                      child: Text(
                        'Back to home',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: color.textStyle(
                          color: color.secondaryOnBackground,
                          fontSize: 28.toAutoScaledFont,
                          fontWeight: FontWeight.w800,
                          height: 34.toAutoScaledFont / 28.toAutoScaledFont,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        const Spacer(),
      ],
    );
  }
}
