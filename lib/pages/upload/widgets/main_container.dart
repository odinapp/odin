part of '../view.dart';

class MainContainer extends StatelessWidget {
  const MainContainer({super.key, required this.color});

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
        child: Stack(
          children: [
            _BackButton(color: color),
            MainContent(color: color),
          ],
        ),
      ),
    );
  }
}

class MainContent extends StatelessWidget {
  const MainContent({super.key, required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        const Spacer(),
        Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            _HeaderText(color: color),
            _InfoText(
              color: color,
              text:
                  oApp.currentConfig?.upload.description ??
                  'Your files are encrypted on this device before they leave. '
                      'Only people with the link or code can open them.',
            ),
          ],
        ),
        const Spacer(),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            _ProgressBar(color: color),
            const _CrossButton(),
          ],
        ),
        const Spacer(),
      ],
    );
  }
}
