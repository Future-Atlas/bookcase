import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:sharemarium/models/book.dart';
import 'package:sharemarium/api/ndl_api.dart';
import 'package:sharemarium/api/rakuten_api.dart';
import 'package:sharemarium/repositories/book_repository.dart';

Book candidate(int index, {
  String? title, String author = '著者', String publisher = '出版社',
  String isbn = '', bool adult = false,
}) => Book(
  id: 'book-$index', isbn: isbn, title: title ?? '村上春樹の本 $index',
  author: author, publisher: publisher, pubDate: '2020', coverUrl: '',
  catalogSource: 'ndl', adultContentFlag: adult,
);

const empty = NdlSearchBatch(books: [], rawCount: 0, hasMore: false);
NdlSearchBatch batch(List<Book> books) =>
    NdlSearchBatch(books: books, rawCount: books.length, hasMore: false);

void main() {
  test('NDL requests 50 candidates first, preserves provider order, retains unused books', () async {
    final calls = <String>[];
    final repo = BookRepository(
      stagingRakuten: true,
      rakutenBookEnricher: (books) async => books,
      progressiveRakutenFetcher: (_, __, ___, ____, _____) async {
        fail('Rakuten keyword search must not run');
      },
      fieldFetcher: (field, term, provider, start, count) async {
        expect(field, BookSearchField.title);
        expect(provider, NdlApi.interactiveCatalog);
        expect(start, 1);
        expect(count, 50);
        calls.add(term);
        return batch([
          ...List.generate(49, (i) => candidate(i, title: '村上春樹 $i')),
          candidate(49, title: '村上'),
        ]);
      },
    );
    final session = repo.createProgressiveSearch('村上', target: BookSearchTarget.title);
    final first = await session.loadNext(isCancelled: () => false, onBooks: (_) {});
    final second = await session.loadNext(isCancelled: () => false, onBooks: (_) {});
    expect(first.books.length, 10);
    expect(first.books.first.id, 'book-0');
    expect(first.books.last.id, 'book-9');
    expect(second.books.length, 10);
    expect(second.books.first.id, 'book-10');
    expect([...first.books, ...second.books].map((b) => b.id).toSet().length, 20);
    expect(calls, ['村上']);
  });

  test('fetches the next 50 candidates only after the previous window is consumed', () async {
    final requests = <(int, int)>[];
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) async {
        expect(field, BookSearchField.title);
        expect(term, '村上');
        expect(provider, NdlApi.interactiveCatalog);
        expect(count, 50);
        requests.add((start, count));
        return NdlSearchBatch(
          books: List.generate(count, (i) => candidate(start - 1 + i)),
          rawCount: count,
          hasMore: start == 1,
        );
      },
    );
    final session = repo.createProgressiveSearch('村上', target: BookSearchTarget.title);
    final displayed = <Book>[];
    for (var page = 0; page < 5; page++) {
      final result = await session.loadNext(
        isCancelled: () => false, onBooks: displayed.addAll,
      );
      expect(result.books.map((b) => b.id),
          List.generate(10, (i) => 'book-${page * 10 + i}'));
      expect(result.hasMore, isTrue);
      expect(requests, [(1, 50)]);
    }
    final sixth = await session.loadNext(
      isCancelled: () => false, onBooks: displayed.addAll,
    );
    expect(requests, [(1, 50), (51, 50)]);
    expect(sixth.books.map((b) => b.id),
        List.generate(10, (i) => 'book-${50 + i}'));
    expect(displayed.map((b) => b.id).toSet().length, 60);
  });

  test('raw offset advances past filtered records and never requests beyond 500', () async {
    final requests = <(int, int)>[];
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) async {
        requests.add((start, count));
        final rawCount = start == 1 ? 23 : count;
        // No usable books in these windows, but raw records still occupy
        // OpenSearch slots. Force the final request to have fewer than 50.
        return NdlSearchBatch(books: const [], rawCount: rawCount, hasMore: true);
      },
    );
    final session = repo.createProgressiveSearch('村上', target: BookSearchTarget.title);
    final result = await session.loadNext(
      isCancelled: () => false, onBooks: (_) {},
    );
    expect(requests.first, (1, 50));
    expect(requests[1], (24, 50));
    expect(requests.last, (474, 27));
    expect(requests.every((r) => r.$2 <= 50 && r.$1 + r.$2 <= 501), isTrue);
    expect(result.books, isEmpty);
    expect(result.hasMore, isFalse);
  });

  test('explicit targets pass the chosen field to NDL without local metadata filtering', () async {
    for (final (target, field) in [
      (BookSearchTarget.title, BookSearchField.title),
      (BookSearchTarget.author, BookSearchField.author),
      (BookSearchTarget.publisher, BookSearchField.publisher),
    ]) {
      final repo = BookRepository(
        rakutenBookEnricher: (books) async => books,
        fieldFetcher: (actual, term, provider, start, count) async {
          expect(actual, field);
          if (provider != NdlApi.interactiveCatalog || term != '村上') return empty;
          return batch([
            candidate(1, title: '村上の本'),
            candidate(2, title: '別の本', author: '村上春樹'),
            candidate(3, title: '別の本', publisher: '村上出版'),
          ]);
        },
      );
      final result = await repo.createProgressiveSearch('村上', target: target)
          .loadNext(isCancelled: () => false, onBooks: (_) {});
      // NDL may match reading forms or other indexed metadata that are
      // not present literally in the display fields. Trust its result set.
      expect(result.books.map((book) => book.id), ['book-1', 'book-2', 'book-3']);
    }
  });

  test('kana variants are generic, bidirectional, and retain mixed text', () {
    expect(RakutenApi.buildKanaSearchKeywordVariants('なると'), ['なると', 'ナルト']);
    expect(RakutenApi.buildKanaSearchKeywordVariants('ナルト'), ['ナルト', 'なると']);
    expect(RakutenApi.buildKanaSearchKeywordVariants('蜘蛛の糸'), ['蜘蛛の糸']);
  });

  test('alternate kana queried only when first 50-candidate window cannot fill ten', () async {
    final calls = <String>[];
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) async {
        expect(field, BookSearchField.title);
        expect(provider, NdlApi.interactiveCatalog);
        expect(count, 50);
        calls.add(term);
        return term == 'なると'
            ? batch([candidate(0, title: '大人になると')])
            : batch(List.generate(10, (i) => candidate(i + 1, title: 'NARUTO―ナルト― $i')));
      },
    );
    final session = repo.createProgressiveSearch('なると', target: BookSearchTarget.title);
    final shown = <Book>[];
    final result = await session.loadNext(isCancelled: () => false, onBooks: shown.addAll);
    expect(calls, ['なると', 'ナルト']);
    expect(result.books.length, 10);
    expect(shown.first.title, '大人になると');
  });

  test('shortened fallback accepts corrected title without matching original typo', () async {
    final calls = <String>[];
    const query = 'ストーリーの解剖学学';
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) async {
        expect(field, BookSearchField.title);
        expect(count, 50);
        calls.add(term);
        if (term == query) return empty;
        expect(term, 'ストーリーの');
        return batch([candidate(1, title: 'ストーリーの解剖学')]);
      },
    );
    final result = await repo.createProgressiveSearch(query, target: BookSearchTarget.title)
        .loadNext(isCancelled: () => false, onBooks: (_) {});
    expect(calls, [query, 'ストーリーの']);
    expect(result.books.single.title, 'ストーリーの解剖学');
  });

  test('a full normal result does not issue spelling or shortened fallback requests', () async {
    final calls = <String>[];
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) async {
        calls.add(term);
        return batch(List.generate(20, (i) => candidate(i)));
      },
    );
    const query = 'ストーリーの解剖学';
    final session = repo.createProgressiveSearch(query, target: BookSearchTarget.title);
    final first = await session.loadNext(isCancelled: () => false, onBooks: (_) {});
    final second = await session.loadNext(isCancelled: () => false, onBooks: (_) {});
    expect(first.books.length, 10);
    expect(second.books.length, 10);
    expect(calls, [query]);
  });

  test('display is not blocked by supplement lookup and core metadata remains NDL', () async {
    final waiting = Completer<Book?>();
    final received = <Book>[];
    final shown = <Book>[];
    final calls = <String>[];
    const isbn = '9784065281499';
    final original = candidate(1, title: '村上の本', isbn: isbn);
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books.map((b) =>
        b.copyWith(description: 'other metadata', coverUrl: 'https://cover.openbd.jp/x.jpg')
      ).toList(),
      fieldFetcher: (field, term, provider, start, count) async =>
          provider == NdlApi.interactiveCatalog ? batch([original]) : empty,
      searchCoverFetcher: (isbn) {
        calls.add(isbn);
        return waiting.future;
      },
    );
    final result = await repo.createProgressiveSearch('村上', target: BookSearchTarget.title)
        .loadNext(isCancelled: () => false, onBooks: shown.addAll, onCover: received.add);
    expect(result.books.length, 1);
    expect(shown.single.coverUrl, isEmpty);
    expect(shown.single.description, original.description);
    expect(calls, [isbn]);
    expect(received, isEmpty);
    waiting.complete(original.copyWith(
      title: 'Rakuten title', author: 'other author', itemPrice: 999,
      catalogSource: 'rakuten', description: '楽天の内容紹介',
      ratingAvg: 4.5, reviewCount: 12,
      coverUrl: 'https://thumbnail.image.rakuten.co.jp/book.jpg',
      coverSource: 'rakuten',
      coverAttributionUrl: 'https://books.rakuten.co.jp/rb/123/',
    ));
    await Future<void>.delayed(Duration.zero);
    expect(received.single.title, original.title);
    expect(received.single.author, original.author);
    expect(received.single.itemPrice, original.itemPrice);
    expect(received.single.catalogSource, 'ndl');
    expect(received.single.coverSource, 'rakuten');
    expect(received.single.description, '楽天の内容紹介');
    expect(received.single.descriptionFromRakuten, isTrue);
    expect(received.single.ratingAvg, 4.5);
    expect(received.single.reviewCount, 12);
    expect(received.single.rakutenSupplementUrl, 'https://books.rakuten.co.jp/rb/123/');
  });

  test('fresh verified Rakuten artwork is reused immediately without changing NDL metadata', () async {
    const isbn = '9784101010014';
    final original = candidate(1, title: '羅生門', isbn: isbn);
    final rakuten = original.copyWith(
      title: 'Other metadata',
      description: 'Cached synopsis', ratingAvg: 4.2, reviewCount: 7,
      catalogSource: 'rakuten',
      catalogFetchedAt: DateTime.now().toUtc(),
      coverSource: 'rakuten',
      coverUrl: 'https://thumbnail.image.rakuten.co.jp/cached.jpg',
      coverAttributionUrl: 'https://books.rakuten.co.jp/rb/123/',
    );
    RakutenApi.rememberSearchCover(rakuten);
    // Older, missing or unverified artwork cannot overwrite the cache.
    RakutenApi.rememberSearchCover(rakuten.copyWith(
      coverUrl: '', description: '', ratingAvg: 0, reviewCount: 0,
      catalogFetchedAt: DateTime.now().toUtc(),
    ));
    RakutenApi.rememberSearchCover(rakuten.copyWith(
      coverUrl: 'https://thumbnail.image.rakuten.co.jp/old.jpg',
      catalogFetchedAt: DateTime.now().toUtc().subtract(const Duration(minutes: 6)),
    ));
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (_, __, ___, ____, _____) async => batch([original]),
    );
    final shown = <Book>[];
    final lateCovers = <Book>[];
    await repo.createProgressiveSearch('羅生門', target: BookSearchTarget.title)
        .loadNext(isCancelled: () => false, onBooks: shown.addAll, onCover: lateCovers.add);
    expect(shown.single.coverUrl, rakuten.coverUrl);
    expect(shown.single.title, original.title);
    expect(shown.single.catalogSource, 'ndl');
    expect(shown.single.description, 'Cached synopsis');
    expect(shown.single.ratingAvg, 4.2);
    expect(shown.single.reviewCount, 7);
    expect(lateCovers, isEmpty);
  });

  test('caption and review aggregates are accepted without an image', () async {
    final original = candidate(1, isbn: '9784065281499').copyWith(description: 'NDL note');
    final product = original.copyWith(
      catalogSource: 'rakuten', title: 'Different title',
      description: '楽天のあらすじ', ratingAvg: 4.7, reviewCount: 9,
      coverAttributionUrl: 'https://books.rakuten.co.jp/rb/456/',
    );
    final received = <Book>[];
    final calls = <String>[];
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (_, __, ___, ____, _____) async => batch([original]),
      searchCoverFetcher: (isbn) async { calls.add(isbn); return product; },
    );
    await repo.createProgressiveSearch('村上', target: BookSearchTarget.title)
        .loadNext(isCancelled: () => false, onBooks: (_) {}, onCover: received.add);
    await Future<void>.delayed(Duration.zero);
    expect(calls, [original.isbn]);
    expect(received.single.coverUrl, isEmpty);
    expect(received.single.title, original.title);
    expect(received.single.description, product.description);
    expect(received.single.ratingAvg, 4.7);
    expect(received.single.reviewCount, 9);
    expect(received.single.rakutenSupplementUrl, product.coverAttributionUrl);
  });

  test('missing fields and wrong editions never replace or fabricate metadata', () {
    final original = candidate(1, isbn: '9784065281499').copyWith(description: 'NDL note');
    final product = original.copyWith(
      catalogSource: 'rakuten', description: ' ',
      ratingAvg: 0, reviewCount: 0,
      coverSource: 'rakuten',
      coverUrl: 'https://thumbnail.image.rakuten.co.jp/book.jpg',
      coverAttributionUrl: 'https://books.rakuten.co.jp/rb/123/',
    );
    final supplemented = RakutenApi.attachSearchSupplement(original, product)!;
    expect(supplemented.description, 'NDL note');
    expect(supplemented.descriptionFromRakuten, isFalse);
    expect(supplemented.hasReviewRating, isFalse);
    expect(supplemented.reviewCount, 0);
    expect(RakutenApi.attachSearchSupplement(original,
        product.copyWith(isbn: '9784101010014')), isNull);
    expect(RakutenApi.attachSearchSupplement(original,
        product.copyWith(coverAttributionUrl: 'https://example.com/')), isNull);
    expect(RakutenApi.attachSearchSupplement(original,
        product.copyWith(ratingAvg: double.nan, reviewCount: 8))!.hasReviewRating, isFalse);
  });

  test('missing and wrong ISBN jackets never replace the NDL book', () async {
    final ndl = candidate(1, isbn: '9784065281499');
    final wrong = candidate(2, isbn: '9784101010014').copyWith(
      coverSource: 'rakuten',
      coverUrl: 'https://thumbnail.image.rakuten.co.jp/wrong.jpg',
      coverAttributionUrl: 'https://books.rakuten.co.jp/rb/123/',
    );
    expect(RakutenApi.attachSearchCover(ndl, wrong), isNull);
    final received = <Book>[];
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books,
      searchCoverFetcher: (_) async => null,
      fieldFetcher: (field, term, provider, start, count) async =>
          provider == NdlApi.interactiveCatalog ? batch([ndl]) : empty,
    );
    final result = await repo.createProgressiveSearch('村上', target: BookSearchTarget.title)
        .loadNext(isCancelled: () => false, onBooks: (_) {}, onCover: received.add);
    await Future<void>.delayed(Duration.zero);
    expect(result.books.length, 1);
    expect(result.books.single.coverUrl, isEmpty);
    expect(received, isEmpty);
  });

  test('only displayed books enter the cover queue; adult books are not shown', () async {
    final waiting = Completer<Book?>();
    final calls = <String>[];
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) async => batch([
        candidate(0, isbn: '9784101010014', adult: true),
        candidate(1, isbn: '9784065281499'),
        ...List.generate(30, (i) => candidate(i + 2)),
      ]),
      searchCoverFetcher: (isbn) {
        calls.add(isbn);
        return waiting.future;
      },
    );
    final session = repo.createProgressiveSearch('村上', target: BookSearchTarget.title);
    final result = await session.loadNext(
      isCancelled: () => false, onBooks: (_) {}, onCover: (_) {},
    );
    expect(result.books.length, 10);
    expect(result.books.any((b) => b.adultContentFlag), isFalse);
    expect(calls, ['9784065281499']);
    waiting.complete(null);
    await Future<void>.delayed(Duration.zero);
  });

  test('cancelled old search never publishes books or starts cover work', () async {
    var cancelled = false;
    final response = Completer<NdlSearchBatch>();
    final shown = <Book>[];
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (_, __, ___, ____, _____) => response.future,
      searchCoverFetcher: (_) async => fail('no stale cover request'),
    );
    final work = repo.createProgressiveSearch('村上', target: BookSearchTarget.title)
        .loadNext(isCancelled: () => cancelled, onBooks: shown.addAll, onCover: (_) {});
    cancelled = true;
    response.complete(batch([candidate(1)]));
    await work;
    expect(shown, isEmpty);
  });

  test('past missing author and title queries remain recoverable', () async {
    for (final (query, target, field) in [
      ('芥川', BookSearchTarget.author, BookSearchField.author),
      ('ストーリーの解剖学', BookSearchTarget.title, BookSearchField.title),
    ]) {
      final repo = BookRepository(
        rakutenBookEnricher: (books) async => books,
        fieldFetcher: (actual, term, provider, start, count) async {
          expect(actual, field);
          expect(provider, NdlApi.interactiveCatalog);
          if (term != query) return empty;
          return batch([candidate(1,
              title: target == BookSearchTarget.title ? query : '羅生門',
              author: target == BookSearchTarget.author ? '芥川龍之介' : '著者')]);
        },
      );
      final result = await repo.createProgressiveSearch(query, target: target)
          .loadNext(isCancelled: () => false, onBooks: (_) {});
      expect(result.books.length, 1);
      expect(result.temporarilyUnavailable, isFalse);
    }
  });

  test('alternate spellings deduplicate ISBN-10 and ISBN-13 editions', () async {
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) async =>
          term == 'なると'
              ? batch([candidate(1, title: 'なると', isbn: '4065281490')])
              : batch([
                  candidate(2, title: 'ナルト', isbn: '9784065281499'),
                  candidate(3, title: 'ナルトの本'),
                ]),
    );
    final result = await repo.createProgressiveSearch('なると', target: BookSearchTarget.title)
        .loadNext(isCancelled: () => false, onBooks: (_) {});
    expect(RakutenApi.searchCoverIsbn('4065281490'), '9784065281499');
    expect(result.books.length, 2);
    expect(result.books.map((b) => b.id), ['book-1', 'book-3']);
  });

  test('temporary NDL failure stays retryable and does not become no results', () async {
    var unavailable = true;
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) async =>
          unavailable
              ? const NdlSearchBatch(books: [], rawCount: 0, hasMore: false, temporarilyUnavailable: true)
              : provider == NdlApi.interactiveCatalog
                  ? batch(List.generate(10, candidate)) : empty,
    );
    final session = repo.createProgressiveSearch('村上', target: BookSearchTarget.title);
    final first = await session.loadNext(isCancelled: () => false, onBooks: (_) {});
    expect(first.temporarilyUnavailable, isTrue);
    unavailable = false;
    final retry = await session.loadNext(isCancelled: () => false, onBooks: (_) {});
    expect(retry.books.length, 10);
    expect(retry.temporarilyUnavailable, isFalse);
  });

  // Preserve provider-independent regression coverage from the former
  // production search implementation while using the current NDL contract.
  test('selected metadata helper still distinguishes publisher and author fields', () {
    final titleOnly = candidate(1, title: '講談社の歴史');
    final authorOnly = candidate(2, author: '講談社編集部');
    final publisherOnly = candidate(3, publisher: '講談社');
    expect(BookRepository.matchesSearchQuery(titleOnly, '講談',
        target: BookSearchTarget.publisher), isFalse);
    expect(BookRepository.matchesSearchQuery(authorOnly, '講談',
        target: BookSearchTarget.publisher), isFalse);
    expect(BookRepository.matchesSearchQuery(publisherOnly, '講談',
        target: BookSearchTarget.publisher), isTrue);
    final title = candidate(4, title: '村上春樹を読む');
    final author = candidate(5, title: 'ノルウェイの森', author: '村上春樹');
    expect(BookRepository.matchesSearchQuery(title, '村上',
        target: BookSearchTarget.author), isFalse);
    expect(BookRepository.matchesSearchQuery(author, '村上',
        target: BookSearchTarget.author), isTrue);
    expect(BookRepository.matchesSearchQuery(author, '村上',
        target: BookSearchTarget.title), isFalse);
    expect(BookRepository.matchesSearchQuery(title, '村上',
        target: BookSearchTarget.title), isTrue);
    expect(BookRepository.matchesSearchQuery(candidate(6, title: 'ONE-PIECE'),
        'ONE PIECE'), isTrue);
    expect(BookRepository.matchesSearchQuery(candidate(7, title: '夏目漱石'),
        '村上'), isFalse);
  });

  test('NDL publishes safe partial results before the next window returns', () async {
    final nextStarted = Completer<void>();
    final nextResponse = Completer<NdlSearchBatch>();
    final requests = <int>[];
    final shown = <Book>[];
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) {
        requests.add(start);
        if (start == 1) {
          return Future.value(NdlSearchBatch(
            books: [candidate(1), candidate(2, adult: true)],
            rawCount: 50, hasMore: true,
          ));
        }
        if (!nextStarted.isCompleted) nextStarted.complete();
        return nextResponse.future;
      },
    );
    final work = repo.createProgressiveSearch('村上', target: BookSearchTarget.title)
        .loadNext(isCancelled: () => false, onBooks: shown.addAll);
    try {
      await nextStarted.future.timeout(const Duration(seconds: 2));
      expect(requests, [1, 51]);
      expect(shown.map((b) => b.id), ['book-1']);
      nextResponse.complete(batch(List.generate(12, (i) => candidate(i + 3))));
      final result = await work;
      expect(result.books.length, 10);
      expect(shown.length, 10);
      expect(shown.map((b) => b.id).toSet().length, 10);
      expect(requests, [1, 51]);
    } finally {
      if (!nextResponse.isCompleted) nextResponse.complete(empty);
      await work;
    }
  });

  test('exhausted NDL sources are a normal empty result, not an outage', () async {
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (_, __, ___, ____, _____) async => empty,
    );
    final result = await repo.createProgressiveSearch('村上', target: BookSearchTarget.title)
        .loadNext(isCancelled: () => false, onBooks: (_) => fail('unexpected book'));
    expect(result.books, isEmpty);
    expect(result.hasMore, isFalse);
    expect(result.temporarilyUnavailable, isFalse);
  });

  test('NDL partial results survive an outage and retry fills only remaining slots', () async {
    var outage = true;
    final requests = <int>[];
    final repo = BookRepository(
      rakutenBookEnricher: (books) async => books,
      fieldFetcher: (field, term, provider, start, count) async {
        requests.add(start);
        if (start == 1) {
          return NdlSearchBatch(books: [candidate(1)], rawCount: 50, hasMore: true);
        }
        if (outage) {
          return const NdlSearchBatch(books: [], rawCount: 0, hasMore: false,
              temporarilyUnavailable: true);
        }
        return batch(List.generate(20, (i) => candidate(i + 2)));
      },
    );
    final session = repo.createProgressiveSearch('村上', target: BookSearchTarget.title);
    final shown = <Book>[];
    final first = await session.loadNext(isCancelled: () => false, onBooks: shown.addAll);
    expect(first.books.map((b) => b.id), ['book-1']);
    expect(first.temporarilyUnavailable, isTrue);
    expect(requests, [1, 51]);
    outage = false;
    final retry = await session.loadNext(isCancelled: () => false, onBooks: shown.addAll);
    expect(retry.books.length, 9);
    expect(retry.temporarilyUnavailable, isFalse);
    expect(requests, [1, 51, 51]);
    expect(shown.map((b) => b.id).toSet().length, 10);
  });
}
