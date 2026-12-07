import '../net.dart';
import 'justwatch.dart' show WatchProvider;
import 'media.dart';
import 'titles.dart';

const _base = 'https://v3-cinemeta.strem.io';
const _images = 'https://images.metahub.space';

/// Films and series from Cinemeta, Stremio's public catalog, without a key:
/// titles under their IMDb ids, Metahub's backdrops (1920 px) and logos,
/// IMDb's ratings, trailers. Its text is in English, and it knows no
/// services: no where-to-watch, no suggestions alike, no hidden gems.
class CinemetaTitles extends TitleClient {
  CinemetaTitles([this._fetch = getJson]);

  final Fetch _fetch;
  Future<Map<MediaType, List<String>>>? _genres;

  static String _kind(MediaType type) =>
      type == MediaType.movie ? 'movie' : 'series';

  /// The genres the top catalog filters by, per kind, from the manifest;
  /// kept for the client's life, a failure only until the next ask.
  // None on a failure, asked again next time: the rows never need them.
  Future<Map<MediaType, List<String>>> _genreNames() =>
      _genres ??= _readGenres().catchError((Object _) {
        _genres = null;
        return const <MediaType, List<String>>{};
      });

  Future<Map<MediaType, List<String>>> _readGenres() async {
    final json = await _fetch(Uri.parse('$_base/manifest.json'));
    final out = <MediaType, List<String>>{};
    for (final c in json['catalogs'] as List? ?? const []) {
      if (c['id'] != 'top') continue;
      final type = c['type'] == 'movie' ? MediaType.movie : MediaType.series;
      for (final e in c['extra'] as List? ?? const []) {
        if (e['name'] == 'genre') {
          out[type] = [for (final o in e['options'] as List? ?? const []) '$o'];
        }
      }
    }
    return out;
  }

  /// Cinemeta names genres, it numbers none: each by its place in the list.
  @override
  Future<Map<int, String>> genres(MediaType type) async =>
      (await _genreNames())[type]?.asMap() ?? const {};

  /// [genre]'s catalog keeps what is not of it at its head now and then:
  /// those go.
  Future<List<MediaItem>> _catalog(
    MediaType type, [
    String extra = '',
    String? genre,
  ]) async {
    final json = await _fetch(
      Uri.parse('$_base/catalog/${_kind(type)}/top$extra.json'),
    );
    return [
      for (final m in json['metas'] as List? ?? const [])
        if (genre == null || (m['genres'] as List? ?? const []).contains(genre))
          ?_item(m as Map, type),
    ];
  }

  final _tops = <MediaType, Future<List>>{};

  // The rows and the best rated both start from it: asked once a refresh.
  Future<List> _topMetas(MediaType type) => _tops[type] ??=
      _fetch(Uri.parse('$_base/catalog/${_kind(type)}/top.json'))
          .then((j) => j['metas'] as List? ?? const [])
          .catchError((Object e) {
            _tops.remove(type);
            throw e;
          });

  /// The top catalog's titles out by [today], in its order.
  Future<List<Map>> _out(MediaType type, DateTime today) async {
    final day = today.toIso8601String().substring(0, 10);
    return [
      for (final m in await _topMetas(type))
        if (m['id'] case final String id when id.startsWith('tt'))
          if (m['released'] case final String r
              when r.isNotEmpty && r.compareTo(day) <= 0)
            m as Map,
    ];
  }

  Future<List<MediaItem>> _top(MediaType type, DateTime today) async =>
      [for (final m in await _out(type, today)) ?_item(m, type)]
          .take(20)
          .toList();

  /// The IMDb ids of the 20 most popular titles of [type] in Stremio that
  /// are out by [today]: Stremio mode's rows, which TMDB then describes.
  Future<List<String>> topIds(MediaType type, DateTime today) async =>
      [for (final m in await _out(type, today)) m['id'] as String]
          .take(20)
          .toList();

