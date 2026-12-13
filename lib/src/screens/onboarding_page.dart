import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../utils/app_strings.dart';

class OnboardingPage extends StatefulWidget {
  final VoidCallback onComplete;

  const OnboardingPage({super.key, required this.onComplete});

  static const String _prefsKey = 'onboarding_completed';

  static Future<bool> hasCompleted() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.get(_prefsKey) == true;
  }

  static Future<void> markCompleted() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefsKey, true);
  }

  @override
  State<OnboardingPage> createState() => _OnboardingPageState();
}

class _OnboardingPageState extends State<OnboardingPage> {
  final PageController _controller = PageController();
  int _currentPage = 0;
  bool _finishing = false;

  static const List<_OnboardingStep> _steps = <_OnboardingStep>[
    _OnboardingStep(
      icon: Icons.explore_rounded,
      title: AppStrings.onboardingTitle1,
      description: AppStrings.onboardingDesc1,
    ),
    _OnboardingStep(
      icon: Icons.collections_bookmark_rounded,
      title: AppStrings.onboardingTitle2,
      description: AppStrings.onboardingDesc2,
    ),
    _OnboardingStep(
      icon: Icons.download_for_offline_rounded,
      title: AppStrings.onboardingTitle3,
      description: AppStrings.onboardingDesc3,
    ),
  ];

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _nextPage() {
    if (_currentPage < _steps.length - 1) {
      _controller.nextPage(
        duration: const Duration(milliseconds: 400),
        curve: Curves.easeOutCubic,
      );
    } else {
      _finish();
    }
  }

  Future<void> _finish() async {
    if (_finishing) return;
    _finishing = true;
    try {
      try {
        await OnboardingPage.markCompleted();
      } catch (_) {
        // A storage failure must not block entry to the app.
      }
      if (mounted) widget.onComplete();
    } finally {
      _finishing = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme colors = theme.colorScheme;

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: theme.brightness == Brightness.dark
            ? Brightness.light
            : Brightness.dark,
        systemNavigationBarColor: theme.scaffoldBackgroundColor,
      ),
      child: Scaffold(
        body: SafeArea(
          child: Column(
            children: <Widget>[
              Expanded(
                child: PageView.builder(
                  controller: _controller,
                  onPageChanged: (int page) =>
                      setState(() => _currentPage = page),
                  itemCount: _steps.length,
                  itemBuilder: (BuildContext context, int index) {
                    final _OnboardingStep step = _steps[index];
                    return LayoutBuilder(
                      builder: (context, box) {
                        final compact =
                            box.maxHeight < 460 || box.maxWidth < 360;
                        final landscape =
                            box.maxWidth > box.maxHeight && box.maxWidth >= 480;
                        final side = compact ? 72.0 : 108.0;
                        final icon = Container(
                          width: side,
                          height: side,
                          decoration: BoxDecoration(
                            color: colors.primary.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(side * 0.3),
                          ),
                          child: Icon(
                            step.icon,
                            size: side * 0.5,
                            color: colors.primary,
                          ),
                        );
                        final copy = Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              step.title,
                              style: theme.textTheme.headlineSmall?.copyWith(
                                fontWeight: FontWeight.w800,
                              ),
                              textAlign: TextAlign.center,
                            ),
                            SizedBox(height: compact ? 10 : 16),
                            Text(
                              step.description,
                              style: theme.textTheme.bodyLarge?.copyWith(
                                color: colors.onSurfaceVariant,
                                height: 1.55,
                              ),
                              textAlign: TextAlign.center,
                            ),
                          ],
                        );
                        return SingleChildScrollView(
                          key: PageStorageKey('onboarding-$index'),
                          child: ConstrainedBox(
                            constraints: BoxConstraints(
                              minHeight: box.maxHeight,
                            ),
                            child: Center(
                              child: Container(
                                constraints: const BoxConstraints(
                                  maxWidth: 720,
                                ),
                                padding: EdgeInsets.symmetric(
                                  horizontal: compact ? 24 : 44,
                                  vertical: 16,
                                ),
                                child: landscape
                                    ? Row(
                                        children: [
                                          icon,
                                          const SizedBox(width: 28),
                                          Expanded(child: copy),
                                        ],
                                      )
                                    : Column(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          icon,
                                          SizedBox(height: compact ? 20 : 42),
                                          copy,
                                        ],
                                      ),
                              ),
                            ),
                          ),
                        );
                      },
                    );
                  },
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: <Widget>[
                    if (_currentPage > 0)
                      IconButton(
                        tooltip: '上一步',
                        onPressed: () => _controller.previousPage(
                          duration: const Duration(milliseconds: 320),
                          curve: Curves.easeOutCubic,
                        ),
                        icon: const Icon(Icons.arrow_back_rounded),
                      ),
                    if (_currentPage != _steps.length - 1)
                      Flexible(
                        child: TextButton(
                          onPressed: _finish,
                          child: const Text(AppStrings.onboardingSkip),
                        ),
                      ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: List<Widget>.generate(_steps.length, (
                        int index,
                      ) {
                        return AnimatedContainer(
                          duration: const Duration(milliseconds: 240),
                          curve: Curves.easeOutCubic,
                          margin: const EdgeInsets.symmetric(horizontal: 3),
                          width: _currentPage == index ? 22 : 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: _currentPage == index
                                ? colors.primary
                                : colors.outlineVariant,
                            borderRadius: BorderRadius.circular(999),
                          ),
                        );
                      }),
                    ),
                    Flexible(
                      flex: 2,
                      child: FilledButton(
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 12,
                          ),
                        ),
                        onPressed: _nextPage,
                        child: Text(
                          _currentPage < _steps.length - 1
                              ? AppStrings.onboardingNext
                              : AppStrings.onboardingDone,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _OnboardingStep {
  final IconData icon;
  final String title;
  final String description;

  const _OnboardingStep({
    required this.icon,
    required this.title,
    required this.description,
  });
}
