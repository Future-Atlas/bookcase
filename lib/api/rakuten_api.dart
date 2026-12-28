import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../models/book.dart';
import '../utils/dev_logger.dart';

// Kept for local troubleshooting. `debugLog` is silent outside debug builds.
void debugPrint(String? message, {int? wrapWidth}) {
  debugLog(message, wrapWidth: wrapWidth);
}

/// Raw candidate window for a keyword search. There may be more results
/// even when the merged, deduplicated count is below the display page size.
class RakutenKeywordSearchBatch {
  const RakutenKeywordSearchBatch({
    required this.books,
    required this.hasMore,
    this.temporarilyUnavailable = false,
  });

  final List<Book> books;
  final bool hasMore;

  /// Some fields failed. Keep successful candidates and retry this upstream
  /// window later instead of treating incomplete results as exhaustive.
  final bool temporarilyUnavailable;
}

class RakutenApi {
  static const String _proxyBaseUrl = String.fromEnvironment(
    'RAKUTEN_PROXY_BASE_URL',
  );
  // API catalog snapshots are transient and must not remain cached indefinitely.
  static const _bookCacheTtl = Duration(minutes: 15);
  static final Map<String, ({Book book, DateTime expiresAt})> _bookByIdCache =
      <String, ({Book book, DateTime expiresAt})>{};

  static bool _canRequestRakuten() {
    return kIsWeb || _proxyBaseUrl.trim().isNotEmpty;
  }

  static Uri _buildProxyUri(
    String endpoint,
    Map<String, String> queryParameters,
  ) {
    final params = <String, String>{'endpoint': endpoint, ...queryParameters};
    final trimmedBase = _proxyBaseUrl.trim();
    if (trimmedBase.isEmpty) {
      return Uri(path: '/api/rakuten', queryParameters: params);
    }

    final normalized = trimmedBase.endsWith('/')
        ? trimmedBase.substring(0, trimmedBase.length - 1)
        : trimmedBase;
    return Uri.parse(
      '$normalized/api/rakuten',
    ).replace(queryParameters: params);
  }

  static Future<http.Response?> _requestRakuten(
    String endpoint,
    Map<String, String> queryParameters,
  ) {
    return _getWithQuotaCooldown(_buildProxyUri(endpoint, queryParameters));
  }

  static List<String> buildSearchKeywordVariants(String keyword) {
    final original = keyword.trim();
    if (original.isEmpty) return const [];

    final separators = RegExp(r'[\s\u3000・･]+');
    final compact = original.replaceAll(separators, '');
    final variants = <String>{original, compact};

    // Rakuten's field-specific search does not always treat a middle dot as
    // optional, so search the first meaningful segment as a fallback.
    final hasMiddleDot = RegExp(r'[・･]').hasMatch(original);
    final segments = original
        .split(separators)
        .where((value) => value.length >= 2)
        .toList();
    if (hasMiddleDot && segments.length > 1) {
      variants.add(segments.first);
    } else if (compact.length > 6 && RegExp(r'[ぁ-んァ-ヶ一-龥]').hasMatch(compact)) {
      variants.add(compact.substring(0, 6));
    }

    return variants.where((value) => value.isNotEmpty).toList();
  }

  /// Additional spellings for a kana-only title or author query.
  /// Keep the original first, including whitespace, middle dots and long
  /// vowel marks. Never turn mixed kanji/kana text such as 蜘蛛の糸 into 蜘蛛ノ糸.
  /// This is generic script conversion, not a work-specific alias dictionary.
  static List<String> buildKanaSearchKeywordVariants(String keyword) {
    final original = keyword.trim();
    if (original.isEmpty) return const [];
    final variants = <String>{original};
    final hiraganaOnly = RegExp(r'^[ぁ-ゖゝゞー・･\s\u3000]+$').hasMatch(original);
    final katakanaOnly = RegExp(r'^[ァ-ヶヽヾー・･\s\u3000]+$').hasMatch(original);
    if (hiraganaOnly || katakanaOnly) {
      variants.add(String.fromCharCodes(original.runes.map((codePoint) {
        if (hiraganaOnly &&
            ((codePoint >= 0x3041 && codePoint <= 0x3096) ||
                codePoint == 0x309D || codePoint == 0x309E)) {
          return codePoint + 0x60;
        }
        if (katakanaOnly &&
            ((codePoint >= 0x30A1 && codePoint <= 0x30F6) ||
                codePoint == 0x30FD || codePoint == 0x30FE)) {
          return codePoint - 0x60;
        }
        return codePoint;
      })));
    }
    return variants.toList(growable: false);
  }

