import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:sharemarium/models/book.dart';
import 'package:sharemarium/api/ndl_api.dart';
import 'package:sharemarium/api/rakuten_api.dart';
import 'package:sharemarium/repositories/book_repository.dart';

Book candidate(int index, {
  String? title, String author = '著者', String publisher = '出版社',
  bool adult = false,
}) => Book(
  id: 'book-$index', isbn: '', title: title ?? '村上春樹の本 $index',
  author: author, publisher: publisher, pubDate: '', coverUrl: '',
  adultContentFlag: adult,
);

const empty = NdlSearchBatch(books: [], rawCount: 0, hasMore: false);

void main() {
  test('publisher target only accepts partial matches in publisher metadata', () {
    final titleMatch = candidate(1, title: '講談社の歴史');
    final authorMatch = candidate(2, author: '講談社編集部');
    final publisherMatch = candidate(3, publisher: '講談社');
    for (final book in [titleMatch, authorMatch]) {
      expect(BookRepository.matchesSearchQuery(book, '講談',
          target: BookSearchTarget.publisher), isFalse);
    }
    expect(BookRepository.matchesSearchQuery(publisherMatch, '講談',
        target: BookSearchTarget.publisher), isTrue);
  });

  test('publisher mode queries only publisherName and keeps equal matches in order', () async {
    final calls = <String>[];
    final repo = BookRepository(
      stagingRakuten: true,
      rakutenBookEnricher: (books) async => books,
      progressiveRakutenFetcher: (endpoint, keyword, field, page, count) async {
        expect(field, 'publisherName');
        calls.add(endpoint);
        return RakutenKeywordSearchBatch(
          books: endpoint == 'book' ? [
            candidate(1, title: '講談社の歴史'),
            candidate(2, publisher: '講談社インターナショナル'),
            candidate(3, publisher: '講談社'),
          ] : [],
          hasMore: false,
        );
      },
      fieldFetcher: (field, term, provider, start, count) async {
        expect(field, BookSearchField.publisher);
        return provider == NdlApi.national && term == '講談'
            ? NdlSearchBatch(
                books: [candidate(4, publisher: '講談社')],
                rawCount: 1, hasMore: false,
              )
            : empty;
      },
    );
    final result = await repo.createProgressiveSearch('講談',
        target: BookSearchTarget.publisher).loadNext(
          isCancelled: () => false, onBooks: (_) {},
        );
    expect(calls, ['book', 'foreign']);
    expect(result.books.map((book) => book.id), ['book-2', 'book-3', 'book-4']);
  });


  test('kana fallback is generic, bidirectional and preserves mixed scripts', () {
    expect(RakutenApi.buildKanaSearchKeywordVariants('なると'), ['なると', 'ナルト']);
    expect(RakutenApi.buildKanaSearchKeywordVariants('ナルト'), ['ナルト', 'なると']);
    expect(RakutenApi.buildKanaSearchKeywordVariants('あんでぃ・うぃあー'),
        ['あんでぃ・うぃあー', 'アンディ・ウィアー']);
    expect(RakutenApi.buildKanaSearchKeywordVariants('蜘蛛の糸'), ['蜘蛛の糸']);
    expect(RakutenApi.buildKanaSearchKeywordVariants('ONE PIECE'), ['ONE PIECE']);
  });

  test('title mode recovers NARUTO via a katakana request before other providers', () async {
    final calls = <String>[];
    final emitted = <Book>[];
    final repo = BookRepository(
      stagingRakuten: true,
      rakutenBookEnricher: (books) async => books,
      progressiveRakutenFetcher: (endpoint, keyword, field, page, count) async {
        expect(endpoint, 'book');
        expect(field, 'title');
        calls.add(keyword);
        return RakutenKeywordSearchBatch(
          books: keyword == 'なると'
              ? [candidate(0, title: '大人になると')]
              : List.generate(12, (i) => candidate(i + 1, title: 'NARUTO―ナルト― $i')),
          hasMore: false,
        );
      },
      fieldFetcher: (_, __, ___, ____, _____) async => empty,
    );
    final result = await repo.createProgressiveSearch('なると',
        target: BookSearchTarget.title).loadNext(
          isCancelled: () => false, onBooks: emitted.addAll,
        );
    expect(calls, ['なると', 'ナルト']);
    expect(result.books.length, 10);
    expect(emitted.first.title, '大人になると');
    expect(emitted.skip(1).every((book) => book.title.contains('ナルト')), isTrue);
  });

  test('author mode can fall back from katakana to hiragana without changing field', () async {
    final calls = <String>[];
    final repo = BookRepository(
      stagingRakuten: true,
      rakutenBookEnricher: (books) async => books,
      progressiveRakutenFetcher: (endpoint, keyword, field, page, count) async {
        expect(endpoint, 'book');
        expect(field, 'author');
        calls.add(keyword);
        return RakutenKeywordSearchBatch(
          books: keyword == 'くどうなおこ'
              ? List.generate(10, (i) => candidate(i, title: '作品 $i', author: 'くどうなおこ'))
              : [],
          hasMore: false,
        );
      },
    );
    final result = await repo.createProgressiveSearch('クドウナオコ',
        target: BookSearchTarget.author).loadNext(
          isCancelled: () => false, onBooks: (_) {},
        );
    expect(calls, ['クドウナオコ', 'くどうなおこ']);
    expect(result.books.length, 10);
  });

  test('NDL fallback uses the same kana spelling variants and field', () async {
    final calls = <String>[];
    final repo = BookRepository(
      stagingRakuten: false,
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) async {
        expect(field, BookSearchField.title);
        expect(provider, NdlApi.national);
        expect(count, 100);
        calls.add(term);
        return NdlSearchBatch(
          books: term == 'ナルト'
              ? List.generate(10, (i) => candidate(i, title: 'NARUTO―ナルト― $i'))
              : [],
          rawCount: term == 'ナルト' ? 10 : 0,
          hasMore: false,
        );
      },
    );
    final result = await repo.createProgressiveSearch('なると',
        target: BookSearchTarget.title).loadNext(
          isCancelled: () => false, onBooks: (_) {},
        );
    expect(calls, ['なると', 'ナルト']);
    expect(result.books.length, 10);
  });

  test('a full first kana result avoids any extra spelling request', () async {
    var calls = 0;
    final repo = BookRepository(
      stagingRakuten: true,
      rakutenBookEnricher: (books) async => books,
      progressiveRakutenFetcher: (endpoint, keyword, field, page, count) async {
        calls++;
        expect(keyword, 'なると');
        expect(field, 'title');
        return RakutenKeywordSearchBatch(
          books: List.generate(10, (i) => candidate(i, title: 'なると $i')),
          hasMore: false,
        );
      },
    );
    final result = await repo.createProgressiveSearch('なると',
        target: BookSearchTarget.title).loadNext(
          isCancelled: () => false, onBooks: (_) {},
        );
    expect(result.books.length, 10);
    expect(calls, 1);
  });

  test('previously missing author and title are recoverable in the explicit search path', () async {
    for (final (query, target, field) in [
      ('芥川', BookSearchTarget.author, BookSearchField.author),
      ('ストーリーの解剖学', BookSearchTarget.title, BookSearchField.title),
    ]) {
      final repo = BookRepository(
        stagingRakuten: true,
        rakutenBookEnricher: (books) async => books,
        progressiveRakutenFetcher: (endpoint, keyword, apiField, page, count) async {
          expect(apiField, field.apiName);
          return const RakutenKeywordSearchBatch(books: [], hasMore: false);
        },
        fieldFetcher: (actual, term, provider, start, count) async {
          expect(actual, field);
          if (term != query || provider != NdlApi.national) return empty;
          return NdlSearchBatch(
            books: [candidate(1,
              title: target == BookSearchTarget.title ? query : '羅生門',
              author: target == BookSearchTarget.author ? '芥川龍之介' : '著者',
            )],
            rawCount: 1, hasMore: false,
          );
        },
      );
      final result = await repo.createProgressiveSearch(query, target: target).loadNext(
        isCancelled: () => false, onBooks: (_) {},
      );
      expect(result.books.length, 1);
      expect(result.hasMore, isFalse);
      expect(result.temporarilyUnavailable, isFalse);
    }
  });

  test('羅生門 title match is visible before weaker matches in the first window', () async {
    var requests = 0;
    final repo = BookRepository(
      stagingRakuten: true,
      rakutenBookEnricher: (books) async => books,
      progressiveRakutenFetcher: (endpoint, keyword, field, page, count) async {
        requests++;
        expect(endpoint, 'book');
        expect(keyword, '羅生門');
        expect(field, 'title');
        return RakutenKeywordSearchBatch(
          books: [
            ...List.generate(29, (i) => candidate(i,
                title: '羅生門を読む $i')),
            candidate(30, title: '羅生門', author: '芥川龍之介'),
            candidate(31, title: '芥川龍之介', author: '羅生門'),
          ],
          hasMore: false,
        );
      },
    );
    final result = await repo.createProgressiveSearch('羅生門',
        target: BookSearchTarget.title).loadNext(
          isCancelled: () => false, onBooks: (_) {},
        );
    expect(requests, 1);
    expect(result.books.length, 10);
    expect(result.books.first.title, '羅生門');
    expect(result.books.every((book) => book.title.contains('羅生門')), isTrue);
  });


  test('explicit target only matches the selected metadata field', () {
    final titleOnly = candidate(1, title: '村上春樹を読む');
    final authorOnly = candidate(2, title: 'ノルウェイの森', author: '村上春樹');
    expect(BookRepository.matchesSearchQuery(titleOnly, '村上',
        target: BookSearchTarget.author), isFalse);
    expect(BookRepository.matchesSearchQuery(authorOnly, '村上',
        target: BookSearchTarget.author), isTrue);
    expect(BookRepository.matchesSearchQuery(authorOnly, '村上',
        target: BookSearchTarget.title), isFalse);
    expect(BookRepository.matchesSearchQuery(titleOnly, '村上',
        target: BookSearchTarget.title), isTrue);
  });

  test('author mode queries only author and prioritizes exact matches', () async {
    final calls = <String>[];
    final repo = BookRepository(
      stagingRakuten: true,
      rakutenBookEnricher: (books) async => books,
      progressiveRakutenFetcher: (endpoint, keyword, field, page, count) async {
        calls.add('$endpoint:$field');
        expect(field, 'author');
        return RakutenKeywordSearchBatch(
          books: endpoint == 'book' ? [
            candidate(1, title: '村上を読む'),
            candidate(2, title: '本A', author: '村上春樹'),
            candidate(3, title: '本B', author: '村上'),
          ] : [],
          hasMore: false,
        );
      },
      fieldFetcher: (field, term, provider, start, count) async {
        expect(field, BookSearchField.author);
        return empty;
      },
    );
    final result = await repo.createProgressiveSearch('村上',
        target: BookSearchTarget.author).loadNext(
          isCancelled: () => false, onBooks: (_) {},
        );
    expect(calls, ['book:author', 'foreign:author']);
    expect(result.books.map((book) => book.id), ['book-3', 'book-2']);
  });

  test('kanji title mode does not infer author priority', () async {
    final repo = BookRepository(
      stagingRakuten: true,
      rakutenBookEnricher: (books) async => books,
      progressiveRakutenFetcher: (endpoint, keyword, field, page, count) async {
        expect(endpoint, 'book');
        expect(field, 'title');
        return RakutenKeywordSearchBatch(
          books: List.generate(10, (i) => candidate(i, title: '三体 $i')),
          hasMore: false,
        );
      },
    );
    final result = await repo.createProgressiveSearch('三体',
        target: BookSearchTarget.title).loadNext(
          isCancelled: () => false, onBooks: (_) {},
        );
    expect(result.books.length, 10);
  });


  test('normalized partial matching excludes unrelated works', () {
    expect(BookRepository.matchesSearchQuery(candidate(1), '村上'), isTrue);
    expect(BookRepository.matchesSearchQuery(candidate(2, title: 'ONE-PIECE'), 'ONE PIECE'), isTrue);
    expect(BookRepository.matchesSearchQuery(candidate(3, title: '夏目漱石'), '村上'), isFalse);
    expect(BookRepository.rankSearchResults([candidate(2, title: 'ONE-PIECE')], 'ONE PIECE').length, 1);
  });

  test('publishes first matches before next request completes and fills ten', () async {
    final firstShown = Completer<void>();
    final nextResponse = Completer<RakutenKeywordSearchBatch>();
    var calls = 0;
    final repo = BookRepository(
      stagingRakuten: true,
      rakutenBookEnricher: (books) async => books,
      progressiveRakutenFetcher: (endpoint, keyword, field, page, count) async {
        expect(count, 30);
        calls++;
        if (calls == 1) return RakutenKeywordSearchBatch(
          books: [candidate(1), candidate(2, adult: true), candidate(3, title: '夏目漱石')],
          hasMore: true,
        );
        return nextResponse.future;
      },
      fieldFetcher: (_, __, ___, ____, _____) async => empty,
    );
    final emitted = <Book>[];
    final session = repo.createProgressiveSearch('村上');
    final work = session.loadNext(
      isCancelled: () => false,
      onBooks: (books) {
        emitted.addAll(books);
        if (!firstShown.isCompleted) firstShown.complete();
      },
    );
    await firstShown.future;
    expect(emitted.map((b) => b.id), ['book-1']);
    nextResponse.complete(RakutenKeywordSearchBatch(
      books: List.generate(12, (i) => candidate(i + 4)), hasMore: false,
    ));
    final result = await work;
    expect(result.books.length, 10);
    expect(emitted.length, 10);
    expect(calls, 2);
  });

  test('NDL searches successive 100-record windows after sparse results', () async {
    final requests = <int>[];
    final repo = BookRepository(
      stagingRakuten: false,
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) async {
        expect(count, 100);
        if (field != BookSearchField.author ||
            provider != NdlApi.national) return empty;
        requests.add(start);
        return NdlSearchBatch(
          books: start < 201 ? [] : List.generate(10, (i) => candidate(i + 1)),
          rawCount: 100, hasMore: start < 201,
        );
      },
    );
    final found = await repo.createProgressiveSearch('村上').loadNext(
      isCancelled: () => false, onBooks: (_) {},
    );
    expect(found.books.length, 10);
    expect(requests, [1, 101, 201]);
  });

  test('spare matching candidates are reused before further calls', () async {
    var calls = 0;
    final repo = BookRepository(
      stagingRakuten: true,
      rakutenBookEnricher: (books) async => books,
      progressiveRakutenFetcher: (_, __, ___, ____, count) async {
        calls++;
        return RakutenKeywordSearchBatch(
          books: List.generate(count, (i) => candidate(i + 1)), hasMore: false,
        );
      },
    );
    final session = repo.createProgressiveSearch('村上');
    final shown = <Book>[];
    for (var page = 0; page < 3; page++) {
      final result = await session.loadNext(
        isCancelled: () => false, onBooks: shown.addAll,
      );
      expect(result.books.length, 10);
    }
    expect(calls, 1);
    expect(shown.map((book) => book.id).toSet().length, 30);
  });

  test('already displayed local books do not consume remote result slots', () async {
    final local = candidate(1, title: '鬼滅の刃 1');
    final repository = BookRepository(
      stagingRakuten: true,
      rakutenBookEnricher: (books) async => books,
      progressiveRakutenFetcher: (_, __, ___, ____, _____) async =>
          RakutenKeywordSearchBatch(
            books: [local, candidate(2, title: '鬼滅の刃 2')],
            hasMore: false,
          ),
      fieldFetcher: (_, __, ___, ____, _____) async => empty,
    );
    final session = repository.createProgressiveSearch('鬼滅',
        target: BookSearchTarget.title);
    session.excludeAlreadyShown([local]);
    final result = await session.loadNext(
      count: 1, isCancelled: () => false, onBooks: (_) {},
    );
    expect(result.books.map((book) => book.id), ['book-2']);
  });

  test('exhausted sources return fewer than ten instead of looping', () async {
    final repo = BookRepository(
      stagingRakuten: false,
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (_, __, ___, ____, _____) async => empty,
    );
    final result = await repo.createProgressiveSearch('村上').loadNext(
      isCancelled: () => false, onBooks: (_) => fail('unexpected book'),
    );
    expect(result.books, isEmpty);
    expect(result.hasMore, isFalse);
    expect(result.temporarilyUnavailable, isFalse);
  });

  test('cancelled query never publishes or starts another upstream request', () async {
    final response = Completer<RakutenKeywordSearchBatch>();
    var calls = 0;
    var cancelled = false;
    final repo = BookRepository(
      stagingRakuten: true,
      rakutenBookEnricher: (books) async => books,
      progressiveRakutenFetcher: (_, __, ___, ____, _____) {
        calls++;
        return response.future;
      },
    );
    final work = repo.createProgressiveSearch('村上').loadNext(
      isCancelled: () => cancelled,
      onBooks: (_) => fail('stale result was displayed'),
    );
    cancelled = true;
    response.complete(RakutenKeywordSearchBatch(books: [candidate(1)], hasMore: true));
    await work;
    expect(calls, 1);
  });

  test('partial results survive an outage and retry fills only remaining quota', () async {
    var calls = 0;
    var outage = true;
    final repo = BookRepository(
      stagingRakuten: true,
      rakutenBookEnricher: (books) async => books,
      progressiveRakutenFetcher: (_, __, ___, ____, _____) async {
        calls++;
        if (calls == 1) return RakutenKeywordSearchBatch(books: [candidate(1)], hasMore: true);
        if (outage) throw StateError('temporary failure');
        return RakutenKeywordSearchBatch(books: List.generate(20, (i) => candidate(i + 2)), hasMore: false);
      },
      fieldFetcher: (_, __, ___, ____, _____) async => empty,
    );
    final session = repo.createProgressiveSearch('村上');
    final first = await session.loadNext(isCancelled: () => false, onBooks: (_) {});
    expect(first.books.length, 1);
    expect(first.temporarilyUnavailable, isTrue);
    outage = false;
    final retry = await session.loadNext(isCancelled: () => false, onBooks: (_) {});
    expect(retry.books.length, 9);
    expect(retry.temporarilyUnavailable, isFalse);
  });
}
