import 'package:flutter/material.dart';
import 'package:shimmer/shimmer.dart';

import 'poster_grid.dart';

class SkeletonBlock extends StatelessWidget {
  final double? width;
  final double height;
  final BorderRadiusGeometry borderRadius;

  const SkeletonBlock({
    super.key,
    this.width,
    required this.height,
    this.borderRadius = const BorderRadius.all(Radius.circular(12)),
  });

  @override
  Widget build(BuildContext context) {
    final ColorScheme colors = Theme.of(context).colorScheme;
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    return Shimmer.fromColors(
      baseColor: colors.surfaceContainerHighest.withValues(
        alpha: isDark ? 0.34 : 0.72,
      ),
      highlightColor: colors.surface.withValues(alpha: isDark ? 0.46 : 0.92),
      child: Container(
        width: width,
        height: height,
        decoration: BoxDecoration(
          color: colors.surfaceContainerHighest,
          borderRadius: borderRadius,
        ),
      ),
    );
  }
}

class AnimeGridSkeleton extends StatelessWidget {
  final int? itemCount;

  const AnimeGridSkeleton({super.key, this.itemCount});

  @override
  Widget build(BuildContext context) => PosterGrid(
    itemCount: itemCount,
    itemBuilder: (context, index) => const Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AspectRatio(
          aspectRatio: posterAspectRatio,
          child: SkeletonBlock(width: double.infinity, height: double.infinity),
        ),
        SizedBox(height: 8),
        SkeletonBlock(width: double.infinity, height: 12),
        SizedBox(height: 6),
        SkeletonBlock(width: 80, height: 10),
      ],
    ),
  );
}
