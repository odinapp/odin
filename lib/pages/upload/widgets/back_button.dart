part of '../view.dart';

class _BackButton extends StatelessWidget {
  const _BackButton({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      top: 4.toAutoScaledHeight,
      left: 19.toAutoScaledWidth,
      child: TextButton(
        onPressed: () => _leave(context),
        style: ButtonStyle(
          overlayColor: WidgetStateProperty.all(Colors.transparent),
        ),
        child: Row(
          children: [
            SvgPicture.asset(
              oImage.arrowLeft,
              width: 16.toAutoScaledWidth,
              height: 16.toAutoScaledHeight,
            ),
            16.toAutoScaledWidth.toHorizontalSizedBox,
            Text(
              'Back',
              style: color.textStyle(
                color: color.secondaryOnBackground,
                fontSize: 24.toAutoScaledFont,
                fontWeight: FontWeight.w400,
                height: 28.toAutoScaledFont / 24.toAutoScaledFont,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
