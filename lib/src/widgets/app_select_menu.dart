import 'package:flutter/material.dart';

/// A labeled choice field backed by the same menu surface as app actions.
class AppSelectMenu<T extends Object> extends StatelessWidget {
  const AppSelectMenu({
    super.key,
    required this.label,
    required this.value,
    required this.options,
    required this.onChanged,
    this.leading,
  });

  final String label;
  final T value;
  final Map<T, String> options;
  final ValueChanged<T>? onChanged;
  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      button: true,
      enabled: onChanged != null,
      child: PopupMenuButton<T>(
        tooltip: label,
        enabled: onChanged != null,
        initialValue: value,
        position: PopupMenuPosition.under,
        clipBehavior: Clip.antiAlias,
        borderRadius: BorderRadius.circular(14),
        onSelected: onChanged,
        itemBuilder: (_) => [
          for (final entry in options.entries)
            CheckedPopupMenuItem<T>(
              value: entry.key,
              checked: value == entry.key,
              child: Text(entry.value),
            ),
        ],
        child: InputDecorator(
          decoration: InputDecoration(
            labelText: label,
            enabled: onChanged != null,
            prefixIcon: leading,
            suffixIcon: const Icon(Icons.expand_more_rounded),
          ),
          child: Text(
            options[value] ?? '',
            style: theme.textTheme.bodyLarge?.copyWith(
              color: onChanged == null ? theme.disabledColor : null,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
  }
}
