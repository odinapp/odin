part of '../view.dart';

class _HeaderText extends StatelessWidget {
  const _HeaderText({required this.color});

  final OColor color;

  @override
  Widget build(BuildContext context) {
    final notifier = Provider.of<OdinNotifier>(context);
    final turnIn = notifier.uploadTurnIn;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        60.toAutoScaledWidth,
        0.toAutoScaledHeight,
        60.toAutoScaledWidth,
        24.toAutoScaledHeight,
      ),
      child: Text(
        turnIn != null
            ? _turnText(turnIn)
            : uploadPhaseText(notifier.uploadPhase),
        style: color.textStyle(
          color: color.secondary,
          fontSize: 48.toAutoScaledFont,
          fontWeight: FontWeight.w900,
          height: 58.toAutoScaledFont / 48.toAutoScaledFont,
        ),
      ),
    );
  }
}
