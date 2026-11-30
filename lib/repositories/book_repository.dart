import 'dart:collection';
import 'dart:math';

import '../models/book.dart';
import '../api/ndl_api.dart';
import '../api/home_catalog_api.dart';
import '../api/openbd_api.dart';
import '../api/rakuten_api.dart';
import '../services/content_safety_service.dart';
import '../services/supabase_service.dart';

enum BookSearchField { title, author, publisher }

/// Injectable only so paging/ranking behavior can be tested without network.
typedef NdlFieldFetcher = Future<NdlSearchBatch> Function(
  BookSearchField field, String term, String provider, int start, int count,
);

/// Allows regression tests to simulate sparse NDL metadata without HTTP.
typedef NdlHomeFetcher = Future<NdlSearchBatch> Function({
  required String provider,
  String? any,
  String? title,
  String? from,
  required int start,
  required int count,
});

/// Injection points keep the Rakuten transport/paging testable without network.
typedef StagingRakutenGenreFetcher = Future<List<Book>> Function(
  String genre, int upstreamPage, int count,
);
typedef StagingRakutenKeywordFetcher = Future<List<Book>> Function(
  String keyword, int upstreamPage, int count,
);
typedef RakutenKeywordPageFetcher = Future<RakutenKeywordSearchBatch> Function(
  String keyword, int upstreamPage, int count, List<String> searchFields,
);
typedef RakutenBookEnricher = Future<List<Book>> Function(List<Book> books);
typedef ProgressiveRakutenFetcher = Future<RakutenKeywordSearchBatch> Function(
  String endpoint, String keyword, String? field, int page, int count,
);

class BookSearchBatch {
  const BookSearchBatch({required this.books, required this.hasMore, this.temporarilyUnavailable = false});
  final List<Book> books;
  final bool hasMore;
  final bool temporarilyUnavailable;
}

class _CatalogTemporarilyUnavailable implements Exception {
  const _CatalogTemporarilyUnavailable();
}

extension BookSearchFieldApiName on BookSearchField {
  String get apiName => switch (this) {
    BookSearchField.title => 'title',
    BookSearchField.author => 'author',
    BookSearchField.publisher => 'publisherName',
  };
}

class BookRepository {
  static final Random _homeRandom = Random();

  BookRepository({
    this.allowAdultContent = false,
    this.fieldFetcher,
    this.homeFetcher,
    this.stagingRakutenGenreFetcher,
    this.stagingRakutenKeywordFetcher,
    this.rakutenKeywordPageFetcher,
    this.rakutenBookEnricher,
    this.progressiveRakutenFetcher,
    bool? stagingRakuten,
  }) : _stagingRakuten = stagingRakuten ??
         const bool.fromEnvironment(
           'RAKUTEN_CATALOG',
           defaultValue: bool.fromEnvironment(
             'STAGING_RAKUTEN_CATALOG',
             defaultValue: false,
           ),
         );

  final bool allowAdultContent;
  final NdlFieldFetcher? fieldFetcher;
  final NdlHomeFetcher? homeFetcher;
  final StagingRakutenGenreFetcher? stagingRakutenGenreFetcher;
  final StagingRakutenKeywordFetcher? stagingRakutenKeywordFetcher;
  final RakutenKeywordPageFetcher? rakutenKeywordPageFetcher;
  final RakutenBookEnricher? rakutenBookEnricher;
  final ProgressiveRakutenFetcher? progressiveRakutenFetcher;
  final bool _stagingRakuten;
  final Map<String, _RakutenStagingCursor> _rakutenStagingCursors = {};
  _RakutenKeywordCursor? _rakutenKeywordCursor;
  String _rakutenKeywordQuery = '';
  // Once a first-page Rakuten search falls back to NDL, keep that catalog
  // for the whole pagination session rather than re-querying Rakuten on page 2.
  String? _ndlFallbackQuery;
  final Map<String, _HomeCatalogCursor> _homeCatalogCursors = {};
  String _activeQuery = '';
  int _nextSearchPage = 1;
  List<_NdlFieldCursor> _cursors = [];
  Set<String> _searchSeenIds = <String>{};
  Future<List<Book>>? _popularCache;

  static String _foldKatakanaToHiragana(String input) =>
      String.fromCharCodes(input.runes.map((codePoint) {
        if (codePoint >= 0x30A1 && codePoint <= 0x30F6) {
          return codePoint - 0x60;
        }
        return codePoint;
      }));

  static String _foldFullWidthAscii(String input) => String.fromCharCodes(
    input.runes.map((point) =>
        point >= 0xFF01 && point <= 0xFF5E ? point - 0xFEE0 : point),
  );

  static String _normalizeForSearch(String input) =>
      _foldKatakanaToHiragana(_foldFullWidthAscii(input).toLowerCase())
          .replaceAll(RegExp(r'[^0-9a-zぁ-ん一-龥々]+'), '');

  static String _normalizeForExact(String input) =>
      _foldKatakanaToHiragana(_foldFullWidthAscii(input.trim()).toLowerCase())
          .replaceAll(RegExp(r'[\s\u3000・･]+'), '');

  static int _matchQuality(String value, String query, List<String> tokens) {
    if (value == query) return 4;
    if (value.startsWith(query)) return 3;
    if (value.contains(query)) return 2;
    if (tokens.isNotEmpty && tokens.every(value.contains)) return 1;
    return 0;
  }

  static List<BookSearchField> searchFieldPriority(String rawQuery) {
    final query = rawQuery.trim();
    final normalized = _normalizeForSearch(query);
    const titleFirst = <BookSearchField>[
      BookSearchField.title,
      BookSearchField.author,
      BookSearchField.publisher,
    ];
    const authorFirst = <BookSearchField>[
      BookSearchField.author,
      BookSearchField.title,
      BookSearchField.publisher,
    ];
    const publisherFirst = <BookSearchField>[
      BookSearchField.publisher,
      BookSearchField.title,
      BookSearchField.author,
    ];

    // 「社」で終わる検索語は出版社を優先する。
    // それ以外の漢字のみの検索語は、文字数によらず著者を優先する。
    // 「々」は人名に使われる漢字の繰り返し記号として扱う。
    if (query.endsWith('社')) return publisherFirst;
    if (RegExp(r'^[\u3400-\u4DBF\u4E00-\u9FFF々]+$').hasMatch(query)) {
      return authorFirst;
    }

    final lowerQuery = query.toLowerCase();
    if (RegExp(r'(co\.|comics)\s*$').hasMatch(lowerQuery)) {
      return publisherFirst;
    }

    final containsLatin = RegExp(r'[a-zA-Z]').hasMatch(query);
    if (containsLatin) {
      if (RegExp(r'[!！?？:：()（）*＊]').hasMatch(query)) {
        return titleFirst;
      }
      if (RegExp(
        r"^[A-Za-z][A-Za-z.'’\-]*[\s\u3000]+[A-Za-z][A-Za-z.'’\-]*$",
      ).hasMatch(query)) {
        return authorFirst;
      }
      return titleFirst;
    }

    if (RegExp(r'[ァ-ヶー]+[・･][ァ-ヶー]+').hasMatch(query)) {
      return authorFirst;
    }

    final containsJapanese = RegExp(r'[ぁ-んァ-ヶ一-龥]').hasMatch(query);
    final containsSpace = RegExp(r'[\s\u3000]').hasMatch(query);
    if (containsJapanese &&
        !containsSpace &&
        normalized.length >= 3 &&
        normalized.length <= 5) {
      return authorFirst;
    }

    return titleFirst;
  }

  static String _fieldValue(Book book, BookSearchField field) =>
      switch (field) {
        BookSearchField.title => book.title,
        BookSearchField.author => book.author,
        BookSearchField.publisher => book.publisher,
      };

  /// Rank relevance independently of the field query order. Input-script
  /// heuristics are useful for deciding which API field to fetch first, but
  /// they must not demote an exact/prefix title behind a weak author match.
  static _RankedBook _rankedBook(Book book, String rawQuery) {
    final query = _normalizeForSearch(rawQuery);
    if (query.isEmpty) {
      return _RankedBook(book: book, priorityIndex: 3, quality: 0);
    }
    final tokens = rawQuery
        .split(RegExp(r'[\s\u3000・･]+'))
        .map(_normalizeForSearch)
        .where((token) => token.isNotEmpty)
        .toList();
    final priorities = searchFieldPriority(rawQuery);
    final qualities = [
      for (final field in priorities)
        _matchQuality(
          _normalizeForSearch(_fieldValue(book, field)),
          query,
          tokens,
        ),
    ];

    // A full-field match wins regardless of input-script heuristics.
    final exactQuery = _normalizeForExact(rawQuery);
    for (var index = 0; index < priorities.length; index++) {
      if (_normalizeForExact(_fieldValue(book, priorities[index])) ==
          exactQuery) {
        return _RankedBook(
          book: book, priorityIndex: index, quality: 4, isExact: true,
        );
      }
    }

    // For non-exact matches, choose the strongest matching field.
    // Query classification is only a tie-break, not an absolute override.
    var bestQuality = 0;
    var bestPriority = 3;
    for (var index = 0; index < qualities.length; index++) {
      if (qualities[index] > bestQuality) {
        bestQuality = qualities[index];
        bestPriority = index;
      }
    }
    return _RankedBook(
      book: book, priorityIndex: bestPriority, quality: bestQuality,
    );
  }

  /// Order by match quality first, then use 4/3/3 as a soft diversity target
  /// among EQUAL-quality candidates. Never fill a publisher slot with a weak
  /// match ahead of a stronger author/title match.
  static List<Book> rankSearchResults(Iterable<Book> source, String query) {
    final ranked = source.map((book) => _rankedBook(book, query)).toList();

    int compareMatches(_RankedBook a, _RankedBook b) {
      final reviews = b.book.reviewCount.compareTo(a.book.reviewCount);
      if (reviews != 0) return reviews;
      final rating = b.book.ratingAvg.compareTo(a.book.ratingAvg);
      if (rating != 0) return rating;
      final title = a.book.title.compareTo(b.book.title);
      if (title != 0) return title;
      return a.book.id.compareTo(b.book.id);
    }

    final exact = ranked.where((item) => item.isExact).toList()
      ..sort((a, b) {
        final priority = a.priorityIndex.compareTo(b.priorityIndex);
        return priority != 0 ? priority : compareMatches(a, b);
      });
    final output = <Book>[...exact.map((item) => item.book)];

    for (final quality in const [4, 3, 2, 1, 0]) {
      final buckets = List.generate(4, (index) {
        final values = ranked
            .where((item) =>
                !item.isExact &&
                item.quality == quality &&
                item.priorityIndex == index)
            .toList();
        values.sort(compareMatches);
        return values;
      });

      while (buckets.any((bucket) => bucket.isNotEmpty)) {
        final slot = output.length % 10;
        final preferred = slot < 4 ? 0 : (slot < 7 ? 1 : 2);
        final fallbackOrder = switch (preferred) {
          0 => const [0, 1, 2, 3],
          1 => const [1, 2, 0, 3],
          _ => const [2, 1, 0, 3],
        };
        _RankedBook? next;
        for (final bucketIndex in fallbackOrder) {
          if (buckets[bucketIndex].isNotEmpty) {
            next = buckets[bucketIndex].removeAt(0);
            break;
          }
        }
        if (next == null) break;
        output.add(next.book);
      }
    }
    return output;
  }

