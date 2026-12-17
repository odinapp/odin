part of '../view.dart';

class _CrossButton extends StatelessWidget {
  const _CrossButton();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(right: 60.0.toAutoScaledWidth),
      child: ElevatedButton(
        style: ButtonStyle(elevation: WidgetStateProperty.all(0)).merge(
          ElevatedButton.styleFrom(
            backgroundColor: const Color(0xFF242424),
            foregroundColor: Colors.red.withOpacity(0.2),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20.toAutoScaledWidth),
            ),
            fixedSize: Size(96.toAutoScaledWidth, 96.toAutoScaledHeight),
          ),
        ),
        // Cancel deletes the upload, like the mobile Cancel button.
        onPressed: () => _confirmCancel(context),
        child: Semantics(
          label: 'Cancel upload',
          child: SvgPicture.asset(oImage.cross),
        ),
      ),
    );
  }
}
