import 'justwatch.dart' show WatchProvider;
import 'media.dart';

/// The first of each list, then the second of each, and so on; a list that runs
/// out drops out of the turns.
List<T> inTurns<T>(List<List<T>> lists) => [
  for (var i = 0; lists.any((l) => i < l.length); i++)
    for (final l in lists)
      if (i < l.length) l[i],
];

/// Where films and series are asked about: TMDB with a key ([TmdbClient]), or
/// JustWatch ([JustWatchTitles]) or Cinemeta ([CinemetaTitles]) alone. A
/// client is made for one refresh.
abstract class TitleClient {
  /// The names of the genres by TMDB's ids, for films or for series.
  Future<Map<int, String>> genres(MediaType type);
  Future<List<MediaItem>> trendingAtHome(DateTime today);
  Future<List<MediaItem>> trendingStarted(DateTime today);
  Future<List<MediaItem>> popular(MediaType type);
  Future<List<MediaItem>> recommendations(MediaItem item);
  Future<List<MediaItem>> topRated(MediaType type);
  Future<List<MediaItem>> hiddenGems(MediaType type);
  Future<List<MediaItem>> discoverGenre(MediaType type, int genreId);
  Future<List<MediaItem>> search(MediaType type, String query);
  Future<MediaItem?> details(MediaType type, String id);
  Future<MediaItem?> findByImdb(String imdbId);
  Future<MediaItem?> known(MediaItem item);
  Future<String?> imdbId(MediaItem item);
  Future<List<WatchProvider>> watchProviders(MediaItem item, String country);
  Future<String?> trailer(MediaItem item);
  Future<String?> logo(MediaItem item);

  /// One film genre for [day], id and name: the ids in order, picked by the
  /// day of the year, so it changes daily and is the same all day. Null when
  /// none is listed.
  Future<(int, String)?> genreOfTheDay(DateTime day) async {
    final names = await genres(MediaType.movie);
    if (names.isEmpty) return null;
    final ids = names.keys.toList()..sort();
    // In UTC, so a daylight saving change does not shift the count.
    final dayOfYear =
        DateTime.utc(
          day.year,
          day.month,
          day.day,
        ).difference(DateTime.utc(day.year)).inDays +
        1;
    final id = ids[dayOfYear % ids.length];
    return (id, names[id]!);
  }
}
