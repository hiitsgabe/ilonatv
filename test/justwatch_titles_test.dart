import 'package:flutter_test/flutter_test.dart';
import 'package:ilonatv/data/media.dart';
import 'package:ilonatv/data/tmdb.dart';
import 'package:ilonatv/net.dart';
import 'package:ilonatv/settings.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fixtures.dart';

Map<String, dynamic> _node(String id, String type, String title) => {
  'id': id,
  'objectType': type,
  'content': {
    'title': title,
    'originalReleaseYear': 2020,
    'shortDescription': 'About $title.',
    'genres': [
      {'shortName': 'drm'},
    ],
    'externalIds': {'tmdbId': '1', 'imdbId': 'tt$id'},
    'posterUrl': '/poster/$id/s332/p.jpg',
    'backdrops': [
      {'backdropUrl': '/backdrop/$id/s1440/b.jpg'},
    ],
    'scoring': {'tmdbScore': 7.5},
  },
};

Map<String, dynamic> _edges(List<Map<String, dynamic>> nodes) => {
  'edges': [
    for (final n in nodes) {'node': n},
  ],
};

bool _shows(Map v) => switch ((v['filter'] as Map)['objectTypes']) {
  ['SHOW'] => true,
  _ => false,
};

/// JustWatch as the home asks it: by operation, a few titles each.
({Post call, List<Map<String, dynamic>> calls}) _justWatch() {
  final calls = <Map<String, dynamic>>[];
  Future<Map<String, dynamic>> call(
    Uri uri,
    Map<String, dynamic> body, {
    Map<String, String> headers = const {},
  }) async {
    calls.add(body);
    final v = body['variables'] as Map;
    return switch (body['operationName']) {
      'GetGenres' => {
        'data': {
          'genres': [
            {'shortName': 'drm', 'translation': 'Drama'},
          ],
        },
      },
      'GetProviders' => {
        'data': {'packages': <Object>[]},
      },
      'GetPopularTitles' => {
        'data': {
          'popularTitles': _edges([
            for (var i = 0; i < 4; i++)
              _shows(v)
                  ? _node('ts$i', 'SHOW', 'Show $i')
                  : _node('tm$i', 'MOVIE', 'Film $i'),
          ]),
        },
      },
      'GetSimilar' => {
        'data': {
          'node': {
            'similarTitlesV2': _edges([
              _node('${v['id']}0', 'MOVIE', 'Like ${v['id']}'),
            ]),
          },
        },
      },
      'GetOffers' => {
        'data': {
          'node': {
            'offers': [
              for (final (kind, id, name) in [
                ('BUY', 2, 'Apple TV Store'),
                ('ADS', 73, 'Tubi'),
                ('FLATRATE', 8, 'Netflix'),
                ('FLATRATE', 8, 'Netflix'),
                ('FREE', 300, 'Pluto'),
              ])
                {
                  'monetizationType': kind,
                  'package': {
                    'packageId': id,
                    'clearName': name,
                    'shortName': name.substring(0, 3).toLowerCase(),
                  },
                },
            ],
          },
        },
      },
      'GetClips' => {
        'data': {
          'node': {
            'content': {
              'clips': [
                {'externalId': 'vimeo1', 'provider': 'VIMEO'},
                {'externalId': 'yt1', 'provider': 'YOUTUBE'},
                {'externalId': 'yt2', 'provider': 'YOUTUBE'},
              ],
            },
          },
        },
      },
      _ => throw StateError('unexpected ${body['operationName']}'),
    };
  }

  return (call: call, calls: calls);
}

