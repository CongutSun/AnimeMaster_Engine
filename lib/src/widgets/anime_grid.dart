import 'package:flutter/material.dart';
import '../models/anime.dart';
import '../utils/app_strings.dart';
import 'anime_card.dart';
import 'poster_grid.dart';

class AnimeGrid extends StatelessWidget {
  final List<Anime> animeList;
  final bool isTop;

  const AnimeGrid({super.key, required this.animeList, this.isTop = false});

  @override
  Widget build(BuildContext context) {
    if (animeList.isEmpty) {
      return const Text(
        AppStrings.noData,
        style: TextStyle(color: Colors.grey),
      );
    }
    return PosterGrid(
      itemCount: animeList.length,
      itemBuilder: (context, index) =>
          AnimeCard(anime: animeList[index], isTop: isTop),
    );
  }
}