  @override
  Future<List<MediaItem>> trendingAtHome(DateTime today) =>
      _top(MediaType.movie, today);

  @override
  Future<List<MediaItem>> trendingStarted(DateTime today) =>
      _top(MediaType.series, today);

  /// The best rated of the top catalog by IMDb: Cinemeta's own rating
  /// catalog is not in rating order.
  @override
  Future<List<MediaItem>> topRated(MediaType type) async =>
      ([for (final m in await _topMetas(type)) ?_item(m as Map, type)]
              .where((i) => i.rating != null)
              .toList()
            ..sort((a, b) => b.rating!.compareTo(a.rating!)))
          .take(20)
          .toList();

  /// The recommendations when nothing alike can be asked: Cinemeta has no
  /// suggestions, so the best rated of what is popular.
  @override
  Future<List<MediaItem>> popular(MediaType type) => topRated(type);

  @override
  Future<List<MediaItem>> recommendations(MediaItem item) async => const [];

  @override
  Future<List<MediaItem>> hiddenGems(MediaType type) async => const [];

  @override
  Future<List<MediaItem>> discoverGenre(MediaType type, int genreId) async {
    final names = (await _genreNames())[type] ?? const [];
    if (genreId < 0 || genreId >= names.length) return const [];
    final name = names[genreId];
    return _catalog(type, '/genre=${Uri.encodeComponent(name)}', name);
  }

  @override
  Future<List<MediaItem>> search(MediaType type, String query) =>
      _catalog(type, '/search=${Uri.encodeComponent(query)}');

  @override
  Future<MediaItem?> details(MediaType type, String id) async => null;

  /// Nothing to look up seeds with: Cinemeta suggests nothing.
  @override
  Future<MediaItem?> findByImdb(String imdbId) async => null;

  @override
  Future<MediaItem?> known(MediaItem item) async =>
      item.id.startsWith('tt') ? item : null;

  @override
  Future<String?> imdbId(MediaItem item) async =>
      item.id.startsWith('tt') ? item.id : item.imdbId;

  @override
  Future<List<WatchProvider>> watchProviders(
    MediaItem item,
    String country,
  ) async => const [];

  @override
  Future<String?> trailer(MediaItem item) async {
    if (!item.id.startsWith('tt')) return null;
    final json = await _fetch(
      Uri.parse('$_base/meta/${_kind(item.type)}/${item.id}.json'),
    );
    for (final t in json['meta']?['trailers'] as List? ?? const []) {
      if (t['source'] case final String key when key.isNotEmpty) return key;
    }
    return null;
  }

  /// Metahub's; a title it has none for shows its name, as the highlight
  /// does when a logo does not load.
  @override
  Future<String?> logo(MediaItem item) async =>
      item.id.startsWith('tt') ? '$_images/logo/medium/${item.id}/img' : null;
}

MediaItem? _item(Map m, MediaType type) {
  final id = m['id'];
  final name = m['name'];
  if (id is! String || !id.startsWith('tt') || name is! String) return null;
  final year = RegExp(r'\d{4}').firstMatch('${m['releaseInfo'] ?? ''}');
  final rating = double.tryParse('${m['imdbRating'] ?? ''}');
  final overview = (m['description'] as String?)?.trim();
  // Metahub's medium backdrop is soft on a TV; its large one is 1920 px.
  final background = m['background'] as String?;
  return MediaItem(
    type: type,
    id: id,
    title: name,
    year: year == null ? null : int.parse(year[0]!),
    genre: (m['genres'] as List?)?.firstOrNull as String? ?? '',
    rating: rating == null || rating == 0 ? null : rating,
    posterUrl: (m['poster'] as String?)?.replaceFirst(
      '/poster/small/',
      '/poster/medium/',
    ),
    backdropUrl: background?.replaceFirst(
      '/background/medium/',
      '/background/large/',
    ),
    overview: overview == null || overview.isEmpty ? null : overview,
    imdbId: id,
  );
}
