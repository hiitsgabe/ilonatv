import 'package:flutter_test/flutter_test.dart';
import 'package:ilonatv/data/media.dart';
import 'package:ilonatv/data/tmdb.dart';
import 'package:ilonatv/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fixtures.dart';

Map<String, dynamic> _meta(String id, String name, {String? rating}) => {
  'id': id,
  'name': name,
  'releaseInfo': '2021–',
  'released': '2021-10-22T00:00:00.000Z',
  'imdbRating': rating ?? '',
  'genres': ['Drama', 'Sci-Fi'],
  'poster': 'https://images.metahub.space/poster/small/$id/img',
  'background': 'https://images.metahub.space/background/medium/$id/img',
  'description': 'About $name.',
};

/// Cinemeta as the home asks it, by path.
({
  Future<Map<String, dynamic>> Function(Uri, {Map<String, String> headers})
  call,
  List<Uri> calls,
})
_cinemeta() {
  final calls = <Uri>[];
  Future<Map<String, dynamic>> call(
    Uri uri, {
    Map<String, String> headers = const {},
  }) async {
    calls.add(uri);
    final p = uri.path;
    if (p == '/manifest.json') {
      return {
        'catalogs': [
          for (final type in ['movie', 'series'])
            {
              'type': type,
              'id': 'top',
              'extra': [
                {
                  'name': 'genre',
                  'options': ['Action', 'Drama'],
                },
              ],
            },
        ],
      };
    }
    if (p.startsWith('/meta/')) {
      return {
        'meta': {
          'trailers': [
            {'source': 'yt1', 'type': 'Trailer'},
          ],
        },
      };
    }
    final series = p.contains('/series/');
    return {
      'metas': [
        _meta('tt1', series ? 'Show A' : 'Film A', rating: '7.1'),
        _meta('tt2', series ? 'Show B' : 'Film B', rating: '8.4'),
        {..._meta('tt3', 'Soon'), 'released': '2999-01-01T00:00:00.000Z'},
        {'id': 'kitsu:1', 'name': 'Not IMDb'},
      ],
    };
  }

  return (call: call, calls: calls);
}

void main() {
  group('CinemetaTitles', () {
    test('a title: its IMDb id, year, rating, the large backdrop, the '
        'medium poster', () async {
      final c = CinemetaTitles(_cinemeta().call);
      final found = await c.search(MediaType.movie, 'dune');
      final dune = found.first;
      expect(found.map((i) => i.id), ['tt1', 'tt2', 'tt3']);
      expect(
        (dune.imdbId, dune.year, dune.rating, dune.genre),
        ('tt1', 2021, 7.1, 'Drama'),
      );
      expect(
        dune.backdropUrl,
        'https://images.metahub.space/background/large/tt1/img',
      );
      expect(
        dune.posterUrl,
        'https://images.metahub.space/poster/medium/tt1/img',
      );
    });

    test('search and genres go by Cinemeta\'s paths', () async {
      final net = _cinemeta();
      final c = CinemetaTitles(net.call);
      await c.search(MediaType.series, 'the office');
      expect(
        net.calls.last.toString(),
        'https://v3-cinemeta.strem.io/catalog/series/top/search=the%20office.json',
      );
      expect(await c.genres(MediaType.movie), {0: 'Action', 1: 'Drama'});
      expect(
        await c.discoverGenre(MediaType.movie, 0),
        isEmpty,
        reason: 'none of the catalog is Action',
      );
      expect((await c.discoverGenre(MediaType.movie, 1)).map((i) => i.id), [
        'tt1',
        'tt2',
        'tt3',
      ]);
      expect(net.calls.last.path, '/catalog/movie/top/genre=Drama.json');
    });

    test('the home\'s rows leave out what is not out yet; top rated is by '
        'IMDb rating', () async {
      final c = CinemetaTitles(_cinemeta().call);
      final rows = await c.trendingAtHome(DateTime(2026, 12, 7));
      expect(rows.map((i) => i.id), ['tt1', 'tt2']);
      final top = await c.topRated(MediaType.series);
      expect(top.map((i) => i.id), ['tt2', 'tt1']);
    });

    test('trailer and logo by IMDb id; nothing for another id', () async {
      final c = CinemetaTitles(_cinemeta().call);
      const film = MediaItem(type: MediaType.movie, id: 'tt1', title: 'A');
      expect(await c.trailer(film), 'yt1');
      expect(
        await c.logo(film),
        'https://images.metahub.space/logo/medium/tt1/img',
      );
      const tmdb = MediaItem(type: MediaType.movie, id: '550', title: 'B');
      expect((await c.trailer(tmdb), await c.logo(tmdb)), (null, null));
    });
  });

  test('from TMDB to Cinemeta and back to TMDB without a key, the home '
      'follows each switch', () async {
    SharedPreferences.setMockInitialValues({});
    final settings = await Settings.load()
      ..titleSource = 'tmdb';
    final source = TmdbSource(settings, MemStore(), fetch: _cinemeta().call);
    await source.refresh();
    expect(source.error, TmdbError.noKey);
    settings.titleSource = 'cinemeta';
    await settings.save();
    await pumpEventQueue();
    expect(source.error, isNull);
    expect(source.movies.map((i) => i.id), ['tt1', 'tt2']);
    settings.titleSource = 'tmdb';
    await settings.save();
    await pumpEventQueue();
    expect(source.movies, isEmpty);
    expect(source.error, TmdbError.noKey);
  });

  test('a manifest that fails takes no row away; the top catalog is asked '
      'once a kind', () async {
    SharedPreferences.setMockInitialValues({});
    final settings = await Settings.load()
      ..titleSource = 'cinemeta';
    final net = _cinemeta();
    final source = TmdbSource(
      settings,
      MemStore(),
      fetch: (uri, {headers = const {}}) {
        if (uri.path == '/manifest.json') throw StateError('down');
        return net.call(uri);
      },
    );
    await source.refresh();
    expect(source.error, isNull);
    expect(source.movies, isNotEmpty);
    expect(
      net.calls.where((u) => u.path == '/catalog/movie/top.json').length,
      1,
    );
  });

  test('chosen, the home fills from Cinemeta: no services, no JustWatch, no '
      'TMDB', () async {
    SharedPreferences.setMockInitialValues({});
    final settings = await Settings.load()
      ..tmdbKey = 'KEY'
      ..titleSource = 'cinemeta'
      ..serviceApps = {'8': 'com.netflix.ninja'};
    final net = _cinemeta();
    final source = TmdbSource(
      settings,
      MemStore(),
      fetch: net.call,
      post: (uri, body, {headers = const {}}) =>
          throw StateError('JustWatch asked'),
    );
    await source.refresh();
    expect(source.error, isNull);
    expect(source.movies.map((i) => i.id), ['tt1', 'tt2']);
    expect(source.series, isNotEmpty);
    expect(source.providers, isEmpty);
    expect(source.popular, isEmpty);
    expect(net.calls.where((u) => u.host == 'api.themoviedb.org'), isEmpty);
    expect(settings.tmdbKey, 'KEY');
  });
}
