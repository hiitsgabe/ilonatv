import '../net.dart';
import 'media.dart';
import 'titles.dart';

const _api = 'https://apis.justwatch.com/graphql';
const _images = 'https://images.justwatch.com';

/// A streaming service as JustWatch lists it: TMDB's provider id (the same
/// number), its name, its logo, and [key], the short name JustWatch filters
/// by (`nfx` for Netflix).
class WatchProvider {
  final int id;
  final String name;
  final String? logoUrl;
  final String key;
  const WatchProvider(this.id, this.name, this.logoUrl, {this.key = ''});

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'logoUrl': logoUrl,
    'key': key,
  };

  factory WatchProvider.fromJson(Map json) => WatchProvider(
    (json['id'] as num).toInt(),
    json['name'] as String,
    json['logoUrl'] as String?,
    key: json['key'] as String? ?? '',
  );
}

/// A genre as JustWatch lists it: its [code] (`cmy`), which its filters
/// take, and its [name] in a language.
class Genre {
  final String code;
  final String name;
  const Genre(this.code, this.name);

  Map<String, dynamic> toJson() => {'code': code, 'name': name};

  factory Genre.fromJson(Map json) =>
      Genre(json['code'] as String, json['name'] as String);
}

/// The services the rows can be filtered by: subscriptions, by id. A
/// country's list has stores (the Apple TV store) and free services
/// (JustWatch TV Free, Tubi) among them, which are not what the row is for.
/// A country's missing service is added here.
const _subscriptions = {
  8, // Netflix
  9, 119, // Prime Video (US; elsewhere)
  337, 390, // Disney+
  350, // Apple TV, once Apple TV+ (2 is the store)
  1899, 384, // Max; HBO Max
  531, // Paramount+
  15, // Hulu
  386, // Peacock
  230, // Crave
  307, 227, // Globoplay; Telecine
  283, // Crunchyroll
  11, // MUBI
  619, // Star+
  510, 524, // Discovery+ (US; elsewhere)
  381, // Canal+
  39, 29, 151, // Now, Sky Go, BritBox
  21, 385, // Stan, Binge
  122, // Hotstar
  76, 1773, // Viaplay, SkyShowtime
};

/// JustWatch's genre codes as TMDB's genre ids (film, series), for the names
/// TMDB gives in the UI language; a code with no genre of the kind gives way
/// to the title's next one.
const _genreIds = <String, (int?, int?)>{
  'act': (28, 10759),
  'ani': (16, 16),
  'cmy': (35, 35),
  'crm': (80, 80),
  'doc': (99, 99),
  'drm': (18, 18),
  'fml': (10751, 10751),
  'fnt': (14, 10765),
  'hst': (36, null),
  'hrr': (27, null),
  'msc': (10402, null),
  'rma': (10749, null),
  'scf': (878, 10765),
  'trl': (53, 9648),
  'war': (10752, 10768),
  'wsn': (37, 37),
  'rly': (null, 10764),
};

/// JustWatch's own data, from the GraphQL its site uses (no key, not
/// documented): a country's streaming services, and what is popular on each
/// there now by its streaming charts. The service ids are TMDB's, and each
/// title carries its TMDB id, so everything after the row stays with TMDB.
class JustWatchClient {
  final Post _post;

  /// Titles under JustWatch's own ids (`tm…`, `ts…`), which its later
  /// questions take, with their IMDb ids: the home without TMDB. Else under
  /// TMDB's, which everything after the row asks TMDB with.
  final bool ownIds;
  const JustWatchClient([this._post = postJson, this.ownIds = false]);

  Future<Map<String, dynamic>> _ask(
    String operation,
    String query,
    Map<String, dynamic> variables,
  ) => _post(Uri.parse(_api), {
    'operationName': operation,
    'variables': variables,
    'query': query,
  });

  /// The subscription services of [country] (ISO 3166-1 alpha-2), in
  /// JustWatch's order for it.
  Future<List<WatchProvider>> services(String country) async {
    final json = await _ask('GetProviders', _providersQuery, {
      'country': country,
    });
    final packages = json['data']?['packages'] as List? ?? const [];
    final listed = [
      for (final p in packages)
        if (_subscriptions.contains(p['packageId'])) p,
    ];
    String name(p) => (p['clearName'] as String? ?? '').toLowerCase();
    // The country's other subscriptions after the known ones: not a store
    // (BUY), not ad-funded, not a variant of a listed one (Netflix Kids).
    bool local(p) {
      final types = p['monetizationTypes'] as List? ?? const [];
      return !_subscriptions.contains(p['packageId']) &&
          types.contains('FLATRATE') &&
          !types.contains('BUY') &&
          !types.contains('ADS') &&
          !listed.any((l) => name(p).startsWith(name(l)));
    }

    return [
      for (final p in [...listed, ...packages.where(local)].take(30))
        WatchProvider(
          (p['packageId'] as num).toInt(),
          p['clearName'] as String? ?? '',
          p['icon'] == null ? null : '$_images${p['icon']}',
          key: p['shortName'] as String? ?? '',
        ),
    ];
  }