  /// The total-search endpoint already searches title, author and publisher.
  /// Only add a generic hiragana-to-katakana spelling for all-hiragana input;
  /// mixed Japanese such as `蜘蛛の` must not be changed to the unnatural
  /// `蜘蛛ノ`. Product names are deliberately not hard-coded here.
  static List<String> buildBroadSearchKeywordVariants(String keyword) {
    final original = keyword.trim();
    if (original.isEmpty) return const [];
    final variants = <String>{original};
    if (RegExp(r'^[ぁ-んゝゞー\s\u3000]+$').hasMatch(original)) {
      final katakana = String.fromCharCodes(
        original.runes.map((codePoint) {
          if (codePoint >= 0x3041 && codePoint <= 0x3096) {
            return codePoint + 0x60;
          }
          return codePoint;
        }),
      );
      variants.add(katakana);
    }
    return variants.toList(growable: false);
  }

  // Compare the actual metadata rather than treating any broad hit as useful.
  // In particular, a book mentioning an author in its title is not a good
  // substitute for books by that author.
  static String _matchKey(String value) {
    final folded = String.fromCharCodes(value.runes.map((code) {
      if (code >= 0xFF01 && code <= 0xFF5E) return code - 0xFEE0;
      if (code >= 0x30A1 && code <= 0x30F6) return code - 0x60;
      return code;
    }));
    return folded.toLowerCase().replaceAll(RegExp(r'[\s\u3000・･‐‑–—―_-]+'), '');
  }

  static bool _hasUsefulMatch(
    Iterable<Book> books, String keyword, List<String>? searchFields,
  ) {
    final query = _matchKey(keyword);
    if (query.isEmpty) return false;
    final fields = (searchFields ?? const <String>[])
        .where((field) => const {'title', 'author', 'publisherName'}.contains(field))
        .toList(growable: false);
    final preferred = fields.isEmpty ? null : fields.first;
    for (final book in books) {
      final values = <String, String>{
        'title': _matchKey(book.title),
        'author': _matchKey(book.author),
        'publisherName': _matchKey(book.publisher),
      };
      if (values.values.any((value) => value == query)) return true;
      if (preferred == null) {
        if (values.values.any((value) => value.contains(query))) return true;
      } else if (values[preferred]!.contains(query)) {
        return true;
      }
    }
    return false;
  }

  // A 429 is a *shared application-ID quota* event, not an invitation to
  // retry independently from every browser tab. Return fallback data promptly
  // and temporarily suppress further requests from this client instance.
  static DateTime? _quotaCooldownUntil;

  static Future<http.Response?> _getWithQuotaCooldown(Uri uri) async {
    final now = DateTime.now().toUtc();
    if (_quotaCooldownUntil?.isAfter(now) ?? false) return null;
    try {
      final response = await http.get(uri);
      if (response.statusCode == 429 ||
          response.statusCode == 502 ||
          response.statusCode == 503 ||
          response.statusCode == 504) {
        final raw = int.tryParse(response.headers['retry-after'] ?? '');
        final seconds = (raw ?? (response.statusCode == 429 ? 30 : 5))
            .clamp(1, 120)
            .toInt();
        _quotaCooldownUntil = DateTime.now().toUtc().add(
          Duration(seconds: seconds),
        );
        debugPrint('Rakuten temporarily unavailable; using book fallbacks.');
      }
      return response;
    } catch (_) {
      _quotaCooldownUntil = DateTime.now().toUtc().add(
        const Duration(seconds: 5),
      );
      rethrow;
    }
  }

