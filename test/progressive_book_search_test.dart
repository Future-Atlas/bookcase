import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:sharemarium/models/book.dart';
import 'package:sharemarium/api/ndl_api.dart';
import 'package:sharemarium/api/rakuten_api.dart';
import 'package:sharemarium/repositories/book_repository.dart';

Book candidate(int index, {String? title, bool adult = false}) => Book(
  id: 'book-$index', isbn: '', title: title ?? '村上春樹の本 $index',
  author: '著者', publisher: '出版社', pubDate: '', coverUrl: '',
  adultContentFlag: adult,
);

const empty = NdlSearchBatch(books: [], rawCount: 0, hasMore: false);

void main() {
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
