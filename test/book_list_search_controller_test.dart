import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:sharemarium/api/ndl_api.dart';
import 'package:sharemarium/api/rakuten_api.dart';
import 'package:sharemarium/controllers/book_list_controller.dart';
import 'package:sharemarium/models/book.dart';
import 'package:sharemarium/repositories/book_repository.dart';
import 'package:sharemarium/services/content_safety_service.dart';

Book book(
  String isbn,
  String title, {
  String author = '著者',
  String cover = '',
}) => Book(
  id: isbn,
  isbn: isbn,
  title: title,
  author: author,
  publisher: '出版社',
  pubDate: '',
  coverUrl: cover,
  coverSource: cover.isEmpty ? '' : 'rakuten',
);

Future<void> waitForSearch(BookListController controller) async {
  for (var i = 0; i < 50 && controller.isSearching; i++) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
  expect(controller.isSearching, isFalse);
}

void main() {
  test(
    'rapid edits query the first and latest value, not every stale value',
    () async {
      final first = Completer<RakutenKeywordSearchBatch>();
      final calls = <String>[];
      final errors = <Object>[];
      final repository = BookRepository(
        stagingRakuten: true,
        rakutenBookEnricher: (books) async => books,
        progressiveSearchErrorObserver: errors.add,
        progressiveRakutenFetcher: (endpoint, keyword, field, page, count) {
          calls.add(keyword);
          if (keyword == '鬼') return first.future;
          return Future.value(
            RakutenKeywordSearchBatch(
              books: List.generate(10, (i) => book('$i', '鬼滅の刃 $i')),
              hasMore: false,
            ),
          );
        },
        fieldFetcher: (_, __, ___, ____, _____) async =>
            const NdlSearchBatch(books: [], rawCount: 0, hasMore: false),
      );
      final controller = BookListController(repository: repository);
      controller.searchController.text = '鬼';
      controller.searchController.text = '鬼滅';
      controller.searchController.text = '鬼滅の刃';
      controller.searchController.text = '鬼滅の';
      expect(controller.searchQuery, '鬼滅の');
      expect(calls, ['鬼']);
      expect(
        BookRepository.matchesSearchQuery(
          book('1', '鬼滅の刃 1'),
          '鬼滅の',
          target: BookSearchTarget.title,
        ),
        isTrue,
      );
      expect(ContentSafetyService.isAdultBook(book('1', '鬼滅の刃 1')), isFalse);

      first.complete(
        const RakutenKeywordSearchBatch(books: [], hasMore: false),
      );
      await waitForSearch(controller);
      expect(calls, ['鬼', '鬼滅の']);
      expect(
        controller.searchResults.length,
        10,
        reason:
            'calls=$calls errors=$errors query=${controller.searchQuery} '
            'page=${controller.searchPage} more=${controller.hasMoreSearch} '
            'unavailable=${controller.searchTemporarilyUnavailable}',
      );
      controller.dispose();
    },
  );

  test(
    'loaded book remains discoverable when a one-character API query is empty',
    () async {
      final repository = BookRepository(
        stagingRakuten: true,
        rakutenBookEnricher: (books) async => books,
        progressiveRakutenFetcher: (_, __, ___, ____, _____) async =>
            const RakutenKeywordSearchBatch(books: [], hasMore: false),
        fieldFetcher: (_, __, ___, ____, _____) async =>
            const NdlSearchBatch(books: [], rawCount: 0, hasMore: false),
      );
      final controller = BookListController(repository: repository)
        ..popularBooks = [book('test-book', '汝、星の如く')];
      controller.searchController.text = '汝';
      expect(controller.searchResults.map((item) => item.title), ['汝、星の如く']);
      await waitForSearch(controller);
      expect(controller.searchResults.single.title, '汝、星の如く');
      controller.dispose();
    },
  );

  test(
    'known cover survives an image-less response for the same ISBN',
    () async {
      var request = 0;
      final errors = <Object>[];
      final repository = BookRepository(
        stagingRakuten: true,
        rakutenBookEnricher: (books) async => books,
        progressiveSearchErrorObserver: errors.add,
        progressiveRakutenFetcher: (_, __, ___, ____, _____) async {
          request++;
          return RakutenKeywordSearchBatch(
            books: [
              book(
                'test-isbn',
                '青天を衝け',
                author: '若林',
                cover: request == 1
                    ? 'https://thumbnail.image.rakuten.co.jp/cover.jpg'
                    : '',
              ),
            ],
            hasMore: false,
          );
        },
        fieldFetcher: (_, __, ___, ____, _____) async =>
            const NdlSearchBatch(books: [], rawCount: 0, hasMore: false),
      );
      final controller = BookListController(repository: repository);
      controller.setBookSearchTarget(BookSearchTarget.author);
      controller.searchController.text = '若林';
      await waitForSearch(controller);
      expect(
        controller.searchResults.length,
        1,
        reason:
            'first author search requests=$request errors=$errors '
            'more=${controller.hasMoreSearch} '
            'unavailable=${controller.searchTemporarilyUnavailable}',
      );
      controller.searchController.clear();
      controller.setBookSearchTarget(BookSearchTarget.title);
      controller.searchController.text = '青天';
      await waitForSearch(controller);
      expect(
        controller.searchResults.single.coverUrl,
        'https://thumbnail.image.rakuten.co.jp/cover.jpg',
      );
      controller.dispose();
    },
  );
}