  /// JustWatch's genres, whole, named in [language] (`en`, `pt`) and in
  /// that order: a card moved one step at a time finds Horror and
  /// Documentary where the eye looks for them.
  Future<List<Genre>> genres(String language) async {
    final json = await _ask('GetGenres', _genresQuery, {'language': language});
    return [
      for (final g in json['data']?['genres'] as List? ?? const [])
        Genre(g['shortName'] as String, g['translation'] as String? ?? ''),
    ]..sort((a, b) => a.name.compareTo(b.name));
  }

  /// What is popular in [country] now on [services] (their short names; none
  /// is every service) and in the genre [genre] (its code), in
  /// JustWatch's order: up to 20 titles of [type] with a TMDB id, their text
  /// in [language] (`en`, `pt`), their genre named from TMDB's [genres].
  Future<List<MediaItem>> popularOn(
    String country,
    String language,
    MediaType type,
    Map<int, String> genres, {
    List<String> services = const [],
    String? genre,
  }) => _popular(country, language, {
    if (services.isNotEmpty) 'packages': services,
    if (genre != null) 'genres': [genre],
    'objectTypes': [_kind(type)],
  }, (_) => genres);

  /// The country's popular films and series together, the same way, each
  /// with its own kind's genre names: the home's first fold.
  Future<List<MediaItem>> popular(
    String country,
    String language,
    Map<int, String> movieGenres,
    Map<int, String> tvGenres,
  ) => _popular(country, language, {
    'objectTypes': ['MOVIE', 'SHOW'],
  }, (type) => type == MediaType.movie ? movieGenres : tvGenres);

  Future<List<MediaItem>> _popular(
    String country,
    String language,
    Map<String, dynamic> filter,
    Map<int, String> Function(MediaType) genres, {
    String sortBy = 'POPULAR',
  }) async {
    final json = await _ask('GetPopularTitles', _popularQuery, {
      'country': country,
      'language': language,
      'first': 25,
      'filter': filter,
      'sortBy': sortBy,
    });
    final edges = json['data']?['popularTitles']?['edges'] as List? ?? const [];
    return [for (final e in edges) ?_item(e['node'] as Map, genres, ownIds)]
        .take(20)
        .toList();
  }

  /// Titles of [type] whose name matches [query], most popular first.
  Future<List<MediaItem>> search(
    String country,
    String language,
    MediaType type,
    String query,
    Map<int, String> genres,
  ) => _popular(country, language, {
    'searchQuery': query,
    'objectTypes': [_kind(type)],
  }, (_) => genres);

  /// The country's best rated titles of [type] by IMDb, among those with
  /// enough votes that the score means something.
  Future<List<MediaItem>> topRated(
    String country,
    String language,
    MediaType type,
    Map<int, String> genres,
  ) => _popular(
    country,
    language,
    {
      'objectTypes': [_kind(type)],
      'imdbVotes': {'min': 50000},
    },
    (_) => genres,
    sortBy: 'IMDB_SCORE',
  );

  /// What JustWatch finds like the title under its own [id].
  Future<List<MediaItem>> similar(
    String country,
    String language,
    String id,
    Map<int, String> Function(MediaType) genres,
  ) async {
    final json = await _ask('GetSimilar', _similarQuery, {
      'id': id,
      'country': country,
      'language': language,
    });
    final edges =
        json['data']?['node']?['similarTitlesV2']?['edges'] as List? ??
        const [];
    return [for (final e in edges) ?_item(e['node'] as Map, genres, ownIds)];
  }

  /// The subscription, free and with-ads services of [country] the title
  /// under JustWatch's [id] is on, in that order, each once.
  Future<List<WatchProvider>> offers(String country, String id) async {
    final json = await _ask('GetOffers', _offersQuery, {
      'id': id,
      'country': country,
    });
    final offers = json['data']?['node']?['offers'] as List? ?? const [];
    final seen = <int>{};
    return [
      for (final kind in const ['FLATRATE', 'FREE', 'ADS'])
        for (final o in offers)
          if (o['monetizationType'] == kind)
            if (o['package'] case {'packageId': final num pid}
                when seen.add(pid.toInt()))
              WatchProvider(
                pid.toInt(),
                o['package']['clearName'] as String? ?? '',
                null,
                key: o['package']['shortName'] as String? ?? '',
              ),
    ];
  }

