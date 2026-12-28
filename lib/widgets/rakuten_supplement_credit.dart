import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../api/rakuten_api.dart';
import '../models/book.dart';

/// Exact product attribution, including caption/rating-only results.
class RakutenSupplementCredit extends StatelessWidget {
  const RakutenSupplementCredit({
    super.key, required this.book, this.label = '楽天ブックス', this.fontSize = 11,
  });

  final Book book;
  final String label;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final product = RakutenApi.searchCoverProductUri(book.rakutenSupplementUrl);
    if (product == null) return const SizedBox.shrink();
    return Semantics(
      link: true,
      child: InkWell(
        onTap: () async {
          try {
            await launchUrl(product, webOnlyWindowName: '_blank');
          } catch (_) {}
        },
        child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: fontSize, decoration: TextDecoration.underline)),
      ),
    );
  }
}