  /// Like a normalized substring search, not SQL against a local catalog.
  /// A provider's unrelated or shortened-query hits are not display matches.
  static bool matchesSearchQuery(Book book, String query) {
    final normalized = _normalizeForSearch(query);
    if (normalized.isEmpty) return false;
    final tokens = query.split(RegExp(r'[\s\u3000・･]+'))
        .map(_normalizeForSearch).where((token) => token.isNotEmpty).toList();
    final values = [book.title, book.author, book.publisher]
        .map(_normalizeForSearch);
    return values.any((value) => value.contains(normalized) ||
        (tokens.length > 1 && tokens.every(value.contains))) ||
        (RegExp(r'^[0-9Xx\s-]+
      ContentSafetyService.filterBooks(
        books, allowAdultContent: allowAdultContent,
      );

  Future<List<Book>> _enrichRakutenBooks(List<Book> books) =>
      rakutenBookEnricher != null
          ? rakutenBookEnricher!(books)
          : OpenBdApi.enrich(books);

  /// Preserve the legacy nine-card UI without dropping fetched candidates:
  /// Rakuten retrieved 27 records for nine cards. NDL often provides records
  /// without ISBN or language codes, so successive raw windows may be needed.
  Future<List<Book>> fetchBooksByGenre(String genre, {int page = 1}) async {
    if (page < 1 || page > 50) return const <Book>[];
    try {
      // Production and staging Cloudflare builds explicitly enable Rakuten.
      // Other builds preserve the NDL/Open Library rollback path.
      if (_stagingRakuten) {
        return await _fetchStagingRakutenSection(genre, page: page);
      }
      if (genre.contains('ベストセラー') || genre.contains('人気')) {
        final ranked = await (_popularCache ??=
            SupabaseService().fetchPopularBooks(limit: 200));
        final start = (page - 1) * 9;
        if (start >= ranked.length) return const <Book>[];
        final chosen = ranked.skip(start).take(9).toList(growable: false);
        return _filterForViewer(await OpenBdApi.enrich(chosen));
      }
      if (_isHomeGenre(genre)) {
        return await _fetchHomeSection(genre, page: page);
      }
      final incoming = await NdlApi.searchBySelectedGenre(
        selectedGenre: genre, page: page, count: 27,
      );
      return _randomRankedSelection(
        _filterForViewer(await OpenBdApi.enrich(incoming)), count: 9,
      );
    } catch (_) {
      return const <Book>[];
    }
  }

  static bool _isNewArrivalsGenre(String genre) => genre.contains('新着');

  static bool _isJapaneseGenre(String genre) => genre == '和書';

  static bool _isForeignGenre(String genre) =>
      genre.contains('English') || genre.contains('洋書');

  static bool _isHomeGenre(String genre) =>
      _isNewArrivalsGenre(genre) ||
      _isJapaneseGenre(genre) ||
      _isForeignGenre(genre);

  String _homeKey(String genre) {
    if (_isNewArrivalsGenre(genre)) return 'new-arrivals';
    if (_isJapaneseGenre(genre)) return 'japanese-language';
    return 'foreign-language';
  }

  /// Explicit user retry starts again at the first, complete-bibliography
  /// source, without invalidating the currently displayed page until fetched.
  void resetHomeBooks(String genre) {
    if (_stagingRakuten) {
      _rakutenStagingCursors.remove(genre);
      return;
    }
    if (_isHomeGenre(genre)) {
      _homeCatalogCursors.remove(_homeKey(genre));
    }
  }

  bool hasMoreHomeBooks(String genre) {
    if (_stagingRakuten) {
      final cursor = _rakutenStagingCursors[genre];
      return cursor == null || cursor.ready.isNotEmpty || !cursor.finished;
    }
    if (!_isHomeGenre(genre)) return true;
    final cursor = _homeCatalogCursors[_homeKey(genre)];
    if (cursor == null) return true;
    return cursor.ready.isNotEmpty || cursor.sourceIndex < cursor.sources.length;
  }

  /// Retain all 27 catalog rows in memory and show nine per page, instead of
  /// issuing a separate Rakuten request for every swipe or discarding 18 rows.
  /// The 27-item windows are serialized upstream by the Worker Durable Object.
  Future<List<Book>> _fetchStagingRakutenSection(
    String genre, {required int page}
  ) async {
    final cursor = _rakutenStagingCursors.putIfAbsent(
      genre, () => _RakutenStagingCursor(),
    );
    while (cursor.pages.length < page) {
      if (cursor.ready.isEmpty && cursor.finished) return const <Book>[];
      final next = <Book>[];
      var windows = 0;
      while (next.length < 9) {
        if (cursor.ready.isNotEmpty) {
          next.add(cursor.ready.removeFirst());
          continue;
        }
        if (cursor.finished || windows >= 2) break;
        final upstreamPage = cursor.upstreamPage++;
        // '和書' is a UI section name, not a Rakuten query keyword: the
        // ordinary Japanese BooksBook API starts at genre 001.
        final requestGenre = genre == '和書' ? '' : genre;
        final incoming = stagingRakutenGenreFetcher != null
            ? await stagingRakutenGenreFetcher!(requestGenre, upstreamPage, 27)
            : await RakutenApi.searchBySelectedGenre(
                selectedGenre: requestGenre,
                page: upstreamPage,
                count: 27,
              );
        windows++;
        if (incoming.length < 27) cursor.finished = true;
        final safe = _filterForViewer(await _enrichRakutenBooks(incoming));
        for (final book in safe) {
          if (cursor.seenIds.add(book.id)) cursor.ready.addLast(book);
        }
      }
      if (next.isEmpty) return const <Book>[];
      cursor.pages.add(List<Book>.unmodifiable(next));
    }
    return cursor.pages[page - 1];
  }

  _HomeCatalogCursor _createHomeCursor(String genre) {
    if (_isNewArrivalsGenre(genre)) {
      // Keep the first query narrow: a one-year unqualified publication-date
      // scan frequently times out and creates repeated 502s on pagination.
      // Keep the query limited to recently published titles. This OpenSearch
      // date filter is NOT a registration-datestamp query; a future scheduled
      // OAI-PMH harvester could supply a more faithful new-arrival ranking.
      final from = DateTime.now()
          .subtract(const Duration(days: 90))
          .toIso8601String().substring(0, 10);
      return _HomeCatalogCursor([
        // NDL's dedicated 新着書誌情報 source. After normalizing hyphenated
        // ISBNs, valid in-process records are no longer discarded.
        _HomeCatalogSource(provider: NdlApi.inProcess, from: from),
        // Fall back to completed national bibliography if the dedicated
        // provider is unavailable or has too few usable ISBNs.
        _HomeCatalogSource(provider: NdlApi.national, from: from),
      ]);
    }
    if (_isJapaneseGenre(genre)) {
      // National bibliography remains the authoritative metadata source.
      // Narrow by title, then accept only explicit Japanese-language records.
      // These are discovery samples, not a complete listing of Japanese books.
      return _HomeCatalogCursor([
        _HomeCatalogSource(provider: NdlApi.national, title: '日本'),
        _HomeCatalogSource(provider: NdlApi.national, title: '物語'),
        _HomeCatalogSource(provider: NdlApi.national, title: '文学'),
      ]);
    }
    return _HomeCatalogCursor([
      // A provider-only ndl-boj scan timed out after 18 seconds. Every
      // OpenSearch request must include a real query term. Exact eng filtering
      // is performed after NDL returns the results, never inferred from
      // the source or an English keyword alone.
      _HomeCatalogSource(provider: NdlApi.foreignBibliography, title: 'Japan'),
      _HomeCatalogSource(provider: NdlApi.foreignBibliography, title: 'Tokyo'),
      _HomeCatalogSource(provider: NdlApi.holdings, title: 'Japan'),
      _HomeCatalogSource(provider: NdlApi.holdings, title: 'Tokyo'),
    ]);
  }

  Future<NdlSearchBatch> _fetchHomeWindow(
    _HomeCatalogSource source, int count, {required String genre}
  ) {
    if (homeFetcher != null) {
      return homeFetcher!(
        provider: source.provider, any: source.any, title: source.title,
        from: source.from, start: source.offset, count: count,
      );
    }
    if (_isJapaneseGenre(genre) || _isForeignGenre(genre)) {
      // The real NDL OpenSearch RSS has no language element. Never infer
      // language from the NDL provider or the title. This low-volume API
      // checks each edition's explicit language and ISBN instead.
      return HomeCatalogApi.searchPage(
        language: _isJapaneseGenre(genre) ? 'jpn' : 'eng',
        topic: source.title!,
        start: source.offset,
        genre: genre,
      );
    }
    return NdlApi.searchPage(
      provider: source.provider, any: source.any, title: source.title,
      from: source.from, start: source.offset, count: count, genre: genre,
    );
  }

  Future<List<Book>> _fetchHomeSection(
    String genre, {required int page}
  ) async {
    final key = _homeKey(genre);
    final cursor = _homeCatalogCursors.putIfAbsent(
      key, () => _createHomeCursor(genre),
    );
    while (cursor.pages.length < page) {
      if (cursor.ready.isEmpty &&
          cursor.sourceIndex >= cursor.sources.length) {
        return const <Book>[];
      }
      final next = await _nextHomePage(cursor, genre: genre);
      if (next.isEmpty) return const <Book>[];
      cursor.pages.add(next);
    }
    return cursor.pages[page - 1];
  }

  Future<List<Book>> _nextHomePage(
    _HomeCatalogCursor cursor, {required String genre}
  ) async {
    final page = <Book>[];
    final newArrivals = _isNewArrivalsGenre(genre);
    final japanese = _isJapaneseGenre(genre);
    var requests = 0;
    // Network is bounded to avoid hammering NDL or blocking the home screen
    // indefinitely. Already-retrieved eligible books are never discarded.
    // Edition-level home lookup already batches many works per request.
    // Cap uncached fetches to two windows rather than scanning four
    // external pages on initial view. Existing injected NDL tests remain
    // unchanged; new-arrivals continue to use their original four windows.
    final maxRawWindowsPerPage =
        homeFetcher == null && !newArrivals ? 2 : 4;
    const legacyCandidateWindow = 27;

    while (page.length < 9) {
      if (cursor.ready.isNotEmpty) {
        page.add(cursor.ready.removeFirst());
        continue;
      }
      if (cursor.sourceIndex >= cursor.sources.length ||
          requests >= maxRawWindowsPerPage) {
        break;
      }
      final source = cursor.sources[cursor.sourceIndex];
      if (source.offset > 500) {
        cursor.sourceIndex++;
        continue;
      }
      final count = min(legacyCandidateWindow, 501 - source.offset);
      final response = await _fetchHomeWindow(
        source, count, genre: genre,
      );
      requests++;
      if (response.temporarilyUnavailable) {
        // A 502/503/504 must not advance the raw offset or be interpreted
        // as the end of the catalogue. Try the alternative provider once;
        // if both fail, the UI offers a manual retry rather than looping.
        if (cursor.sourceIndex + 1 < cursor.sources.length) {
          cursor.sourceIndex++;
          continue;
        }
        break;
      }
      source.offset += response.rawCount;

      final candidates = <Book>[];
      for (final book in response.books) {
        // Keep home language sections strict and independent. Do not filter
        // the shared 新着 or ordinary search by language.
        if (japanese && !NdlApi.isJapaneseLanguage(book)) continue;
        if (!newArrivals && !japanese &&
            !NdlApi.isEnglishLanguage(book)) continue;
        if (cursor.seenIsbns.add(book.id)) candidates.add(book);
      }
      final enriched = await OpenBdApi.enrich(candidates);
      final safe = _filterForViewer(enriched);
      if (newArrivals) {
        // NDL OpenSearch is not globally sorted by publication date.
        // Sort each retrieved window, preserving undisplayed candidates.
        safe.sort((a, b) => b.pubDate.compareTo(a.pubDate));
      }
      cursor.ready.addAll(safe);

      if (!response.hasMore || response.rawCount == 0 ||
          source.offset > 500) {
        cursor.sourceIndex++;
      } else if (safe.isEmpty) {
        source.emptyWindows++;
        // A first window containing only draft, ISBN-less or restricted
        // records is not useful for the home section. Switch providers now
        // instead of issuing an expensive unqualified idx=28 request.
        if (source.emptyWindows >= 1) cursor.sourceIndex++;
      } else {
        source.emptyWindows = 0;
      }
    }
    return page;
  }

  List<Book> _randomRankedSelection(List<Book> ranked, {
    required int count,
  }) {
    if (ranked.length <= count) return List<Book>.from(ranked);
    final indexes = List<int>.generate(ranked.length, (index) => index)
      ..shuffle(_homeRandom);
    indexes
      ..removeRange(count, indexes.length)
      ..sort();
    return indexes.map((index) => ranked[index]).toList(growable: false);
  }

  Future<List<Book>> fetchAllBooks() async {
    try {
      if (_stagingRakuten) {
        final books = stagingRakutenGenreFetcher != null
            ? await stagingRakutenGenreFetcher!('', 1, 20)
            : await RakutenApi.searchBySelectedGenre(
                selectedGenre: '', page: 1, count: 20,
              );
        return _filterForViewer(await _enrichRakutenBooks(books));
      }
      final books = await NdlApi.search(
        any: '本', provider: NdlApi.national, count: 20,
      );
      return _filterForViewer(await OpenBdApi.enrich(books));
    } catch (_) {
      return const <Book>[];
    }
  }

  void _resetSearch(String query) {
    _activeQuery = query;
    _nextSearchPage = 1;
    _searchSeenIds = <String>{};
    final fields = searchFieldPriority(query);
    final variants = _keywordVariants(query);
    _cursors = fields.map((field) =>
        _NdlFieldCursor(field, variants)).toList(growable: false);
  }

  Future<NdlSearchBatch> _fetchField(
    _NdlFieldCursor cursor, int start, int count,
  ) {
    if (fieldFetcher != null) {
      return fieldFetcher!(cursor.field, cursor.variant,
          cursor.provider, start, count);
    }
    return NdlApi.searchPage(
      title: cursor.field == BookSearchField.title ? cursor.variant : null,
      creator: cursor.field == BookSearchField.author ? cursor.variant : null,
      publisher: cursor.field == BookSearchField.publisher ? cursor.variant : null,
      provider: cursor.provider,
      start: start,
      count: count,
    );
  }

  /// Pull results from a source cursor without losing the unused half of a
  /// source page. Only upstream rawCount advances the NDL offset; ISBN-less
  /// records still occupy upstream slots.
  Future<List<Book>> _takeFromCursor(
    _NdlFieldCursor cursor, int wanted, Set<String> seenIds,
  ) async {
    final collected = <Book>[];
    var upstreamRequests = 0;
    while (collected.length < wanted) {
      if (cursor.buffer.isNotEmpty) {
        final book = cursor.buffer.removeAt(0);
        if (seenIds.add(book.id)) collected.add(book);
        continue;
      }
      if (cursor.finished || upstreamRequests >= 2) break;
      if (cursor.offset > 480) {
        cursor.nextVariantOrProvider();
        continue;
      }
      final requestCount = min(20, 501 - cursor.offset);
      if (requestCount < 1) {
        cursor.nextVariantOrProvider();
        continue;
      }
      final batch = await _fetchField(
        cursor, cursor.offset, requestCount,
      );
      upstreamRequests++;
      // Do not consume an upstream cursor on a 429, 502, 503 or timeout.
      // Otherwise retries silently skip the relevant search results.
      if (batch.temporarilyUnavailable) {
        throw const _CatalogTemporarilyUnavailable();
      }
      cursor.offset += batch.rawCount;
      cursor.buffer.addAll(batch.books);
      if (!batch.hasMore || batch.rawCount == 0) {
        cursor.nextVariantOrProvider();
      }
    }
    return collected;
  }

  /// Stable cursor-based pagination with existing title/author/publisher
  /// priority and 4/3/3 allocation for a 10-book result page. This avoids
  /// discarding unused upstream records when fewer slots are requested.
  Future<BookSearchBatch> searchBooksPage(
    String query, {int page = 1, int count = 10}
  ) async {
    final clean = _foldFullWidthAscii(query.trim());
    if (clean.isEmpty) {
      return BookSearchBatch(books: await fetchAllBooks(), hasMore: false);
    }
    if (!allowAdultContent &&
        ContentSafetyService.isAdultSearchQuery(clean)) {
      return const BookSearchBatch(books: [], hasMore: false);
    }
    // A new first-page search is allowed to try Rakuten again. Subsequent
    // NDL pages must not switch providers halfway through the result list.
    if (page == 1) _ndlFallbackQuery = null;
    if (_stagingRakuten && _ndlFallbackQuery != clean) {
      if (stagingRakutenKeywordFetcher != null) {
        // Preserve injected test semantics independently of production cursor.
        try {
          final incoming = await stagingRakutenKeywordFetcher!(clean, page, count);
          final results = rankSearchResults(
            _filterForViewer(await _enrichRakutenBooks(incoming)), clean,
          ).take(count).toList(growable: false);
          return BookSearchBatch(
            books: results, hasMore: incoming.length >= count && results.isNotEmpty,
          );
        } catch (_) {
          return const BookSearchBatch(
            books: [], hasMore: true, temporarilyUnavailable: true,
          );
        }
      }

      if (page == 1 || clean != _rakutenKeywordQuery ||
          _rakutenKeywordCursor == null ||
          page != _rakutenKeywordCursor!.nextPage) {
        _rakutenKeywordCursor = _RakutenKeywordCursor();
        _rakutenKeywordQuery = clean;
      }
      final cursor = _rakutenKeywordCursor!;
      var failed = false;
      try {
        // Empty/filtered/duplicate-heavy windows may require more than one
        // upstream page. Cap each click to two network windows.
        var windows = 0;
        while (cursor.ready.length < count &&
            cursor.hasMoreUpstream && windows < 2) {
          windows++;
          final fields = searchFieldPriority(clean)
              .map((field) => field.apiName).toList();
          // Match the openBD batch size: one upstream window can supply
          // multiple ten-card UI pages without a separate Rakuten request.
          final fetchCount = max(count, OpenBdApi.batchSize).clamp(1, 30).toInt();
          final batch = rakutenKeywordPageFetcher != null
              ? await rakutenKeywordPageFetcher!(
                  clean, cursor.upstreamPage, fetchCount, fields,
                )
              : await RakutenApi.searchByKeywordPage(
                  keyword: clean,
                  page: cursor.upstreamPage,
                  count: fetchCount,
                  searchFields: fields,
                );
          if (!identical(cursor, _rakutenKeywordCursor)) {
            return const BookSearchBatch(books: [], hasMore: false);
          }
          // Only advance once every field for this upstream page completed.
          // A partial failure must be retried at the SAME upstream page:
          // otherwise a strong title/author result can be skipped forever.
          if (!batch.temporarilyUnavailable) {
            cursor.upstreamPage++;
          } else {
            failed = true;
          }
          cursor.hasMoreUpstream = batch.hasMore;
          final enriched = _filterForViewer(
            await _enrichRakutenBooks(batch.books),
          );
          final ordered = rankSearchResults(enriched, clean);
          for (final book in ordered) {
            if (cursor.seen.add(book.id)) cursor.ready.add(book);
          }
          if (batch.temporarilyUnavailable) break;
        }
      } catch (_) {
        failed = true;
      }
      if (!identical(cursor, _rakutenKeywordCursor)) {
        return const BookSearchBatch(books: [], hasMore: false);
      }
      if (cursor.ready.isNotEmpty) {
        final shown = <Book>[];
        while (shown.length < count && cursor.ready.isNotEmpty) {
          shown.add(cursor.ready.removeFirst());
        }
        cursor.nextPage = page + 1;
        return BookSearchBatch(
          books: shown,
          hasMore: cursor.ready.isNotEmpty || cursor.hasMoreUpstream,
          temporarilyUnavailable: false,
        );
      }
      if (failed) {
        // Do not report an API outage as zero matching books. Reuse the
        // independent NDL catalog below for the initial lookup.
        if (page > 1) {
          return const BookSearchBatch(
            books: [], hasMore: true, temporarilyUnavailable: true,
          );
        }
        _ndlFallbackQuery = clean;
      } else if (!cursor.hasMoreUpstream) {
        // Only the first page may choose NDL. Never mix Rakuten page 1
        // with NDL page 2 if Rakuten's last window was exhausted.
        if (page > 1) {
          return const BookSearchBatch(books: [], hasMore: false);
        }
        _ndlFallbackQuery = clean;
      } else if (page == 1) {
        // Bounded Rakuten windows may all be filtered or contain duplicates
        // even though the provider reports more raw results. Do not show an
        // empty initial screen: try the independent NDL catalog and keep the
        // choice stable on subsequent pages.
        _ndlFallbackQuery = clean;
      } else {
        // A later Rakuten page can be empty without ending the source.
        // Continue this cursor rather than mixing catalogs mid-session.
        cursor.nextPage = page + 1;
        return const BookSearchBatch(books: [], hasMore: true);
      }
    }
    if (page == 1 || clean != _activeQuery || page != _nextSearchPage) {
      _resetSearch(clean);
    }
    final firstQuota = (count * 0.4).round();
    final secondQuota = (count * 0.3).round();
    final quotas = <int>[
      firstQuota,
      secondQuota,
      count - firstQuota - secondQuota,
    ];
    final candidates = <Book>[];
    final cursors = _cursors;
    final seenIds = _searchSeenIds;
    try {
      for (var i = 0; i < cursors.length; i++) {
        candidates.addAll(await _takeFromCursor(cursors[i], quotas[i], seenIds));
      }
      // If one field is exhausted, fill its spare slots from the others.
      var attemptsWithoutProgress = 0;
      while (candidates.length < count && attemptsWithoutProgress < 1) {
        var madeProgress = false;
        for (final cursor in cursors) {
          if (candidates.length >= count) break;
          final next = await _takeFromCursor(cursor, 1, seenIds);
          if (next.isNotEmpty) {
            candidates.addAll(next);
            madeProgress = true;
          }
        }
        if (madeProgress) {
          attemptsWithoutProgress = 0;
        } else {
          attemptsWithoutProgress++;
        }
      }
      // An earlier asynchronous search must not modify the new query cursor.
      if (!identical(cursors, _cursors)) {
        return const BookSearchBatch(books: [], hasMore: false);
      }
      _nextSearchPage = page + 1;
      final enriched = await OpenBdApi.enrich(candidates);
      final filtered = _filterForViewer(enriched);
      final result = rankSearchResults(filtered, clean)
          .take(count).toList(growable: false);
      // An upstream window can contain many ISBN-less catalog records.
      // Empty displayable books does not mean the provider has no more pages.
      final more = cursors.any(
        (cursor) => cursor.buffer.isNotEmpty || !cursor.finished,
      );
      return BookSearchBatch(books: result, hasMore: more);
    } on _CatalogTemporarilyUnavailable {
      return const BookSearchBatch(
        books: [], hasMore: true, temporarilyUnavailable: true,
      );
    } catch (_) {
      return const BookSearchBatch(
        books: [], hasMore: true, temporarilyUnavailable: true,
      );
    }
  }

  /// Compatibility entrypoint for admin lookup and existing search screens.
  Future<List<Book>> searchBooks(
    String query, {int page = 1, int count = 20}
  ) async => (await searchBooksPage(query, page: page, count: count)).books;

  static List<String> _keywordVariants(String query) {
    final original = query.trim();
    final compact = original.replaceAll(RegExp(r'[\s\u3000・･]+'), '');
    final variants = <String>{original, compact};
    final segments = original.split(RegExp(r'[\s\u3000・･]+'))
        .where((part) => part.length >= 2).toList();
    if (RegExp(r'[・･]').hasMatch(original) && segments.length > 1) {
      variants.add(segments.first);
    } else if (compact.length > 6 &&
        RegExp(r'[ぁ-んァ-ヶ一-龥]').hasMatch(compact)) {
      variants.add(compact.substring(0, 6));
    }
    return variants.where((x) => x.isNotEmpty).toList(growable: false);
  }

}

/// A search owns its own provider cursors and spare candidates. Changing
/// input discards the session rather than allowing old requests to mutate it.
class BookSearchSession {
  BookSearchSession._(this._repository, this.query) {
    if (query.isEmpty ||
        BookRepository._normalizeForSearch(query).isEmpty ||
        (!_repository.allowAdultContent &&
            ContentSafetyService.isAdultSearchQuery(query))) return;

    final fields = BookRepository.searchFieldPriority(query);
    final variants = RakutenApi.buildSearchKeywordVariants(query);
    final foreignFirst = RegExp(r'[a-zA-Z]').hasMatch(query) &&
        !RegExp(r'[ぁ-んァ-ヶ一-龥]').hasMatch(query);
    final endpoints = foreignFirst ? ['foreign', 'book'] : ['book', 'foreign'];
    if (_repository._stagingRakuten) {
      for (final term in RakutenApi.buildBroadSearchKeywordVariants(query)) {
        _sources.add(_ProgressiveSource('total', term));
      }
      for (final field in fields) {
        _sources.add(_ProgressiveSource(endpoints.first, query, field: field));
      }
    }
    // Try the independent catalog before exhausting hundreds of irrelevant
    // Rakuten pages. Only approved NDL-owned sources are searched.
    for (final field in fields) {
      _sources.add(_ProgressiveSource('ndl', query, field: field,
          provider: NdlApi.national));
    }
    if (_repository._stagingRakuten) {
      for (final field in fields) {
        _sources.add(_ProgressiveSource(endpoints.last, query, field: field));
      }
      for (final term in variants.skip(1)) {
        for (final endpoint in endpoints) {
          for (final field in fields) {
            _sources.add(_ProgressiveSource(endpoint, term, field: field));
          }
        }
      }
    }
    for (final provider in [NdlApi.national, NdlApi.inProcess]) {
      for (final term in variants) {
        if (provider == NdlApi.national && term == query) continue;
        for (final field in fields) {
          _sources.add(_ProgressiveSource('ndl', term, field: field,
              provider: provider));
        }
      }
    }
  }

  final BookRepository _repository;
  final String query;
  final Queue<_ProgressiveSource> _sources = Queue<_ProgressiveSource>();
  final Queue<Book> _pending = Queue<Book>();
  final Set<String> _seen = <String>{};
  int _remaining = 0;
  bool _loading = false;

  bool get hasMore => _pending.isNotEmpty || _sources.isNotEmpty;

  static String _key(Book book) {
    final isbn = book.isbn.replaceAll(RegExp(r'[\s-]'), '').toUpperCase();
    // ISBN-10 and ISBN-13 editions may be returned by different providers.
    if (RegExp(r'^\d{9}[\dX]
  const _RankedBook({
    required this.book,
    required this.priorityIndex,
    required this.quality,
    this.isExact = false,
  });

  final Book book;
  final int priorityIndex;
  final int quality;
  final bool isExact;
}

class _NdlFieldCursor {
  _NdlFieldCursor(this.field, this.variants);
  final BookSearchField field;
  final List<String> variants;
  final List<Book> buffer = <Book>[];
  int offset = 1;
  int providerIndex = 0;
  int variantIndex = 0;
  bool finished = false;

  String get provider =>
      providerIndex == 0 ? NdlApi.national : NdlApi.inProcess;
  String get variant => variants[variantIndex];

  void nextVariantOrProvider() {
    if (variantIndex + 1 < variants.length) {
      variantIndex++;
    } else if (providerIndex == 0) {
      providerIndex = 1;
      variantIndex = 0;
    } else {
      finished = true;
    }
    offset = 1;
  }
}


class _RakutenStagingCursor {
  final Queue<Book> ready = Queue<Book>();
  final List<List<Book>> pages = [];
  final Set<String> seenIds = <String>{};
  int upstreamPage = 1;
  bool finished = false;
}

/// Retains candidates not displayed in the current ten-book result page.
/// The upstream window is independent of the 4/3/3 UI allocation.
class _RakutenKeywordCursor {
  final Queue<Book> ready = Queue<Book>();
  final Set<String> seen = <String>{};
  int upstreamPage = 1;
  bool hasMoreUpstream = true;
  int nextPage = 1;
}

class _HomeCatalogSource {
  _HomeCatalogSource({
    required this.provider, this.any, this.title, this.from,
  });
  final String provider;
  final String? any;
  final String? title;
  final String? from;
  int offset = 1;
  int emptyWindows = 0;
}

class _HomeCatalogCursor {
  _HomeCatalogCursor(this.sources);
  final List<_HomeCatalogSource> sources;
  final Queue<Book> ready = Queue<Book>();
  final Set<String> seenIsbns = <String>{};
  final List<List<Book>> pages = [];
  int sourceIndex = 0;
}
).hasMatch(query) &&
            _normalizeForSearch(book.isbn).contains(normalized));
  }

  BookSearchSession createProgressiveSearch(String query) =>
      BookSearchSession._(this, _foldFullWidthAscii(query.trim()));

  List<Book> _filterForViewer(List<Book> books) =>
      ContentSafetyService.filterBooks(
        books, allowAdultContent: allowAdultContent,
      );

  Future<List<Book>> _enrichRakutenBooks(List<Book> books) =>
      rakutenBookEnricher != null
          ? rakutenBookEnricher!(books)
          : OpenBdApi.enrich(books);

  /// Preserve the legacy nine-card UI without dropping fetched candidates:
  /// Rakuten retrieved 27 records for nine cards. NDL often provides records
  /// without ISBN or language codes, so successive raw windows may be needed.
  Future<List<Book>> fetchBooksByGenre(String genre, {int page = 1}) async {
    if (page < 1 || page > 50) return const <Book>[];
    try {
      // Production and staging Cloudflare builds explicitly enable Rakuten.
      // Other builds preserve the NDL/Open Library rollback path.
      if (_stagingRakuten) {
        return await _fetchStagingRakutenSection(genre, page: page);
      }
      if (genre.contains('ベストセラー') || genre.contains('人気')) {
        final ranked = await (_popularCache ??=
            SupabaseService().fetchPopularBooks(limit: 200));
        final start = (page - 1) * 9;
        if (start >= ranked.length) return const <Book>[];
        final chosen = ranked.skip(start).take(9).toList(growable: false);
        return _filterForViewer(await OpenBdApi.enrich(chosen));
      }
      if (_isHomeGenre(genre)) {
        return await _fetchHomeSection(genre, page: page);
      }
      final incoming = await NdlApi.searchBySelectedGenre(
        selectedGenre: genre, page: page, count: 27,
      );
      return _randomRankedSelection(
        _filterForViewer(await OpenBdApi.enrich(incoming)), count: 9,
      );
    } catch (_) {
      return const <Book>[];
    }
  }

  static bool _isNewArrivalsGenre(String genre) => genre.contains('新着');

  static bool _isJapaneseGenre(String genre) => genre == '和書';

  static bool _isForeignGenre(String genre) =>
      genre.contains('English') || genre.contains('洋書');

  static bool _isHomeGenre(String genre) =>
      _isNewArrivalsGenre(genre) ||
      _isJapaneseGenre(genre) ||
      _isForeignGenre(genre);

  String _homeKey(String genre) {
    if (_isNewArrivalsGenre(genre)) return 'new-arrivals';
    if (_isJapaneseGenre(genre)) return 'japanese-language';
    return 'foreign-language';
  }

  /// Explicit user retry starts again at the first, complete-bibliography
  /// source, without invalidating the currently displayed page until fetched.
  void resetHomeBooks(String genre) {
    if (_stagingRakuten) {
      _rakutenStagingCursors.remove(genre);
      return;
    }
    if (_isHomeGenre(genre)) {
      _homeCatalogCursors.remove(_homeKey(genre));
    }
  }

  bool hasMoreHomeBooks(String genre) {
    if (_stagingRakuten) {
      final cursor = _rakutenStagingCursors[genre];
      return cursor == null || cursor.ready.isNotEmpty || !cursor.finished;
    }
    if (!_isHomeGenre(genre)) return true;
    final cursor = _homeCatalogCursors[_homeKey(genre)];
    if (cursor == null) return true;
    return cursor.ready.isNotEmpty || cursor.sourceIndex < cursor.sources.length;
  }

  /// Retain all 27 catalog rows in memory and show nine per page, instead of
  /// issuing a separate Rakuten request for every swipe or discarding 18 rows.
  /// The 27-item windows are serialized upstream by the Worker Durable Object.
  Future<List<Book>> _fetchStagingRakutenSection(
    String genre, {required int page}
  ) async {
    final cursor = _rakutenStagingCursors.putIfAbsent(
      genre, () => _RakutenStagingCursor(),
    );
    while (cursor.pages.length < page) {
      if (cursor.ready.isEmpty && cursor.finished) return const <Book>[];
      final next = <Book>[];
      var windows = 0;
      while (next.length < 9) {
        if (cursor.ready.isNotEmpty) {
          next.add(cursor.ready.removeFirst());
          continue;
        }
        if (cursor.finished || windows >= 2) break;
        final upstreamPage = cursor.upstreamPage++;
        // '和書' is a UI section name, not a Rakuten query keyword: the
        // ordinary Japanese BooksBook API starts at genre 001.
        final requestGenre = genre == '和書' ? '' : genre;
        final incoming = stagingRakutenGenreFetcher != null
            ? await stagingRakutenGenreFetcher!(requestGenre, upstreamPage, 27)
            : await RakutenApi.searchBySelectedGenre(
                selectedGenre: requestGenre,
                page: upstreamPage,
                count: 27,
              );
        windows++;
        if (incoming.length < 27) cursor.finished = true;
        final safe = _filterForViewer(await _enrichRakutenBooks(incoming));
        for (final book in safe) {
          if (cursor.seenIds.add(book.id)) cursor.ready.addLast(book);
        }
      }
      if (next.isEmpty) return const <Book>[];
      cursor.pages.add(List<Book>.unmodifiable(next));
    }
    return cursor.pages[page - 1];
  }

  _HomeCatalogCursor _createHomeCursor(String genre) {
    if (_isNewArrivalsGenre(genre)) {
      // Keep the first query narrow: a one-year unqualified publication-date
      // scan frequently times out and creates repeated 502s on pagination.
      // Keep the query limited to recently published titles. This OpenSearch
      // date filter is NOT a registration-datestamp query; a future scheduled
      // OAI-PMH harvester could supply a more faithful new-arrival ranking.
      final from = DateTime.now()
          .subtract(const Duration(days: 90))
          .toIso8601String().substring(0, 10);
      return _HomeCatalogCursor([
        // NDL's dedicated 新着書誌情報 source. After normalizing hyphenated
        // ISBNs, valid in-process records are no longer discarded.
        _HomeCatalogSource(provider: NdlApi.inProcess, from: from),
        // Fall back to completed national bibliography if the dedicated
        // provider is unavailable or has too few usable ISBNs.
        _HomeCatalogSource(provider: NdlApi.national, from: from),
      ]);
    }
    if (_isJapaneseGenre(genre)) {
      // National bibliography remains the authoritative metadata source.
      // Narrow by title, then accept only explicit Japanese-language records.
      // These are discovery samples, not a complete listing of Japanese books.
      return _HomeCatalogCursor([
        _HomeCatalogSource(provider: NdlApi.national, title: '日本'),
        _HomeCatalogSource(provider: NdlApi.national, title: '物語'),
        _HomeCatalogSource(provider: NdlApi.national, title: '文学'),
      ]);
    }
    return _HomeCatalogCursor([
      // A provider-only ndl-boj scan timed out after 18 seconds. Every
      // OpenSearch request must include a real query term. Exact eng filtering
      // is performed after NDL returns the results, never inferred from
      // the source or an English keyword alone.
      _HomeCatalogSource(provider: NdlApi.foreignBibliography, title: 'Japan'),
      _HomeCatalogSource(provider: NdlApi.foreignBibliography, title: 'Tokyo'),
      _HomeCatalogSource(provider: NdlApi.holdings, title: 'Japan'),
      _HomeCatalogSource(provider: NdlApi.holdings, title: 'Tokyo'),
    ]);
  }

  Future<NdlSearchBatch> _fetchHomeWindow(
    _HomeCatalogSource source, int count, {required String genre}
  ) {
    if (homeFetcher != null) {
      return homeFetcher!(
        provider: source.provider, any: source.any, title: source.title,
        from: source.from, start: source.offset, count: count,
      );
    }
    if (_isJapaneseGenre(genre) || _isForeignGenre(genre)) {
      // The real NDL OpenSearch RSS has no language element. Never infer
      // language from the NDL provider or the title. This low-volume API
      // checks each edition's explicit language and ISBN instead.
      return HomeCatalogApi.searchPage(
        language: _isJapaneseGenre(genre) ? 'jpn' : 'eng',
        topic: source.title!,
        start: source.offset,
        genre: genre,
      );
    }
    return NdlApi.searchPage(
      provider: source.provider, any: source.any, title: source.title,
      from: source.from, start: source.offset, count: count, genre: genre,
    );
  }

  Future<List<Book>> _fetchHomeSection(
    String genre, {required int page}
  ) async {
    final key = _homeKey(genre);
    final cursor = _homeCatalogCursors.putIfAbsent(
      key, () => _createHomeCursor(genre),
    );
    while (cursor.pages.length < page) {
      if (cursor.ready.isEmpty &&
          cursor.sourceIndex >= cursor.sources.length) {
        return const <Book>[];
      }
      final next = await _nextHomePage(cursor, genre: genre);
      if (next.isEmpty) return const <Book>[];
      cursor.pages.add(next);
    }
    return cursor.pages[page - 1];
  }

  Future<List<Book>> _nextHomePage(
    _HomeCatalogCursor cursor, {required String genre}
  ) async {
    final page = <Book>[];
    final newArrivals = _isNewArrivalsGenre(genre);
    final japanese = _isJapaneseGenre(genre);
    var requests = 0;
    // Network is bounded to avoid hammering NDL or blocking the home screen
    // indefinitely. Already-retrieved eligible books are never discarded.
    // Edition-level home lookup already batches many works per request.
    // Cap uncached fetches to two windows rather than scanning four
    // external pages on initial view. Existing injected NDL tests remain
    // unchanged; new-arrivals continue to use their original four windows.
    final maxRawWindowsPerPage =
        homeFetcher == null && !newArrivals ? 2 : 4;
    const legacyCandidateWindow = 27;

    while (page.length < 9) {
      if (cursor.ready.isNotEmpty) {
        page.add(cursor.ready.removeFirst());
        continue;
      }
      if (cursor.sourceIndex >= cursor.sources.length ||
          requests >= maxRawWindowsPerPage) {
        break;
      }
      final source = cursor.sources[cursor.sourceIndex];
      if (source.offset > 500) {
        cursor.sourceIndex++;
        continue;
      }
      final count = min(legacyCandidateWindow, 501 - source.offset);
      final response = await _fetchHomeWindow(
        source, count, genre: genre,
      );
      requests++;
      if (response.temporarilyUnavailable) {
        // A 502/503/504 must not advance the raw offset or be interpreted
        // as the end of the catalogue. Try the alternative provider once;
        // if both fail, the UI offers a manual retry rather than looping.
        if (cursor.sourceIndex + 1 < cursor.sources.length) {
          cursor.sourceIndex++;
          continue;
        }
        break;
      }
      source.offset += response.rawCount;

      final candidates = <Book>[];
      for (final book in response.books) {
        // Keep home language sections strict and independent. Do not filter
        // the shared 新着 or ordinary search by language.
        if (japanese && !NdlApi.isJapaneseLanguage(book)) continue;
        if (!newArrivals && !japanese &&
            !NdlApi.isEnglishLanguage(book)) continue;
        if (cursor.seenIsbns.add(book.id)) candidates.add(book);
      }
      final enriched = await OpenBdApi.enrich(candidates);
      final safe = _filterForViewer(enriched);
      if (newArrivals) {
        // NDL OpenSearch is not globally sorted by publication date.
        // Sort each retrieved window, preserving undisplayed candidates.
        safe.sort((a, b) => b.pubDate.compareTo(a.pubDate));
      }
      cursor.ready.addAll(safe);

      if (!response.hasMore || response.rawCount == 0 ||
          source.offset > 500) {
        cursor.sourceIndex++;
      } else if (safe.isEmpty) {
        source.emptyWindows++;
        // A first window containing only draft, ISBN-less or restricted
        // records is not useful for the home section. Switch providers now
        // instead of issuing an expensive unqualified idx=28 request.
        if (source.emptyWindows >= 1) cursor.sourceIndex++;
      } else {
        source.emptyWindows = 0;
      }
    }
    return page;
  }

  List<Book> _randomRankedSelection(List<Book> ranked, {
    required int count,
  }) {
    if (ranked.length <= count) return List<Book>.from(ranked);
    final indexes = List<int>.generate(ranked.length, (index) => index)
      ..shuffle(_homeRandom);
    indexes
      ..removeRange(count, indexes.length)
      ..sort();
    return indexes.map((index) => ranked[index]).toList(growable: false);
  }

  Future<List<Book>> fetchAllBooks() async {
    try {
      if (_stagingRakuten) {
        final books = stagingRakutenGenreFetcher != null
            ? await stagingRakutenGenreFetcher!('', 1, 20)
            : await RakutenApi.searchBySelectedGenre(
                selectedGenre: '', page: 1, count: 20,
              );
        return _filterForViewer(await _enrichRakutenBooks(books));
      }
      final books = await NdlApi.search(
        any: '本', provider: NdlApi.national, count: 20,
      );
      return _filterForViewer(await OpenBdApi.enrich(books));
    } catch (_) {
      return const <Book>[];
    }
  }

  void _resetSearch(String query) {
    _activeQuery = query;
    _nextSearchPage = 1;
    _searchSeenIds = <String>{};
    final fields = searchFieldPriority(query);
    final variants = _keywordVariants(query);
    _cursors = fields.map((field) =>
        _NdlFieldCursor(field, variants)).toList(growable: false);
  }

  Future<NdlSearchBatch> _fetchField(
    _NdlFieldCursor cursor, int start, int count,
  ) {
    if (fieldFetcher != null) {
      return fieldFetcher!(cursor.field, cursor.variant,
          cursor.provider, start, count);
    }
    return NdlApi.searchPage(
      title: cursor.field == BookSearchField.title ? cursor.variant : null,
      creator: cursor.field == BookSearchField.author ? cursor.variant : null,
      publisher: cursor.field == BookSearchField.publisher ? cursor.variant : null,
      provider: cursor.provider,
      start: start,
      count: count,
    );
  }

  /// Pull results from a source cursor without losing the unused half of a
  /// source page. Only upstream rawCount advances the NDL offset; ISBN-less
  /// records still occupy upstream slots.
  Future<List<Book>> _takeFromCursor(
    _NdlFieldCursor cursor, int wanted, Set<String> seenIds,
  ) async {
    final collected = <Book>[];
    var upstreamRequests = 0;
    while (collected.length < wanted) {
      if (cursor.buffer.isNotEmpty) {
        final book = cursor.buffer.removeAt(0);
        if (seenIds.add(book.id)) collected.add(book);
        continue;
      }
      if (cursor.finished || upstreamRequests >= 2) break;
      if (cursor.offset > 480) {
        cursor.nextVariantOrProvider();
        continue;
      }
      final requestCount = min(20, 501 - cursor.offset);
      if (requestCount < 1) {
        cursor.nextVariantOrProvider();
        continue;
      }
      final batch = await _fetchField(
        cursor, cursor.offset, requestCount,
      );
      upstreamRequests++;
      // Do not consume an upstream cursor on a 429, 502, 503 or timeout.
      // Otherwise retries silently skip the relevant search results.
      if (batch.temporarilyUnavailable) {
        throw const _CatalogTemporarilyUnavailable();
      }
      cursor.offset += batch.rawCount;
      cursor.buffer.addAll(batch.books);
      if (!batch.hasMore || batch.rawCount == 0) {
        cursor.nextVariantOrProvider();
      }
    }
    return collected;
  }

  /// Stable cursor-based pagination with existing title/author/publisher
  /// priority and 4/3/3 allocation for a 10-book result page. This avoids
  /// discarding unused upstream records when fewer slots are requested.
  Future<BookSearchBatch> searchBooksPage(
    String query, {int page = 1, int count = 10}
  ) async {
    final clean = _foldFullWidthAscii(query.trim());
    if (clean.isEmpty) {
      return BookSearchBatch(books: await fetchAllBooks(), hasMore: false);
    }
    if (!allowAdultContent &&
        ContentSafetyService.isAdultSearchQuery(clean)) {
      return const BookSearchBatch(books: [], hasMore: false);
    }
    // A new first-page search is allowed to try Rakuten again. Subsequent
    // NDL pages must not switch providers halfway through the result list.
    if (page == 1) _ndlFallbackQuery = null;
    if (_stagingRakuten && _ndlFallbackQuery != clean) {
      if (stagingRakutenKeywordFetcher != null) {
        // Preserve injected test semantics independently of production cursor.
        try {
          final incoming = await stagingRakutenKeywordFetcher!(clean, page, count);
          final results = rankSearchResults(
            _filterForViewer(await _enrichRakutenBooks(incoming)), clean,
          ).take(count).toList(growable: false);
          return BookSearchBatch(
            books: results, hasMore: incoming.length >= count && results.isNotEmpty,
          );
        } catch (_) {
          return const BookSearchBatch(
            books: [], hasMore: true, temporarilyUnavailable: true,
          );
        }
      }

      if (page == 1 || clean != _rakutenKeywordQuery ||
          _rakutenKeywordCursor == null ||
          page != _rakutenKeywordCursor!.nextPage) {
        _rakutenKeywordCursor = _RakutenKeywordCursor();
        _rakutenKeywordQuery = clean;
      }
      final cursor = _rakutenKeywordCursor!;
      var failed = false;
      try {
        // Empty/filtered/duplicate-heavy windows may require more than one
        // upstream page. Cap each click to two network windows.
        var windows = 0;
        while (cursor.ready.length < count &&
            cursor.hasMoreUpstream && windows < 2) {
          windows++;
          final fields = searchFieldPriority(clean)
              .map((field) => field.apiName).toList();
          // Match the openBD batch size: one upstream window can supply
          // multiple ten-card UI pages without a separate Rakuten request.
          final fetchCount = max(count, OpenBdApi.batchSize).clamp(1, 30).toInt();
          final batch = rakutenKeywordPageFetcher != null
              ? await rakutenKeywordPageFetcher!(
                  clean, cursor.upstreamPage, fetchCount, fields,
                )
              : await RakutenApi.searchByKeywordPage(
                  keyword: clean,
                  page: cursor.upstreamPage,
                  count: fetchCount,
                  searchFields: fields,
                );
          if (!identical(cursor, _rakutenKeywordCursor)) {
            return const BookSearchBatch(books: [], hasMore: false);
          }
          // Only advance once every field for this upstream page completed.
          // A partial failure must be retried at the SAME upstream page:
          // otherwise a strong title/author result can be skipped forever.
          if (!batch.temporarilyUnavailable) {
            cursor.upstreamPage++;
          } else {
            failed = true;
          }
          cursor.hasMoreUpstream = batch.hasMore;
          final enriched = _filterForViewer(
            await _enrichRakutenBooks(batch.books),
          );
          final ordered = rankSearchResults(enriched, clean);
          for (final book in ordered) {
            if (cursor.seen.add(book.id)) cursor.ready.add(book);
          }
          if (batch.temporarilyUnavailable) break;
        }
      } catch (_) {
        failed = true;
      }
      if (!identical(cursor, _rakutenKeywordCursor)) {
        return const BookSearchBatch(books: [], hasMore: false);
      }
      if (cursor.ready.isNotEmpty) {
        final shown = <Book>[];
        while (shown.length < count && cursor.ready.isNotEmpty) {
          shown.add(cursor.ready.removeFirst());
        }
        cursor.nextPage = page + 1;
        return BookSearchBatch(
          books: shown,
          hasMore: cursor.ready.isNotEmpty || cursor.hasMoreUpstream,
          temporarilyUnavailable: false,
        );
      }
      if (failed) {
        // Do not report an API outage as zero matching books. Reuse the
        // independent NDL catalog below for the initial lookup.
        if (page > 1) {
          return const BookSearchBatch(
            books: [], hasMore: true, temporarilyUnavailable: true,
          );
        }
        _ndlFallbackQuery = clean;
      } else if (!cursor.hasMoreUpstream) {
        // Only the first page may choose NDL. Never mix Rakuten page 1
        // with NDL page 2 if Rakuten's last window was exhausted.
        if (page > 1) {
          return const BookSearchBatch(books: [], hasMore: false);
        }
        _ndlFallbackQuery = clean;
      } else if (page == 1) {
        // Bounded Rakuten windows may all be filtered or contain duplicates
        // even though the provider reports more raw results. Do not show an
        // empty initial screen: try the independent NDL catalog and keep the
        // choice stable on subsequent pages.
        _ndlFallbackQuery = clean;
      } else {
        // A later Rakuten page can be empty without ending the source.
        // Continue this cursor rather than mixing catalogs mid-session.
        cursor.nextPage = page + 1;
        return const BookSearchBatch(books: [], hasMore: true);
      }
    }
    if (page == 1 || clean != _activeQuery || page != _nextSearchPage) {
      _resetSearch(clean);
    }
    final firstQuota = (count * 0.4).round();
    final secondQuota = (count * 0.3).round();
    final quotas = <int>[
      firstQuota,
      secondQuota,
      count - firstQuota - secondQuota,
    ];
    final candidates = <Book>[];
    final cursors = _cursors;
    final seenIds = _searchSeenIds;
    try {
      for (var i = 0; i < cursors.length; i++) {
        candidates.addAll(await _takeFromCursor(cursors[i], quotas[i], seenIds));
      }
      // If one field is exhausted, fill its spare slots from the others.
      var attemptsWithoutProgress = 0;
      while (candidates.length < count && attemptsWithoutProgress < 1) {
        var madeProgress = false;
        for (final cursor in cursors) {
          if (candidates.length >= count) break;
          final next = await _takeFromCursor(cursor, 1, seenIds);
          if (next.isNotEmpty) {
            candidates.addAll(next);
            madeProgress = true;
          }
        }
        if (madeProgress) {
          attemptsWithoutProgress = 0;
        } else {
          attemptsWithoutProgress++;
        }
      }
      // An earlier asynchronous search must not modify the new query cursor.
      if (!identical(cursors, _cursors)) {
        return const BookSearchBatch(books: [], hasMore: false);
      }
      _nextSearchPage = page + 1;
      final enriched = await OpenBdApi.enrich(candidates);
      final filtered = _filterForViewer(enriched);
      final result = rankSearchResults(filtered, clean)
          .take(count).toList(growable: false);
      // An upstream window can contain many ISBN-less catalog records.
      // Empty displayable books does not mean the provider has no more pages.
      final more = cursors.any(
        (cursor) => cursor.buffer.isNotEmpty || !cursor.finished,
      );
      return BookSearchBatch(books: result, hasMore: more);
    } on _CatalogTemporarilyUnavailable {
      return const BookSearchBatch(
        books: [], hasMore: true, temporarilyUnavailable: true,
      );
    } catch (_) {
      return const BookSearchBatch(
        books: [], hasMore: true, temporarilyUnavailable: true,
      );
    }
  }

  /// Compatibility entrypoint for admin lookup and existing search screens.
  Future<List<Book>> searchBooks(
    String query, {int page = 1, int count = 20}
  ) async => (await searchBooksPage(query, page: page, count: count)).books;

  static List<String> _keywordVariants(String query) {
    final original = query.trim();
    final compact = original.replaceAll(RegExp(r'[\s\u3000・･]+'), '');
    final variants = <String>{original, compact};
    final segments = original.split(RegExp(r'[\s\u3000・･]+'))
        .where((part) => part.length >= 2).toList();
    if (RegExp(r'[・･]').hasMatch(original) && segments.length > 1) {
      variants.add(segments.first);
    } else if (compact.length > 6 &&
        RegExp(r'[ぁ-んァ-ヶ一-龥]').hasMatch(compact)) {
      variants.add(compact.substring(0, 6));
    }
    return variants.where((x) => x.isNotEmpty).toList(growable: false);
  }

}

class _RankedBook {
  const _RankedBook({
    required this.book,
    required this.priorityIndex,
    required this.quality,
    this.isExact = false,
  });

  final Book book;
  final int priorityIndex;
  final int quality;
  final bool isExact;
}

class _NdlFieldCursor {
  _NdlFieldCursor(this.field, this.variants);
  final BookSearchField field;
  final List<String> variants;
  final List<Book> buffer = <Book>[];
  int offset = 1;
  int providerIndex = 0;
  int variantIndex = 0;
  bool finished = false;

  String get provider =>
      providerIndex == 0 ? NdlApi.national : NdlApi.inProcess;
  String get variant => variants[variantIndex];

  void nextVariantOrProvider() {
    if (variantIndex + 1 < variants.length) {
      variantIndex++;
    } else if (providerIndex == 0) {
      providerIndex = 1;
      variantIndex = 0;
    } else {
      finished = true;
    }
    offset = 1;
  }
}


class _RakutenStagingCursor {
  final Queue<Book> ready = Queue<Book>();
  final List<List<Book>> pages = [];
  final Set<String> seenIds = <String>{};
  int upstreamPage = 1;
  bool finished = false;
}

/// Retains candidates not displayed in the current ten-book result page.
/// The upstream window is independent of the 4/3/3 UI allocation.
class _RakutenKeywordCursor {
  final Queue<Book> ready = Queue<Book>();
  final Set<String> seen = <String>{};
  int upstreamPage = 1;
  bool hasMoreUpstream = true;
  int nextPage = 1;
}

class _HomeCatalogSource {
  _HomeCatalogSource({
    required this.provider, this.any, this.title, this.from,
  });
  final String provider;
  final String? any;
  final String? title;
  final String? from;
  int offset = 1;
  int emptyWindows = 0;
}

class _HomeCatalogCursor {
  _HomeCatalogCursor(this.sources);
  final List<_HomeCatalogSource> sources;
  final Queue<Book> ready = Queue<Book>();
  final Set<String> seenIsbns = <String>{};
  final List<List<Book>> pages = [];
  int sourceIndex = 0;
}
).hasMatch(isbn)) {
      final body = '978${isbn.substring(0, 9)}';
      var sum = 0;
      for (var i = 0; i < body.length; i++) {
        sum += int.parse(body[i]) * (i.isEven ? 1 : 3);
      }
      return '$body${(10 - sum % 10) % 10}';
    }
    return isbn.isEmpty ? book.id : isbn;
  }

  /// Publish a small, age-filtered group as soon as it is available.
  /// Continue until the requested display quota is filled or all sources
  /// are exhausted. A failed provider is skipped for this attempt, not
  /// permanently consumed; retries resume the unfinished quota.
  Future<BookSearchBatch> loadNext({
    int count = 10,
    required bool Function() isCancelled,
    required void Function(List<Book>) onBooks,
  }) async {
    if (_loading || isCancelled()) {
      return BookSearchBatch(books: const [], hasMore: hasMore);
    }
    _loading = true;
    if (_remaining == 0) _remaining = count.clamp(1, 30).toInt();
    final delivered = <Book>[];
    final failedProviders = <String>{};
    try {
      while (_remaining > 0 && hasMore && !isCancelled()) {
        if (_pending.isNotEmpty) {
          final group = <Book>[];
          while (group.length < _remaining && _pending.isNotEmpty) {
            group.add(_pending.removeFirst());
          }
          // Retain the existing safety enrichment; do not reveal a book
          // before its age information has been checked.
          final safe = _repository._filterForViewer(
            await _repository._enrichRakutenBooks(group),
          );
          if (isCancelled()) break;
          if (safe.isNotEmpty) {
            _remaining -= safe.length;
            delivered.addAll(safe);
            onBooks(safe);
          }
          continue;
        }

        if (_sources.every((source) => failedProviders.contains(source.family))) break;
        final source = _sources.removeFirst();
        if (failedProviders.contains(source.family)) {
          _sources.addLast(source);
          continue;
        }
        List<Book> books;
        try {
          if (source.endpoint == 'ndl') {
            final size = min(100, 501 - source.position);
            final field = source.field!;
            final injected = _repository.fieldFetcher;
            final result = injected != null
                ? await injected(field, source.term, source.provider!,
                    source.position, size)
                : await NdlApi.searchPage(
                    title: field == BookSearchField.title ? source.term : null,
                    creator: field == BookSearchField.author ? source.term : null,
                    publisher: field == BookSearchField.publisher ? source.term : null,
                    provider: source.provider!,
                    start: source.position, count: size,
                  );
            if (result.temporarilyUnavailable) {
              throw const _CatalogTemporarilyUnavailable();
            }
            books = result.books;
            source.position += result.rawCount;
            if (result.hasMore && result.rawCount > 0 && source.position <= 500) {
              _sources.addLast(source);
            }
          } else {
            final injected = _repository.progressiveRakutenFetcher;
            final result = injected != null
                ? await injected(source.endpoint, source.term,
                    source.field?.apiName, source.position, 30)
                : await RakutenApi.searchCatalogWindow(
                    endpoint: source.endpoint, keyword: source.term,
                    field: source.field?.apiName, page: source.position, count: 30,
                  );
            if (result.temporarilyUnavailable) {
              throw const _CatalogTemporarilyUnavailable();
            }
            books = result.books;
            source.position++;
            if (result.hasMore && source.position <= 100) {
              _sources.addLast(source);
            }
          }
        } catch (_) {
          failedProviders.add(source.family);
          _sources.addLast(source);
          continue;
        }
        if (isCancelled()) break;
        // Preserve provider arrival order across requests, while ordering
        // candidates within each received window by match quality.
        final matches = books.where((book) =>
            BookRepository.matchesSearchQuery(book, query) &&
            _seen.add(_key(book)));
        _pending.addAll(BookRepository.rankSearchResults(matches, query));
      }
      final unavailable = _remaining > 0 && _sources.isNotEmpty &&
          _pending.isEmpty && failedProviders.isNotEmpty;
      if (!hasMore) _remaining = 0;
      return BookSearchBatch(
        books: delivered, hasMore: hasMore,
        temporarilyUnavailable: unavailable,
      );
    } finally {
      _loading = false;
    }
  }
}