  /// Canonical ISBN for exact jacket matching, including ISBN-10 conversion.
  static String? searchCoverIsbn(String value) {
    final digits = value.replaceAll(RegExp(r'[\s-]'), '').toUpperCase();
    if (RegExp(r'^\d{9}[\dX]$').hasMatch(digits)) {
      var check = 0;
      for (var i = 0; i < 10; i++) {
        check += (digits[i] == 'X' ? 10 : int.parse(digits[i])) * (10 - i);
      }
      if (check % 11 != 0) return null;
      final body = '978' + digits.substring(0, 9);
      var sum = 0;
      for (var i = 0; i < body.length; i++) {
        sum += int.parse(body[i]) * (i.isEven ? 1 : 3);
      }
      return body + ((10 - sum % 10) % 10).toString();
    }
    if (!RegExp(r'^97[89]\d{10}$').hasMatch(digits)) return null;
    var sum = 0;
    for (var i = 0; i < digits.length; i++) {
      sum += int.parse(digits[i]) * (i.isEven ? 1 : 3);
    }
    return sum % 10 == 0 ? digits : null;
  }

  static Uri? searchCoverProductUri(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null || uri.scheme != 'https' ||
        uri.host != 'books.rakuten.co.jp' || uri.userInfo.isNotEmpty ||
        uri.hasPort || !RegExp(r'^/rb/\d+/?$').hasMatch(uri.path)) {
      return null;
    }
    return uri;
  }

  /// Copy only the exact edition's jacket and corresponding product link.
  static Book? attachSearchCover(Book ndl, Book rakuten) {
    final isbn = searchCoverIsbn(ndl.isbn);
    final cover = Uri.tryParse(rakuten.coverUrl);
    final product = searchCoverProductUri(rakuten.coverAttributionUrl);
    if (isbn == null || isbn != searchCoverIsbn(rakuten.isbn) ||
        rakuten.coverSource != 'rakuten' || cover == null ||
        cover.scheme != 'https' || cover.userInfo.isNotEmpty || cover.hasPort ||
        !const {'thumbnail.image.rakuten.co.jp', 'image.rakuten.co.jp'}
            .contains(cover.host) || product == null) {
      return null;
    }
    return ndl.copyWith(
      coverUrl: rakuten.coverUrl,
      coverSource: 'rakuten',
      coverAttributionUrl: product.toString(),
    );
  }

  /// Supplement only the exact ISBN with optional Rakuten information.
  /// Neither a missing jacket nor an absent rating invalidates a description.
  static Book? attachSearchSupplement(Book ndl, Book rakuten) {
    final isbn = searchCoverIsbn(ndl.isbn);
    final product = searchCoverProductUri(rakuten.coverAttributionUrl);
    if (isbn == null || isbn != searchCoverIsbn(rakuten.isbn) ||
        rakuten.catalogSource != 'rakuten' || product == null) return null;
    final withCover = attachSearchCover(ndl, rakuten);
    final description = rakuten.description.trim();
    if (withCover == null && description.isEmpty && !rakuten.hasReviewRating) {
      return null;
    }
    return (withCover ?? ndl).copyWith(
      rakutenSupplementUrl: product.toString(),
      description: description.isNotEmpty ? rakuten.description : ndl.description,
      descriptionFromRakuten: description.isNotEmpty || ndl.descriptionFromRakuten,
      ratingAvg: rakuten.hasReviewRating ? rakuten.ratingAvg : 0.0,
      reviewCount: rakuten.hasReviewRating ? rakuten.reviewCount : 0,
    );
  }

  // These historical cover-cache entry points now hold the same ISBN response
  // including caption and review aggregates. No second provider request.
  static final _searchCovers = <String, ({Book book, DateTime expiresAt})>{};
  static final _searchCoverInFlight = <String, Future<Book?>>{};

  /// Read only fresh, verified Rakuten supplemental data. The original
  /// bibliographic record remains NDL-owned.
  static Book? cachedSearchCoverByIsbn(String value) {
    final isbn = searchCoverIsbn(value);
    if (isbn == null) return null;
    final cached = _searchCovers[isbn];
    if (cached != null && cached.expiresAt.isAfter(DateTime.now().toUtc())) {
      return cached.book;
    }
    _searchCovers.remove(isbn);
    return null;
  }

  /// Reuse supplemental data already returned by Rakuten (e.g. Home cards).
  /// Use the original fetch time; reading a cache never extends its lifetime.
  static void rememberSearchCover(Book book) {
    final isbn = searchCoverIsbn(book.isbn);
    final fetched = book.catalogFetchedAt;
    if (isbn == null || fetched == null || book.catalogSource != 'rakuten' ||
        attachSearchSupplement(book, book) == null) return;
    final expires = fetched.add(const Duration(minutes: 5));
    if (!expires.isAfter(DateTime.now().toUtc())) return;
    final previous = _searchCovers[isbn];
    if (previous != null && previous.expiresAt.isAfter(expires)) return;
    if (_searchCovers.length >= 120 && !_searchCovers.containsKey(isbn)) {
      _searchCovers.remove(_searchCovers.keys.first);
    }
    _searchCovers[isbn] = (book: book, expiresAt: expires);
  }

  static Future<Book?> fetchSearchCoverByIsbn(String value) async {
    final isbn = searchCoverIsbn(value);
    if (isbn == null) return null;
    final cached = cachedSearchCoverByIsbn(isbn);
    if (cached != null) return cached;
    if (!_canRequestRakuten()) return null;
    final pending = _searchCoverInFlight[isbn];
    if (pending != null) return pending;
    final work = _requestSearchCover(isbn);
    _searchCoverInFlight[isbn] = work;
    try {
      final found = await work;
      if (found != null) rememberSearchCover(found);
      return found;
    } finally {
      _searchCoverInFlight.remove(isbn);
    }
  }

  static Future<Book?> _requestSearchCover(String isbn) async {
    // One request per displayed ISBN for jacket, caption and ratings.
    // Missing individual fields are acceptable; no keyword search.
    final endpoint = isbn.startsWith('9784') ? 'book' : 'foreign';
    try {
      final response = await _requestRakuten(endpoint, {
        'isbn': isbn, 'hits': '1', 'outOfStockFlag': '1',
      }).timeout(const Duration(seconds: 15));
      if (response == null || response.statusCode != 200) return null;
      final data = jsonDecode(utf8.decode(response.bodyBytes));
      for (final entry in data['Items'] as List? ?? []) {
        final item = entry['Item'];
        if (item is! Map<String, dynamic>) continue;
        if (searchCoverIsbn(item['isbn']?.toString() ?? '') != isbn) continue;
        final product = searchCoverProductUri(item['itemUrl']?.toString() ?? '');
        if (product == null) continue;
        final book = _bookFromRakutenData(item, fallbackId: isbn, genre: '')
            .copyWith(coverAttributionUrl: product.toString());
        if (attachSearchSupplement(book, book) != null) return book;
      }
    } catch (_) {
      // Supplement failure is not a search failure.
    }
    return null;
  }

  static Future<Book?> fetchBookById(String bookId) async {
    if (bookId.trim().isEmpty || !_canRequestRakuten()) {
      return null;
    }

    final trimmed = bookId.trim();
    final cacheKey = trimmed.replaceAll('-', '');
    final cached = _bookByIdCache[cacheKey];
    if (cached != null) {
      if (cached.expiresAt.isAfter(DateTime.now().toUtc())) {
        return cached.book;
      }
      _bookByIdCache.remove(cacheKey);
    }

    final isbnLike = RegExp(r'^[0-9Xx-]{10,17}$').hasMatch(trimmed);
    final queryParameters = <String, String>{'hits': '1'};
    if (isbnLike) {
      queryParameters['isbn'] = trimmed.replaceAll('-', '');
    } else {
      queryParameters['keyword'] = trimmed;
    }

    try {
      final response = await _requestRakuten('book', queryParameters);
      if (response == null || response.statusCode != 200) {
        return null;
      }

      final json = jsonDecode(utf8.decode(response.bodyBytes));
      final items = json['Items'] as List<dynamic>? ?? [];
      if (items.isEmpty) return null;

      final item = items.first;
      final bookData = item['Item'];
      if (bookData is! Map<String, dynamic>) return null;

      final result = _bookFromRakutenData(
        bookData,
        fallbackId: trimmed,
        genre: '',
      );
      _bookByIdCache[cacheKey] = (
        book: result,
        expiresAt: DateTime.now().toUtc().add(_bookCacheTtl),
      );
      return result;
    } catch (e) {
      debugPrint('Rakuten book lookup failed: $e');
      return null;
    }
  }

  static Future<List<Book>> searchBySelectedGenre({
    required String selectedGenre,
    int page = 1,
    int count = 10,
    bool keywordSearch = false,
    bool foreignKeywordSearch = false,
    String? sort,
    String? searchField,
    bool throwOnSearchFailure = false,
  }) async {
    if (!_canRequestRakuten()) {
      debugPrint('Rakuten proxy is not configured.');
      if (throwOnSearchFailure) {
        throw StateError('Rakuten proxy is not configured');
      }
      return [];
    }

    final effectiveCount = count.clamp(1, 30);
    var endpoint = 'book';
    final queryParameters = <String, String>{
      'page': '$page',
      'hits': '$effectiveCount',
    };

    if (keywordSearch) {
      const allowedFields = {'title', 'author', 'publisherName'};
      final field = allowedFields.contains(searchField)
          ? searchField!
          : 'title';
      if (foreignKeywordSearch) endpoint = 'foreign';
      queryParameters['booksGenreId'] = foreignKeywordSearch ? '005' : '001';
      queryParameters[field] = selectedGenre.trim();
      queryParameters['sort'] = sort ?? 'reviewCount';
      queryParameters['outOfStockFlag'] = '1';
    } else if (selectedGenre.contains('English') ||
        selectedGenre.contains('洋書')) {
      endpoint = 'foreign';
      queryParameters['booksGenreId'] = '005';
      queryParameters['sort'] = sort ?? 'reviewCount';
    } else {
      String genreId = '001';
      String keyword = '';

      if (selectedGenre.contains('新着')) {
        genreId = '001';
        sort ??= '-releaseDate';
      } else if (selectedGenre.contains('話題の本') ||
          selectedGenre.contains('おすすめ')) {
        genreId = '001004';
        sort ??= '-releaseDate';
      } else if (selectedGenre.contains('ビジネス') ||
          selectedGenre.contains('経済')) {
        genreId = '001006';
      } else if (selectedGenre.contains('ベストセラー') ||
          selectedGenre.contains('人気作品')) {
        genreId = '001';
        sort ??= 'reviewCount';
      } else {
        keyword = selectedGenre;
      }

      queryParameters['booksGenreId'] = genreId;
      if (keyword.isNotEmpty) {
        queryParameters['keyword'] = keyword;
      }
      if (sort != null && sort.isNotEmpty) {
        queryParameters['sort'] = sort;
      }
    }

    try {
      final response = await _requestRakuten(endpoint, queryParameters);
      // The Rakuten catalog uses 404 for zero matching books. The proxy
      // normalizes these to 200/Items:[], but accept 404 here for older
      // deployments and avoid triggering the shared error cooldown.
      if (response?.statusCode == 404) return [];
      if (response == null || response.statusCode != 200) {
        debugPrint('Rakuten request failed: ${response?.statusCode}');
        if (throwOnSearchFailure) {
          throw StateError('Rakuten catalog request unavailable');
        }
        return [];
      }

      final json = jsonDecode(utf8.decode(response.bodyBytes));
      final items = json['Items'] as List<dynamic>? ?? [];
      final books = <Book>[];
      for (final item in items) {
        final bookData = item['Item'];
        if (bookData is! Map<String, dynamic>) continue;
        books.add(
          _bookFromRakutenData(
            bookData,
            fallbackId: UniqueKey().toString(),
            genre: selectedGenre,
          ),
        );
      }
      return books;
    } catch (e) {
      debugPrint('Rakuten search failed: $e');
      if (throwOnSearchFailure) rethrow;
      return [];
    }
  }

  static Book _bookFromRakutenData(
    Map<String, dynamic> bookData, {
    required String fallbackId,
    required String genre,
  }) {
    final title = bookData['title'] as String? ?? '不明な書籍';
    final author = bookData['author'] as String? ?? '不明な著者';
    final publisher = bookData['publisherName'] as String? ?? '不明な出版社';
    final pubDate = bookData['salesDate'] as String? ?? '';
    final isbn = bookData['isbn'] as String? ?? '';
    final itemUrl = bookData['itemUrl'] as String? ?? '';
    final coverUrl = bookData['largeImageUrl'] as String? ?? '';
    final description = bookData['itemCaption'] as String? ?? '';
    final rawReviewAverage = bookData['reviewAverage'];
    final parsedReviewAverage = rawReviewAverage is num
        ? rawReviewAverage.toDouble()
        : double.tryParse(rawReviewAverage?.toString() ?? '') ?? 0.0;
    final rawReviewCount = bookData['reviewCount'];
    final parsedReviewCount = rawReviewCount is num
        ? rawReviewCount.toInt()
        : int.tryParse(rawReviewCount?.toString() ?? '') ?? 0;
    final rawItemPrice = bookData['itemPrice'];
    final parsedItemPrice = rawItemPrice is num
        ? rawItemPrice.toInt()
        : int.tryParse(rawItemPrice?.toString() ?? '') ?? 0;

    final book = Book(
      id: isbn.isNotEmpty ? isbn : (itemUrl.isNotEmpty ? itemUrl : fallbackId),
      title: title,
      author: author,
      publisher: publisher,
      pubDate: pubDate,
      isbn: isbn,
      coverUrl: coverUrl,
      coverSource: coverUrl.isEmpty ? '' : 'rakuten',
      ratingAvg: parsedReviewAverage,
      reviewCount: parsedReviewCount,
      genre: genre,
      rakutenGenreIds: Book.parseRakutenGenreIds(bookData['booksGenreId']),
      description: description,
      rakutenAffiliateUrl: bookData['affiliateUrl'] as String? ?? '',
      itemPrice: parsedItemPrice,
      catalogSource: 'rakuten',
      catalogFetchedAt: DateTime.now().toUtc(),
    );
    // No extra requests: the existing response already includes the exact
    // product URL. Do not change the home card's metadata or cover policy.
    final product = searchCoverProductUri(itemUrl);
    if (product != null) {
      rememberSearchCover(book.copyWith(coverAttributionUrl: product.toString()));
    }
    return book;
  }

  /// Resolve saved books by exact ISBN, never by an approximate title match.
  static Future<String?> fetchAffiliateUrlForBook(Book book) async {
    if (!_canRequestRakuten()) return null;
    final isbn = (book.isbn.isNotEmpty ? book.isbn : book.id)
        .replaceAll(RegExp(r'[\s-]'), '')
        .toUpperCase();
    if (!RegExp(r'^(\d{13}|\d{9}[\dX])$').hasMatch(isbn)) return null;
    try {
      for (final endpoint in ['book', 'foreign']) {
        final response = await _requestRakuten(endpoint, {
          'isbn': isbn,
          'hits': '1',
        }).timeout(const Duration(seconds: 15));
        if (response == null || response.statusCode != 200) return null;
        final data = jsonDecode(utf8.decode(response.bodyBytes));
        for (final entry in data['Items'] as List? ?? []) {
          final item = entry['Item'];
          if (item is! Map<String, dynamic>) continue;
          final resultIsbn = (item['isbn']?.toString() ?? '')
              .replaceAll(RegExp(r'[\s-]'), '')
              .toUpperCase();
          if (resultIsbn != isbn) continue;
          // An exact match without affiliateUrl also means the ID is unset.
          return item['affiliateUrl'] as String?;
        }
      }
    } catch (_) {
      // Purchase links are optional; reading and posting remain available.
    }
    return null;
  }

  /// Search at most five distinct field/keyword combinations. First respect
  /// the 4/3/3 title/author/publisher field budget (priority order is supplied
  /// by BookRepository); query alternate spellings only when still short.
  ///
  /// A no-match field or one failing upstream must never erase books obtained
  /// from other fields. If all attempts fail, rethrow so NDL can take over.
  /// Compatibility API; the page-aware repository uses searchByKeywordPage.
  static Future<List<Book>> searchByKeyword({
    required String keyword,
    int page = 1,
    int count = 10,
    List<String>? searchFields,
    Future<List<Book>> Function(
      String field,
      String variant,
      int page,
      int count,
    )?
    fieldSearch,
    Future<RakutenKeywordSearchBatch> Function(
      String term,
      int page,
      int count,
    )?
    totalSearch,
  }) async => (await searchByKeywordPage(
    keyword: keyword,
    page: page,
    count: count,
    searchFields: searchFields,
    fieldSearch: fieldSearch,
    totalSearch: totalSearch,
  )).books;

  /// Fetch full upstream windows for each field, not 4/3/3 individual API
  /// limits. 4/3/3 is the DISPLAY allocation; if publisher returns nothing,
  /// other matching title/author candidates must fill the vacant slots.
  ///
  /// With 10 hits per field, an individual full field window means another
  /// upstream page may exist even when deduplication/filtering yields <10.
  static Future<RakutenKeywordSearchBatch> searchByKeywordPage({
    required String keyword,
    int page = 1,
    int count = 10,
    List<String>? searchFields,
    Future<List<Book>> Function(
      String field,
      String variant,
      int page,
      int count,
    )?
    fieldSearch,
    Future<RakutenKeywordSearchBatch> Function(
      String term,
      int page,
      int count,
    )?
    totalSearch,
    Future<List<Book>> Function(
      String field, String term, int page, int count, bool foreign,
    )? specificFieldSearch,
  }) async {
    // Field-only injection retains the existing isolated field tests.
    // Real traffic starts with BooksTotal, but a weak or empty broad result
    // must not suppress the title/author-specific search.
    final legacyFieldOnly = fieldSearch != null && totalSearch == null;
    final merged = <String, Book>{};
    var succeeded = false;
    var potentiallyMore = false;
    Object? failure;
    if (!legacyFieldOnly) {
      final broadTerms = buildBroadSearchKeywordVariants(keyword);
      if (broadTerms.isEmpty) {
        return const RakutenKeywordSearchBatch(books: [], hasMore: false);
      }
      for (final term in broadTerms) {
        try {
          final batch = totalSearch != null
              ? await totalSearch(term, page, count)
              : await _searchTotalKeywordPage(
                  keyword: term,
                  page: page,
                  count: count,
                );
          succeeded = true;
          potentiallyMore = potentiallyMore || batch.hasMore;
          for (final book in batch.books) {
            merged.putIfAbsent(book.id, () => book);
          }
        } catch (error) {
          failure = error;
          break;
        }
      }
      if (failure != null ||
          _hasUsefulMatch(merged.values, keyword, searchFields)) {
        if (!succeeded && failure != null) throw failure;
        return RakutenKeywordSearchBatch(
          books: merged.values.toList(growable: false),
          hasMore: (potentiallyMore || failure != null) && page < 100,
          temporarilyUnavailable: failure != null,
        );
      }
      // Preserve broad candidates, but supplement weak results with
      // bounded, more precise queries. Do not mistake a nonempty page for a
      // successful title or author match.
    }

    const allowedFields = {'title', 'author', 'publisherName'};
    final fields = (searchFields ?? const <String>[])
        .where(allowedFields.contains)
        .toSet()
        .toList();
    if (fields.isEmpty) {
      fields.addAll(const ['title', 'author', 'publisherName']);
    }
    final variants = buildSearchKeywordVariants(keyword);
    if (variants.isEmpty) {
      return const RakutenKeywordSearchBatch(books: [], hasMore: false);
    }

    var requests = 0;
    final foreignFirst = !legacyFieldOnly &&
        RegExp(r'[a-zA-Z]').hasMatch(keyword) &&
        !RegExp(r'[ぁ-んァ-ヶ一-龥]').hasMatch(keyword);

    Future<bool> queryField(String field, String term, {bool foreign = false}) async {
      if (requests >= 5) return false;
      requests++;
      try {
        final books = specificFieldSearch != null
            ? await specificFieldSearch(field, term, page, count, foreign)
            : fieldSearch != null
            ? await fieldSearch(field, term, page, count)
            : await searchBySelectedGenre(
                selectedGenre: term,
                foreignKeywordSearch: foreign,
                page: page,
                count: count,
                keywordSearch: true,
                searchField: field,
                sort: 'standard',
                throwOnSearchFailure: true,
              );
        succeeded = true;
        // Look at each raw field response before deduplication. A page with
        // 10 author results and 0 publisher results can still continue.
        if (books.length >= count) potentiallyMore = true;
        for (final book in books) {
          merged.putIfAbsent(book.id, () => book);
        }
        return true;
      } catch (e) {
        failure = e;
        return false;
      }
    }

    final attempts = <({String field, bool foreign})>[
      if (foreignFirst)
        for (final field in fields.take(2)) (field: field, foreign: true),
      for (final field in fields) (field: field, foreign: false),
    ];
    // Reserve one slot for a spelling variant when available. The legacy
    // injected path keeps its original five-call ceiling and field order.
    final primaryBudget = !legacyFieldOnly && variants.length > 1 ? 4 : 5;
    for (final attempt in attempts) {
      if (requests >= primaryBudget) break;
      if (!await queryField(
        attempt.field, variants.first, foreign: attempt.foreign,
      )) break;
      if (!legacyFieldOnly && requests >= 2 && merged.length >= count &&
          _hasUsefulMatch(merged.values, keyword, searchFields)) break;
    }

    // Try a compact/alternate spelling if still short or still weak.
    if (failure == null && variants.length > 1 &&
        (merged.length < count ||
            (!legacyFieldOnly &&
                !_hasUsefulMatch(merged.values, keyword, searchFields)))) {
      for (final alternate in variants.skip(1)) {
        if (requests >= 5) break;
        if (legacyFieldOnly && merged.length >= count) break;
        if (!await queryField(fields.first, alternate, foreign: foreignFirst)) break;
        if (!legacyFieldOnly && merged.length >= count &&
            _hasUsefulMatch(merged.values, keyword, searchFields)) break;
      }
    }

    if (!succeeded && failure != null) throw failure!;
    return RakutenKeywordSearchBatch(
      books: merged.values.toList(growable: false),
      hasMore: (potentiallyMore || failure != null) && page < 100,
      temporarilyUnavailable: failure != null,
    );
  }

  /// One upstream request, so the interactive search can publish candidates
  /// before starting another field or page. The provider permits at most 30.
  static Future<RakutenKeywordSearchBatch> searchCatalogWindow({
    required String endpoint,
    required String keyword,
    String? field,
    required int page,
    int count = 30,
  }) async {
    if (endpoint == 'total') {
      return _searchTotalKeywordPage(
        keyword: keyword, page: page, count: count,
      );
    }
    final books = await searchBySelectedGenre(
      selectedGenre: keyword,
      foreignKeywordSearch: endpoint == 'foreign',
      keywordSearch: true,
      searchField: field,
      page: page,
      count: count,
      sort: 'standard',
      throwOnSearchFailure: true,
    );
    return RakutenKeywordSearchBatch(
      books: books, hasMore: page < 100 && books.length >= count,
    );
  }

  static Future<RakutenKeywordSearchBatch> _searchTotalKeywordPage({
    required String keyword,
    required int page,
    required int count,
  }) async {
    final effectiveCount = count.clamp(1, 30);
    final response = await _requestRakuten('total', {
      'keyword': keyword.trim(),
      'booksGenreId': '000',
      'field': '0',
      'outOfStockFlag': '1',
      'sort': 'standard',
      'page': '$page',
      'hits': '$effectiveCount',
    });
    if (response?.statusCode == 404) {
      return const RakutenKeywordSearchBatch(books: [], hasMore: false);
    }
    if (response == null || response.statusCode != 200) {
      throw StateError('Rakuten total search unavailable');
    }
    final data = jsonDecode(utf8.decode(response.bodyBytes));
    final items = data['Items'] as List<dynamic>? ?? const [];
    final books = <Book>[];
    for (final entry in items) {
      if (entry is! Map) continue;
      final raw = entry['Item'];
      if (raw is! Map<String, dynamic>) continue;
      final isbn = (raw['isbn']?.toString() ?? '')
          .replaceAll(RegExp(r'[\s-]'), '')
          .toUpperCase();
      // BooksTotal also covers non-book merchandise. ISBN validation keeps
      // Sharemarium's search results limited to actual books.
      if (!RegExp(r'^(?:\d{13}|\d{9}[\dX])$').hasMatch(isbn)) continue;
      books.add(_bookFromRakutenData(raw, fallbackId: isbn, genre: ''));
    }
    final pageCount = data['pageCount'] is num
        ? (data['pageCount'] as num).toInt()
        : int.tryParse(data['pageCount']?.toString() ?? '');
    final hasMore = pageCount != null
        ? page < pageCount
        : items.length >= effectiveCount;
    return RakutenKeywordSearchBatch(books: books, hasMore: hasMore);
  }
}
