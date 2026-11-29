import 'package:flutter/material.dart';

const posterAspectRatio = 2 / 3;

SliverGridDelegateWithFixedCrossAxisCount posterGridDelegate(
  double width,
  TextScaler scale, {
  double footerExtent = 0,
}) {
  const gap = 12.0;
  final minWidth = 108 * (scale.scale(16) / 16).clamp(1.0, 2.0);
  final columns = ((width + gap) / (minWidth + gap)).floor().clamp(1, 8);
  final tileWidth = (width - (columns - 1) * gap) / columns;
  final captionHeight =
      scale.scale(16) * 1.35 * 2 + scale.scale(14) * 1.45 + 20;
  return SliverGridDelegateWithFixedCrossAxisCount(
    crossAxisCount: columns,
    crossAxisSpacing: gap,
    mainAxisSpacing: 20,
    mainAxisExtent:
        tileWidth / posterAspectRatio + captionHeight + footerExtent,
  );
}

class PosterGrid extends StatelessWidget {
  const PosterGrid({super.key, this.itemCount, required this.itemBuilder});

  final int? itemCount;
  final IndexedWidgetBuilder itemBuilder;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final delegate = posterGridDelegate(
        constraints.maxWidth,
        MediaQuery.textScalerOf(context),
      );
      return GridView.builder(
        padding: EdgeInsets.zero,
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        gridDelegate: delegate,
        itemCount: itemCount ?? delegate.crossAxisCount,
        itemBuilder: itemBuilder,
      );
    },
  );
}