  /// The YouTube key of the first trailer JustWatch has for the title under
  /// its [id]; null with none.
  Future<String?> trailer(String country, String language, String id) async {
    final json = await _ask('GetClips', _clipsQuery, {
      'id': id,
      'country': country,
      'language': language,
    });
    final clips =
        json['data']?['node']?['content']?['clips'] as List? ?? const [];
    for (final c in clips) {
      if (c['provider'] == 'YOUTUBE' && c['externalId'] is String) {
        return c['externalId'] as String;
      }
    }
    return null;
  }

  /// JustWatch's genres named in [language], by the TMDB genre ids they
  /// match, for films and for series: what the rows name a genre with when
  /// TMDB is not asked.
  Future<(Map<int, String>, Map<int, String>)> genreNames(
    String language,
  ) async {
    final movies = <int, String>{}, tv = <int, String>{};
    for (final g in await genres(language)) {
      final (m, s) = _genreIds[g.code] ?? (null, null);
      if (m != null) movies[m] ??= g.name;
      if (s != null) tv[s] ??= g.name;
    }
    return (movies, tv);
  }

  static String _kind(MediaType type) =>
      type == MediaType.movie ? 'MOVIE' : 'SHOW';
}

MediaItem? _item(
  Map node,
  Map<int, String> Function(MediaType) genres, [
  bool ownIds = false,
]) {
  final type = node['objectType'] == 'MOVIE'
      ? MediaType.movie
      : MediaType.series;
  final c = node['content'] as Map? ?? const {};
  final ids = c['externalIds'] as Map? ?? const {};
  // Everything after the row lives on TMDB ids, or on JustWatch's own.
  final id = ownIds ? node['id'] as String? : ids['tmdbId'] as String?;
  if (id == null) return null;
  final names = genres(type);
  final codes = [
    for (final g in c['genres'] as List? ?? const [])
      g['shortName'] as String? ?? '',
  ];
  final poster = c['posterUrl'] as String?;
  final backdrop =
      ((c['backdrops'] as List?)?.firstOrNull as Map?)?['backdropUrl']
          as String?;
  final score = (c['scoring'] as Map?)?['tmdbScore'] as num?;
  final overview = (c['shortDescription'] as String?)?.trim();
  return MediaItem(
    type: type,
    id: id,
    title: c['title'] as String? ?? '',
    year: (c['originalReleaseYear'] as num?)?.toInt(),
    genre:
        codes
            .map((k) {
              final ids = _genreIds[k];
              final gid = type == MediaType.movie ? ids?.$1 : ids?.$2;
              return gid == null ? null : names[gid];
            })
            .nonNulls
            .firstOrNull ??
        '',
    rating: score == null || score == 0 ? null : (score * 10).round() / 10,
    posterUrl: poster == null ? null : '$_images$poster',
    backdropUrl: backdrop == null ? null : '$_images$backdrop',
    overview: overview == null || overview.isEmpty ? null : overview,
    imdbId: ownIds ? ids['imdbId'] as String? : null,
  );
}

/// Films and series from JustWatch alone, without a TMDB key: its ids,
/// pictures (smaller than TMDB's), text and suggestions. What it has no
/// answer for is empty: hidden gems, logos, and titles by IMDb id.
class JustWatchTitles extends TitleClient {
  JustWatchTitles(this.country, this.language, [Post post = postJson])
    : _jw = JustWatchClient(post, true);

  final String country;
  final String language;
  final JustWatchClient _jw;
  Future<(Map<int, String>, Map<int, String>)>? _names;

  // Kept for the client's life; on a failure none, asked again next time:
  // a row's genre then reads empty, and the row still comes.
  Future<(Map<int, String>, Map<int, String>)> _genreNames() =>
      _names ??= _jw.genreNames(language).catchError((Object _) {
        _names = null;
        return (<int, String>{}, <int, String>{});
      });

  @override
  Future<Map<int, String>> genres(MediaType type) async {
    final (movies, tv) = await _genreNames();
    return type == MediaType.movie ? movies : tv;
  }

  Future<List<MediaItem>> _on(MediaType type, {String? genre}) async =>
      _jw.popularOn(country, language, type, await genres(type), genre: genre);