class _ProgressiveSource {
  _ProgressiveSource(this.endpoint, this.term, {this.field, this.provider});
  final String endpoint;
  final String term;
  final BookSearchField? field;
  final String? provider;
  int position = 1;
  String get family => endpoint == 'ndl' ? 'ndl' : 'rakuten';
}

class _RankedBook {
  const _RankedBook({
    required this.book,
    required this.priorityIndex,
    required this.quality,
    this.isExact = false,
  });

  final Book book;
  final int priorityIndex;
  final int quality;
  final bool isExact;
}

class _NdlFieldCursor {
  _NdlFieldCursor(this.field, this.variants);
  final BookSearchField field;
  final List<String> variants;
  final List<Book> buffer = <Book>[];
  int offset = 1;
  int providerIndex = 0;
  int variantIndex = 0;
  bool finished = false;

  String get provider =>
      providerIndex == 0 ? NdlApi.national : NdlApi.inProcess;
  String get variant => variants[variantIndex];

  void nextVariantOrProvider() {
    if (variantIndex + 1 < variants.length) {
      variantIndex++;
    } else if (providerIndex == 0) {
      providerIndex = 1;
      variantIndex = 0;
    } else {
      finished = true;
    }
    offset = 1;
  }
}


class _RakutenStagingCursor {
  final Queue<Book> ready = Queue<Book>();
  final List<List<Book>> pages = [];
  final Set<String> seenIds = <String>{};
  int upstreamPage = 1;
  bool finished = false;
}