void main() {
  group('JustWatchTitles', () {
    test(
      'search: JustWatch\'s own ids, the IMDb id, its genre names',
      () async {
        final net = _justWatch();
        final found = await JustWatchTitles(
          'BR',
          'pt',
          net.call,
        ).search(MediaType.series, 'show');
        final ask = net.calls.last;
        expect(ask['operationName'], 'GetPopularTitles');
        expect((ask['variables'] as Map)['filter'], {
          'searchQuery': 'show',
          'objectTypes': ['SHOW'],
        });
        final first = found.first;
        expect(
          (first.id, first.imdbId, first.genre),
          ('ts0', 'ttts0', 'Drama'),
        );
        expect(
          first.posterUrl,
          'https://images.justwatch.com/poster/ts0/s332/p.jpg',
        );
      },
    );

    test('recommendations: what JustWatch finds alike; nothing for a title '
        'not under its ids, without asking', () async {
      final net = _justWatch();
      final jw = JustWatchTitles('BR', 'pt', net.call);
      final like = await jw.recommendations(
        const MediaItem(type: MediaType.movie, id: 'tm7', title: 'Seven'),
      );
      expect(like.single.id, 'tm70');
      expect(net.calls.last['variables'], {
        'id': 'tm7',
        'country': 'BR',
        'language': 'pt',
      });
      final asked = net.calls.length;
      expect(
        await jw.recommendations(
          const MediaItem(type: MediaType.movie, id: '550', title: 'TMDB'),
        ),
        isEmpty,
      );
      expect(net.calls.length, asked);
    });

    test('watchProviders: subscriptions, free, then with ads, each once; no '
        'store', () async {
      final jw = JustWatchTitles('BR', 'pt', _justWatch().call);
      final on = await jw.watchProviders(
        const MediaItem(type: MediaType.movie, id: 'tm7', title: 'Seven'),
        'BR',
      );
      expect([for (final p in on) p.id], [8, 300, 73]);
      expect(on.first.key, 'net');
    });

    test('trailer: the first YouTube clip', () async {
      final jw = JustWatchTitles('BR', 'pt', _justWatch().call);
      expect(
        await jw.trailer(
          const MediaItem(type: MediaType.series, id: 'ts7', title: 'Seven'),
        ),
        'yt1',
      );
    });
  });

  group('the source', () {
    test('never chosen, JustWatch without a key and TMDB with one; a choice '
        'stands either way', () async {
      SharedPreferences.setMockInitialValues({});
      final s = await Settings.load();
      expect(s.justWatch, isTrue);
      s.tmdbKey = 'KEY';
      expect(s.justWatch, isFalse);
      s.titleSource = 'justwatch';
      expect(s.justWatch, isTrue);
      s
        ..titleSource = 'tmdb'
        ..tmdbKey = '';
      expect(s.justWatch, isFalse);
    });

    test('without a key the home fills from JustWatch alone: rows, '
        'suggestions and no TMDB call', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await Settings.load()
        ..country = 'BR';
      final net = _justWatch();
      final tmdbCalls = <Uri>[];
      final source = TmdbSource(
        settings,
        MemStore(),
        fetch: (uri, {headers = const {}}) async {
          tmdbCalls.add(uri);
          throw StateError('TMDB asked');
        },
        post: net.call,
      );
      await source.refresh();
      expect(source.error, isNull);
      expect(source.movies.map((i) => i.id), ['tm0', 'tm1', 'tm2', 'tm3']);
      expect(source.series.map((i) => i.id), ['ts0', 'ts1', 'ts2', 'ts3']);
      expect(source.recommended.map((i) => i.id), contains('tm00'));
      expect(source.canAsk, isTrue);
      expect(tmdbCalls.where((u) => u.host == 'api.themoviedb.org'), isEmpty);
    });

    test('switching source keeps the TMDB key: back on TMDB, it asks with it '
        'again', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await Settings.load()
        ..tmdbKey = 'KEY'
        ..titleSource = 'justwatch';
      await settings.save();
      final again = await Settings.load();
      expect((again.tmdbKey, again.source), ('KEY', 'justwatch'));
      again.titleSource = 'tmdb';
      expect((again.source, again.titlesReady), ('tmdb', true));
    });

    test('to TMDB without a key, JustWatch\'s rows go and the home says a '
        'key is needed', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await Settings.load();
      final source = TmdbSource(settings, MemStore(), post: _justWatch().call);
      await source.refresh();
      expect(source.movies, isNotEmpty);
      settings.titleSource = 'tmdb';
      await settings.save();
      await pumpEventQueue();
      expect(source.movies, isEmpty);
      expect(source.error, TmdbError.noKey);
    });

    test(
      'what JustWatch cannot say of a TMDB title is not kept for TMDB',
      () async {
        SharedPreferences.setMockInitialValues({});
        final settings = await Settings.load();
        final store = MemStore();
        const fight = MediaItem(
          type: MediaType.movie,
          id: '550',
          title: 'Fight',
        );
        final jw = TmdbSource(settings, store, post: _justWatch().call);
        expect(await jw.imdbIdFor(fight), isNull);
        settings
          ..tmdbKey = 'KEY'
          ..titleSource = 'tmdb';
        final tmdb = TmdbSource(
          settings,
          store,
          fetch: (uri, {headers = const {}}) async => {'imdb_id': 'tt0137523'},
          post: _justWatch().call,
        );
        expect(await tmdb.imdbIdFor(fight), 'tt0137523');
      },
    );

    test('a suggestion JustWatch fails on leaves the others', () async {
      final net = _justWatch();
      var n = 0;
      Future<Map<String, dynamic>> flaky(
        Uri uri,
        Map<String, dynamic> body, {
        Map<String, String> headers = const {},
      }) {
        if (body['operationName'] == 'GetSimilar' && n++ == 0) {
          throw StateError('timeout');
        }
        return net.call(uri, body);
      }

      final picks = await JustWatchTitles(
        'BR',
        'pt',
        flaky,
      ).popular(MediaType.movie);
      expect(picks.map((i) => i.id), ['tm10', 'tm20']);
    });

    test('TMDB chosen without a key still says so', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = await Settings.load()
        ..titleSource = 'tmdb';
      final source = TmdbSource(settings, MemStore(), post: _justWatch().call);
      await source.refresh();
      expect(source.error, TmdbError.noKey);
      expect(source.canAsk, isFalse);
    });
  });
}