  @override
  Future<List<MediaItem>> trendingAtHome(DateTime today) =>
      _on(MediaType.movie);

  @override
  Future<List<MediaItem>> trendingStarted(DateTime today) =>
      _on(MediaType.series);

  /// What is like the three most popular titles of [type], in turns: the
  /// recommendations when nothing the person watches can be looked up, as
  /// JustWatch finds no title by its IMDb id.
  @override
  Future<List<MediaItem>> popular(MediaType type) async {
    final top = (await _on(type)).take(3);
    // One title JustWatch fails on takes nothing from the others'.
    return inTurns(
      await Future.wait([
        for (final i in top)
          recommendations(i).catchError((Object _) => const <MediaItem>[]),
      ]),
    );
  }

  @override
  Future<List<MediaItem>> recommendations(MediaItem item) async {
    if (!_ownId(item)) return const [];
    final (movies, tv) = await _genreNames();
    return _jw.similar(
      country,
      language,
      item.id,
      (t) => t == MediaType.movie ? movies : tv,
    );
  }

  @override
  Future<List<MediaItem>> topRated(MediaType type) async =>
      _jw.topRated(country, language, type, await genres(type));

  @override
  Future<List<MediaItem>> hiddenGems(MediaType type) async => const [];

  @override
  Future<List<MediaItem>> discoverGenre(MediaType type, int genreId) {
    for (final MapEntry(key: code, value: (m, s)) in _genreIds.entries) {
      if ((type == MediaType.movie ? m : s) == genreId) {
        return _on(type, genre: code);
      }
    }
    return Future.value(const []);
  }

  @override
  Future<List<MediaItem>> search(MediaType type, String query) async =>
      _jw.search(country, language, type, query, await genres(type));

  /// Its items come whole from the row.
  @override
  Future<MediaItem?> details(MediaType type, String id) async => null;

  @override
  Future<MediaItem?> findByImdb(String imdbId) async => null;

  @override
  Future<MediaItem?> known(MediaItem item) async => _ownId(item) ? item : null;

  @override
  Future<String?> imdbId(MediaItem item) async => item.imdbId;

  @override
  Future<List<WatchProvider>> watchProviders(
    MediaItem item,
    String country,
  ) async => _ownId(item) ? _jw.offers(country, item.id) : const [];

  @override
  Future<String?> trailer(MediaItem item) async =>
      _ownId(item) ? _jw.trailer(country, language, item.id) : null;

  @override
  Future<String?> logo(MediaItem item) async => null;
}

bool _ownId(MediaItem item) =>
    item.id.startsWith('tm') || item.id.startsWith('ts');

const _genresQuery = r'''
query GetGenres($language: Language!) {
  genres { shortName translation(language: $language) }
}''';

const _providersQuery = r'''
query GetProviders($country: Country!) {
  packages(country: $country, platform: WEB, includeAddons: false) {
    packageId clearName shortName icon(profile: S100, format: PNG) monetizationTypes
  }
}''';

/// Posters at 332 px (the rows decode them at 192), backdrops at 1440: the
/// home bakes one at the screen's size, and 640 was soft there.
const _title = r'''
id objectType content(country: $country, language: $language) {
  title originalReleaseYear shortDescription genres { shortName } externalIds { tmdbId imdbId }
  posterUrl(profile: S332, format: JPG) backdrops(profile: S1440, format: JPG) { backdropUrl }
  scoring { tmdbScore }
}''';

const _popularQuery =
    r'''
query GetPopularTitles($country: Country!, $language: Language!, $first: Int!, $filter: TitleFilter, $sortBy: PopularTitlesSorting!) {
  popularTitles(country: $country, filter: $filter, first: $first, sortBy: $sortBy, sortRandomSeed: 0) {
    edges { node { ''' +
    _title +
    r''' } }
  }
}''';

const _similarQuery =
    r'''
query GetSimilar($id: ID!, $country: Country!, $language: Language!) {
  node(id: $id) { ... on MovieOrShow {
    similarTitlesV2(country: $country, first: 20) { edges { node { ''' +
    _title +
    r''' } } }
  } }
}''';

const _offersQuery = r'''
query GetOffers($id: ID!, $country: Country!) {
  node(id: $id) { ... on MovieOrShow {
    offers(country: $country, platform: WEB) { monetizationType package { packageId clearName shortName } }
  } }
}''';

const _clipsQuery = r'''
query GetClips($id: ID!, $country: Country!, $language: Language!) {
  node(id: $id) { ... on MovieOrShow {
    content(country: $country, language: $language) { clips { externalId provider } }
  } }
}''';