/// Retains candidates not displayed in the current ten-book result page.
/// The upstream window is independent of the 4/3/3 UI allocation.
class _RakutenKeywordCursor {
  final Queue<Book> ready = Queue<Book>();
  final Set<String> seen = <String>{};
  int upstreamPage = 1;
  bool hasMoreUpstream = true;
  int nextPage = 1;
}

class _HomeCatalogSource {
  _HomeCatalogSource({
    required this.provider, this.any, this.title, this.from,
  });
  final String provider;
  final String? any;
  final String? title;
  final String? from;
  int offset = 1;
  int emptyWindows = 0;
}

class _HomeCatalogCursor {
  _HomeCatalogCursor(this.sources);
  final List<_HomeCatalogSource> sources;
  final Queue<Book> ready = Queue<Book>();
  final Set<String> seenIsbns = <String>{};
  final List<List<Book>> pages = [];
  int sourceIndex = 0;
}
).hasMatch(query) &&
            _normalizeForSearch(book.isbn).contains(normalized));
  }

  BookSearchSession createProgressiveSearch(String query) =>
      BookSearchSession._(this, _foldFullWidthAscii(query.trim()));

  List<Book> _filterForViewer(List<Book> books) =>
      ContentSafetyService.filterBooks(
        books, allowAdultContent: allowAdultContent,
      );

  Future<List<Book>> _enrichRakutenBooks(List<Book> books) =>
      rakutenBookEnricher != null
          ? rakutenBookEnricher!(books)
          : OpenBdApi.enrich(books);

  /// Preserve the legacy nine-card UI without dropping fetched candidates:
  /// Rakuten retrieved 27 records for nine cards. NDL often provides records
  /// without ISBN or language codes, so successive raw windows may be needed.
  Future<List<Book>> fetchBooksByGenre(String genre, {int page = 1}) async {
    if (page < 1 || page > 50) return const <Book>[];
    try {
      // Production and staging Cloudflare builds explicitly enable Rakuten.
      // Other builds preserve the NDL/Open Library rollback path.
      if (_stagingRakuten) {
        return await _fetchStagingRakutenSection(genre, page: page);
      }
      if (genre.contains('ベストセラー') || genre.contains('人気')) {
        final ranked = await (_popularCache ??=
            SupabaseService().fetchPopularBooks(limit: 200));
        final start = (page - 1) * 9;
        if (start >= ranked.length) return const <Book>[];
        final chosen = ranked.skip(start).take(9).toList(growable: false);
        return _filterForViewer(await OpenBdApi.enrich(chosen));
      }
      if (_isHomeGenre(genre)) {
        return await _fetchHomeSection(genre, page: page);
      }
      final incoming = await NdlApi.searchBySelectedGenre(
        selectedGenre: genre, page: page, count: 27,
      );
      return _randomRankedSelection(
        _filterForViewer(await OpenBdApi.enrich(incoming)), count: 9,
      );
    } catch (_) {
      return const <Book>[];
    }
  }

  static bool _isNewArrivalsGenre(String genre) => genre.contains('新着');

  static bool _isJapaneseGenre(String genre) => genre == '和書';

  static bool _isForeignGenre(String genre) =>
      genre.contains('English') || genre.contains('洋書');

  static bool _isHomeGenre(String genre) =>
      _isNewArrivalsGenre(genre) ||
      _isJapaneseGenre(genre) ||
      _isForeignGenre(genre);

  String _homeKey(String genre) {
    if (_isNewArrivalsGenre(genre)) return 'new-arrivals';
    if (_isJapaneseGenre(genre)) return 'japanese-language';
    return 'foreign-language';
  }

  /// Explicit user retry starts again at the first, complete-bibliography
  /// source, without invalidating the currently displayed page until fetched.
  void resetHomeBooks(String genre) {
    if (_stagingRakuten) {
      _rakutenStagingCursors.remove(genre);
      return;
    }
    if (_isHomeGenre(genre)) {
      _homeCatalogCursors.remove(_homeKey(genre));
    }
  }

  bool hasMoreHomeBooks(String genre) {
    if (_stagingRakuten) {
      final cursor = _rakutenStagingCursors[genre];
      return cursor == null || cursor.ready.isNotEmpty || !cursor.finished;
    }
    if (!_isHomeGenre(genre)) return true;
    final cursor = _homeCatalogCursors[_homeKey(genre)];
    if (cursor == null) return true;
    return cursor.ready.isNotEmpty || cursor.sourceIndex < cursor.sources.length;
  }

  /// Retain all 27 catalog rows in memory and show nine per page, instead of
  /// issuing a separate Rakuten request for every swipe or discarding 18 rows.
  /// The 27-item windows are serialized upstream by the Worker Durable Object.
  Future<List<Book>> _fetchStagingRakutenSection(
    String genre, {required int page}
  ) async {
    final cursor = _rakutenStagingCursors.putIfAbsent(
      genre, () => _RakutenStagingCursor(),
    );
    while (cursor.pages.length < page) {
      if (cursor.ready.isEmpty && cursor.finished) return const <Book>[];
      final next = <Book>[];
      var windows = 0;
      while (next.length < 9) {
        if (cursor.ready.isNotEmpty) {
          next.add(cursor.ready.removeFirst());
          continue;
        }
        if (cursor.finished || windows >= 2) break;
        final upstreamPage = cursor.upstreamPage++;
        // '和書' is a UI section name, not a Rakuten query keyword: the
        // ordinary Japanese BooksBook API starts at genre 001.
        final requestGenre = genre == '和書' ? '' : genre;
        final incoming = stagingRakutenGenreFetcher != null
            ? await stagingRakutenGenreFetcher!(requestGenre, upstreamPage, 27)
            : await RakutenApi.searchBySelectedGenre(
                selectedGenre: requestGenre,
                page: upstreamPage,
                count: 27,
              );
        windows++;
        if (incoming.length < 27) cursor.finished = true;
        final safe = _filterForViewer(await _enrichRakutenBooks(incoming));
        for (final book in safe) {
          if (cursor.seenIds.add(book.id)) cursor.ready.addLast(book);
        }
      }
      if (next.isEmpty) return const <Book>[];
      cursor.pages.add(List<Book>.unmodifiable(next));
    }
    return cursor.pages[page - 1];
  }

  _HomeCatalogCursor _createHomeCursor(String genre) {
    if (_isNewArrivalsGenre(genre)) {
      // Keep the first query narrow: a one-year unqualified publication-date
      // scan frequently times out and creates repeated 502s on pagination.
      // Keep the query limited to recently published titles. This OpenSearch
      // date filter is NOT a registration-datestamp query; a future scheduled
      // OAI-PMH harvester could supply a more faithful new-arrival ranking.
      final from = DateTime.now()
          .subtract(const Duration(days: 90))
          .toIso8601String().substring(0, 10);
      return _HomeCatalogCursor([
        // NDL's dedicated 新着書誌情報 source. After normalizing hyphenated
        // ISBNs, valid in-process records are no longer discarded.
        _HomeCatalogSource(provider: NdlApi.inProcess, from: from),
        // Fall back to completed national bibliography if the dedicated
        // provider is unavailable or has too few usable ISBNs.
        _HomeCatalogSource(provider: NdlApi.national, from: from),
      ]);
    }
    if (_isJapaneseGenre(genre)) {
      // National bibliography remains the authoritative metadata source.
      // Narrow by title, then accept only explicit Japanese-language records.
      // These are discovery samples, not a complete listing of Japanese books.
      return _HomeCatalogCursor([
        _HomeCatalogSource(provider: NdlApi.national, title: '日本'),
        _HomeCatalogSource(provider: NdlApi.national, title: '物語'),
        _HomeCatalogSource(provider: NdlApi.national, title: '文学'),
      ]);
    }
    return _HomeCatalogCursor([
      // A provider-only ndl-boj scan timed out after 18 seconds. Every
      // OpenSearch request must include a real query term. Exact eng filtering
      // is performed after NDL returns the results, never inferred from
      // the source or an English keyword alone.
      _HomeCatalogSource(provider: NdlApi.foreignBibliography, title: 'Japan'),
      _HomeCatalogSource(provider: NdlApi.foreignBibliography, title: 'Tokyo'),
      _HomeCatalogSource(provider: NdlApi.holdings, title: 'Japan'),
      _HomeCatalogSource(provider: NdlApi.holdings, title: 'Tokyo'),
    ]);
  }

  Future<NdlSearchBatch> _fetchHomeWindow(
    _HomeCatalogSource source, int count, {required String genre}
  ) {
    if (homeFetcher != null) {
      return homeFetcher!(
        provider: source.provider, any: source.any, title: source.title,
        from: source.from, start: source.offset, count: count,
      );
    }
    if (_isJapaneseGenre(genre) || _isForeignGenre(genre)) {
      // The real NDL OpenSearch RSS has no language element. Never infer
      // language from the NDL provider or the title. This low-volume API
      // checks each edition's explicit language and ISBN instead.
      return HomeCatalogApi.searchPage(
        language: _isJapaneseGenre(genre) ? 'jpn' : 'eng',
        topic: source.title!,
        start: source.offset,
        genre: genre,
      );
    }
    return NdlApi.searchPage(
      provider: source.provider, any: source.any, title: source.title,
      from: source.from, start: source.offset, count: count, genre: genre,
    );
  }

  Future<List<Book>> _fetchHomeSection(
    String genre, {required int page}
  ) async {
    final key = _homeKey(genre);
    final cursor = _homeCatalogCursors.putIfAbsent(
      key, () => _createHomeCursor(genre),
    );
    while (cursor.pages.length < page) {
      if (cursor.ready.isEmpty &&
          cursor.sourceIndex >= cursor.sources.length) {
        return const <Book>[];
      }
      final next = await _nextHomePage(cursor, genre: genre);
      if (next.isEmpty) return const <Book>[];
      cursor.pages.add(next);
    }
    return cursor.pages[page - 1];
  }

  Future<List<Book>> _nextHomePage(
    _HomeCatalogCursor cursor, {required String genre}
  ) async {
    final page = <Book>[];
    final newArrivals = _isNewArrivalsGenre(genre);
    final japanese = _isJapaneseGenre(genre);
    var requests = 0;
    // Network is bounded to avoid hammering NDL or blocking the home screen
    // indefinitely. Already-retrieved eligible books are never discarded.
    // Edition-level home lookup already batches many works per request.
    // Cap uncached fetches to two windows rather than scanning four
    // external pages on initial view. Existing injected NDL tests remain
    // unchanged; new-arrivals continue to use their original four windows.
    final maxRawWindowsPerPage =
        homeFetcher == null && !newArrivals ? 2 : 4;
    const legacyCandidateWindow = 27;

    while (page.length < 9) {
      if (cursor.ready.isNotEmpty) {
        page.add(cursor.ready.removeFirst());
        continue;
      }
      if (cursor.sourceIndex >= cursor.sources.length ||
          requests >= maxRawWindowsPerPage) {
        break;
      }
      final source = cursor.sources[cursor.sourceIndex];
      if (source.offset > 500) {
        cursor.sourceIndex++;
        continue;
      }
      final count = min(legacyCandidateWindow, 501 - source.offset);
      final response = await _fetchHomeWindow(
        source, count, genre: genre,
      );
      requests++;
      if (response.temporarilyUnavailable) {
        // A 502/503/504 must not advance the raw offset or be interpreted
        // as the end of the catalogue. Try the alternative provider once;
        // if both fail, the UI offers a manual retry rather than looping.
        if (cursor.sourceIndex + 1 < cursor.sources.length) {
          cursor.sourceIndex++;
          continue;
        }
        break;
      }
      source.offset += response.rawCount;

      final candidates = <Book>[];
      for (final book in response.books) {
        // Keep home language sections strict and independent. Do not filter
        // the shared 新着 or ordinary search by language.
        if (japanese && !NdlApi.isJapaneseLanguage(book)) continue;
        if (!newArrivals && !japanese &&
            !NdlApi.isEnglishLanguage(book)) continue;
        if (cursor.seenIsbns.add(book.id)) candidates.add(book);
      }
      final enriched = await OpenBdApi.enrich(candidates);
      final safe = _filterForViewer(enriched);
      if (newArrivals) {
        // NDL OpenSearch is not globally sorted by publication date.
        // Sort each retrieved window, preserving undisplayed candidates.
        safe.sort((a, b) => b.pubDate.compareTo(a.pubDate));
      }
      cursor.ready.addAll(safe);

      if (!response.hasMore || response.rawCount == 0 ||
          source.offset > 500) {
        cursor.sourceIndex++;
      } else if (safe.isEmpty) {
        source.emptyWindows++;
        // A first window containing only draft, ISBN-less or restricted
        // records is not useful for the home section. Switch providers now
        // instead of issuing an expensive unqualified idx=28 request.
        if (source.emptyWindows >= 1) cursor.sourceIndex++;
      } else {
        source.emptyWindows = 0;
      }
    }
    return page;
  }

  List<Book> _randomRankedSelection(List<Book> ranked, {
    required int count,
  }) {
    if (ranked.length <= count) return List<Book>.from(ranked);
    final indexes = List<int>.generate(ranked.length, (index) => index)
      ..shuffle(_homeRandom);
    indexes
      ..removeRange(count, indexes.length)
      ..sort();
    return indexes.map((index) => ranked[index]).toList(growable: false);
  }

  Future<List<Book>> fetchAllBooks() async {
    try {
      if (_stagingRakuten) {
        final books = stagingRakutenGenreFetcher != null
            ? await stagingRakutenGenreFetcher!('', 1, 20)
            : await RakutenApi.searchBySelectedGenre(
                selectedGenre: '', page: 1, count: 20,
              );
        return _filterForViewer(await _enrichRakutenBooks(books));
      }
      final books = await NdlApi.search(
        any: '本', provider: NdlApi.national, count: 20,
      );
      return _filterForViewer(await OpenBdApi.enrich(books));
    } catch (_) {
      return const <Book>[];
    }
  }

  void _resetSearch(String query) {
    _activeQuery = query;
    _nextSearchPage = 1;
    _searchSeenIds = <String>{};
    final fields = searchFieldPriority(query);
    final variants = _keywordVariants(query);
    _cursors = fields.map((field) =>
        _NdlFieldCursor(field, variants)).toList(growable: false);
  }

  Future<NdlSearchBatch> _fetchField(
    _NdlFieldCursor cursor, int start, int count,
  ) {
    if (fieldFetcher != null) {
      return fieldFetcher!(cursor.field, cursor.variant,
          cursor.provider, start, count);
    }
    return NdlApi.searchPage(
      title: cursor.field == BookSearchField.title ? cursor.variant : null,
      creator: cursor.field == BookSearchField.author ? cursor.variant : null,
      publisher: cursor.field == BookSearchField.publisher ? cursor.variant : null,
      provider: cursor.provider,
      start: start,
      count: count,
    );
  }

  /// Pull results from a source cursor without losing the unused half of a
  /// source page. Only upstream rawCount advances the NDL offset; ISBN-less
  /// records still occupy upstream slots.
  Future<List<Book>> _takeFromCursor(
    _NdlFieldCursor cursor, int wanted, Set<String> seenIds,
  ) async {
    final collected = <Book>[];
    var upstreamRequests = 0;
    while (collected.length < wanted) {
      if (cursor.buffer.isNotEmpty) {
        final book = cursor.buffer.removeAt(0);
        if (seenIds.add(book.id)) collected.add(book);
        continue;
      }
      if (cursor.finished || upstreamRequests >= 2) break;
      if (cursor.offset > 480) {
        cursor.nextVariantOrProvider();
        continue;
      }
      final requestCount = min(20, 501 - cursor.offset);
      if (requestCount < 1) {
        cursor.nextVariantOrProvider();
        continue;
      }
      final batch = await _fetchField(
        cursor, cursor.offset, requestCount,
      );
      upstreamRequests++;
      // Do not consume an upstream cursor on a 429, 502, 503 or timeout.
      // Otherwise retries silently skip the relevant search results.
      if (batch.temporarilyUnavailable) {
        throw const _CatalogTemporarilyUnavailable();
      }
      cursor.offset += batch.rawCount;
      cursor.buffer.addAll(batch.books);
      if (!batch.hasMore || batch.rawCount == 0) {
        cursor.nextVariantOrProvider();
      }
    }
    return collected;
  }

  /// Stable cursor-based pagination with existing title/author/publisher
  /// priority and 4/3/3 allocation for a 10-book result page. This avoids
  /// discarding unused upstream records when fewer slots are requested.
  Future<BookSearchBatch> searchBooksPage(
    String query, {int page = 1, int count = 10}
  ) async {
    final clean = _foldFullWidthAscii(query.trim());
    if (clean.isEmpty) {
      return BookSearchBatch(books: await fetchAllBooks(), hasMore: false);
    }
    if (!allowAdultContent &&
        ContentSafetyService.isAdultSearchQuery(clean)) {
      return const BookSearchBatch(books: [], hasMore: false);
    }
    // A new first-page search is allowed to try Rakuten again. Subsequent
    // NDL pages must not switch providers halfway through the result list.
    if (page == 1) _ndlFallbackQuery = null;
    if (_stagingRakuten && _ndlFallbackQuery != clean) {
      if (stagingRakutenKeywordFetcher != null) {
        // Preserve injected test semantics independently of production cursor.
        try {
          final incoming = await stagingRakutenKeywordFetcher!(clean, page, count);
          final results = rankSearchResults(
            _filterForViewer(await _enrichRakutenBooks(incoming)), clean,
          ).take(count).toList(growable: false);
          return BookSearchBatch(
            books: results, hasMore: incoming.length >= count && results.isNotEmpty,
          );
        } catch (_) {
          return const BookSearchBatch(
            books: [], hasMore: true, temporarilyUnavailable: true,
          );
        }
      }

      if (page == 1 || clean != _rakutenKeywordQuery ||
          _rakutenKeywordCursor == null ||
          page != _rakutenKeywordCursor!.nextPage) {
        _rakutenKeywordCursor = _RakutenKeywordCursor();
        _rakutenKeywordQuery = clean;
      }
      final cursor = _rakutenKeywordCursor!;
      var failed = false;
      try {
        // Empty/filtered/duplicate-heavy windows may require more than one
        // upstream page. Cap each click to two network windows.
        var windows = 0;
        while (cursor.ready.length < count &&
            cursor.hasMoreUpstream && windows < 2) {
          windows++;
          final fields = searchFieldPriority(clean)
              .map((field) => field.apiName).toList();
          // Match the openBD batch size: one upstream window can supply
          // multiple ten-card UI pages without a separate Rakuten request.
          final fetchCount = max(count, OpenBdApi.batchSize).clamp(1, 30).toInt();
          final batch = rakutenKeywordPageFetcher != null
              ? await rakutenKeywordPageFetcher!(
                  clean, cursor.upstreamPage, fetchCount, fields,
                )
              : await RakutenApi.searchByKeywordPage(
                  keyword: clean,
                  page: cursor.upstreamPage,
                  count: fetchCount,
                  searchFields: fields,
                );
          if (!identical(cursor, _rakutenKeywordCursor)) {
            return const BookSearchBatch(books: [], hasMore: false);
          }
          // Only advance once every field for this upstream page completed.
          // A partial failure must be retried at the SAME upstream page:
          // otherwise a strong title/author result can be skipped forever.
          if (!batch.temporarilyUnavailable) {
            cursor.upstreamPage++;
          } else {
            failed = true;
          }
          cursor.hasMoreUpstream = batch.hasMore;
          final enriched = _filterForViewer(
            await _enrichRakutenBooks(batch.books),
          );
          final ordered = rankSearchResults(enriched, clean);
          for (final book in ordered) {
            if (cursor.seen.add(book.id)) cursor.ready.add(book);
          }
          if (batch.temporarilyUnavailable) break;
        }
      } catch (_) {
        failed = true;
      }
      if (!identical(cursor, _rakutenKeywordCursor)) {
        return const BookSearchBatch(books: [], hasMore: false);
      }
      if (cursor.ready.isNotEmpty) {
        final shown = <Book>[];
        while (shown.length < count && cursor.ready.isNotEmpty) {
          shown.add(cursor.ready.removeFirst());
        }
        cursor.nextPage = page + 1;
        return BookSearchBatch(
          books: shown,
          hasMore: cursor.ready.isNotEmpty || cursor.hasMoreUpstream,
          temporarilyUnavailable: false,
        );
      }
      if (failed) {
        // Do not report an API outage as zero matching books. Reuse the
        // independent NDL catalog below for the initial lookup.
        if (page > 1) {
          return const BookSearchBatch(
            books: [], hasMore: true, temporarilyUnavailable: true,
          );
        }
        _ndlFallbackQuery = clean;
      } else if (!cursor.hasMoreUpstream) {
        // Only the first page may choose NDL. Never mix Rakuten page 1
        // with NDL page 2 if Rakuten's last window was exhausted.
        if (page > 1) {
          return const BookSearchBatch(books: [], hasMore: false);
        }
        _ndlFallbackQuery = clean;
      } else if (page == 1) {
        // Bounded Rakuten windows may all be filtered or contain duplicates
        // even though the provider reports more raw results. Do not show an
        // empty initial screen: try the independent NDL catalog and keep the
        // choice stable on subsequent pages.
        _ndlFallbackQuery = clean;
      } else {
        // A later Rakuten page can be empty without ending the source.
        // Continue this cursor rather than mixing catalogs mid-session.
        cursor.nextPage = page + 1;
        return const BookSearchBatch(books: [], hasMore: true);
      }
    }
    if (page == 1 || clean != _activeQuery || page != _nextSearchPage) {
      _resetSearch(clean);
    }
    final firstQuota = (count * 0.4).round();
    final secondQuota = (count * 0.3).round();
    final quotas = <int>[
      firstQuota,
      secondQuota,
      count - firstQuota - secondQuota,
    ];
    final candidates = <Book>[];
    final cursors = _cursors;
    final seenIds = _searchSeenIds;
    try {
      for (var i = 0; i < cursors.length; i++) {
        candidates.addAll(await _takeFromCursor(cursors[i], quotas[i], seenIds));
      }
      // If one field is exhausted, fill its spare slots from the others.
      var attemptsWithoutProgress = 0;
      while (candidates.length < count && attemptsWithoutProgress < 1) {
        var madeProgress = false;
        for (final cursor in cursors) {
          if (candidates.length >= count) break;
          final next = await _takeFromCursor(cursor, 1, seenIds);
          if (next.isNotEmpty) {
            candidates.addAll(next);
            madeProgress = true;
          }
        }
        if (madeProgress) {
          attemptsWithoutProgress = 0;
        } else {
          attemptsWithoutProgress++;
        }
      }
      // An earlier asynchronous search must not modify the new query cursor.
      if (!identical(cursors, _cursors)) {
        return const BookSearchBatch(books: [], hasMore: false);
      }
      _nextSearchPage = page + 1;
      final enriched = await OpenBdApi.enrich(candidates);
      final filtered = _filterForViewer(enriched);
      final result = rankSearchResults(filtered, clean)
          .take(count).toList(growable: false);
      // An upstream window can contain many ISBN-less catalog records.
      // Empty displayable books does not mean the provider has no more pages.
      final more = cursors.any(
        (cursor) => cursor.buffer.isNotEmpty || !cursor.finished,
      );
      return BookSearchBatch(books: result, hasMore: more);
    } on _CatalogTemporarilyUnavailable {
      return const BookSearchBatch(
        books: [], hasMore: true, temporarilyUnavailable: true,
      );
    } catch (_) {
      return const BookSearchBatch(
        books: [], hasMore: true, temporarilyUnavailable: true,
      );
    }
  }

  /// Compatibility entrypoint for admin lookup and existing search screens.
  Future<List<Book>> searchBooks(
    String query, {int page = 1, int count = 20}
  ) async => (await searchBooksPage(query, page: page, count: count)).books;

  static List<String> _keywordVariants(String query) {
    final original = query.trim();
    final compact = original.replaceAll(RegExp(r'[\s\u3000・･]+'), '');
    final variants = <String>{original, compact};
    final segments = original.split(RegExp(r'[\s\u3000・･]+'))
        .where((part) => part.length >= 2).toList();
    if (RegExp(r'[・･]').hasMatch(original) && segments.length > 1) {
      variants.add(segments.first);
    } else if (compact.length > 6 &&
        RegExp(r'[ぁ-んァ-ヶ一-龥]').hasMatch(compact)) {
      variants.add(compact.substring(0, 6));
    }
    return variants.where((x) => x.isNotEmpty).toList(growable: false);
  }

}

