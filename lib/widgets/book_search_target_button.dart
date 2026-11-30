import 'package:flutter/material.dart';
import '../repositories/book_repository.dart';

/// Three explicit, immediately visible choices shared by the interactive
/// catalogue search screens. The legacy all-fields target is not exposed.
class BookSearchTargetButton extends StatelessWidget {
  const BookSearchTargetButton({
    super.key,
    required this.target,
    required this.onChanged,
  });

  final BookSearchTarget target;
  final ValueChanged<BookSearchTarget> onChanged;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    const options = [
      BookSearchTarget.title,
      BookSearchTarget.author,
      BookSearchTarget.publisher,
    ];
    final selected = options.contains(target) ? target : BookSearchTarget.title;
    return Semantics(
      label: '検索対象',
      container: true,
      child: SizedBox(
        key: const ValueKey('book-search-target-button'),
        width: 240,
        child: Material(
          color: colors.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.all(3),
            child: Row(
              children: [
                for (final option in options)
                  Expanded(
                    child: Semantics(
                      selected: selected == option,
                      button: true,
                      child: Material(
                        color: selected == option
                            ? colors.primary
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(9),
                        child: InkWell(
                          key: ValueKey('book-search-target-${option.name}'),
                          borderRadius: BorderRadius.circular(9),
                          onTap: () => onChanged(option),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(minHeight: 44),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4, vertical: 8,
                              ),
                              child: Center(
                                child: Text(
                                  option.label,
                                  textAlign: TextAlign.center,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: selected == option
                                        ? FontWeight.w700
                                        : FontWeight.w500,
                                    color: selected == option
                                        ? colors.onPrimary
                                        : colors.onSurfaceVariant,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