class _RankedBook {
  const _RankedBook({
    required this.book,
    required this.priorityIndex,
    required this.quality,
    this.isExact = false,
  });

  final Book book;
  final int priorityIndex;
  final int quality;
  final bool isExact;
}

class _NdlFieldCursor {
  _NdlFieldCursor(this.field, this.variants);
  final BookSearchField field;
  final List<String> variants;
  final List<Book> buffer = <Book>[];
  int offset = 1;
  int providerIndex = 0;
  int variantIndex = 0;
  bool finished = false;

  String get provider =>
      providerIndex == 0 ? NdlApi.national : NdlApi.inProcess;
  String get variant => variants[variantIndex];

  void nextVariantOrProvider() {
    if (variantIndex + 1 < variants.length) {
      variantIndex++;
    } else if (providerIndex == 0) {
      providerIndex = 1;
      variantIndex = 0;
    } else {
      finished = true;
    }
    offset = 1;
  }
}


class _RakutenStagingCursor {
  final Queue<Book> ready = Queue<Book>();
  final List<List<Book>> pages = [];
  final Set<String> seenIds = <String>{};
  int upstreamPage = 1;
  bool finished = false;
}

/// Retains candidates not displayed in the current ten-book result page.
/// The upstream window is independent of the 4/3/3 UI allocation.
class _RakutenKeywordCursor {
  final Queue<Book> ready = Queue<Book>();
  final Set<String> seen = <String>{};
  int upstreamPage = 1;
  bool hasMoreUpstream = true;
  int nextPage = 1;
}

class _HomeCatalogSource {
  _HomeCatalogSource({
    required this.provider, this.any, this.title, this.from,
  });
  final String provider;
  final String? any;
  final String? title;
  final String? from;
  int offset = 1;
  int emptyWindows = 0;
}

class _HomeCatalogCursor {
  _HomeCatalogCursor(this.sources);
  final List<_HomeCatalogSource> sources;
  final Queue<Book> ready = Queue<Book>();
  final Set<String> seenIsbns = <String>{};
  final List<List<Book>> pages = [];
  int sourceIndex = 0;
}
