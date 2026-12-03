import 'package:deltanium_app/config/brand.dart';
import 'package:deltanium_app/config/theme.dart';
import 'package:deltanium_app/widgets/navigation_menu.dart';
import 'package:flutter/material.dart';

/// Screen-size breakpoints shared by the signed-in screens.
class AppLayout {
  /// From this width the sidebar is shown next to the page (home and search use the same value).
  static const double desktop = 980;

  static bool isDesktop(BuildContext context) => MediaQuery.sizeOf(context).width >= desktop;
}

/// On a wide screen, puts the app's sidebar to the left of [child], so every signed-in page keeps the same
/// navigation as home. On a narrow screen [child] is shown as is (its app bar has the back button).
class AppShell extends StatelessWidget {
  const AppShell({super.key, required this.selectedIndex, required this.child});

  /// The sidebar item to highlight (NavigationMenu indices: 0 home, 1 explore, 2 profile, 3 messages, 4 transactions).
  final int selectedIndex;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!AppLayout.isDesktop(context)) return child;
    return Material(
      color: Brand.ink,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 248,
            child: NavigationMenu(selectedIndex: selectedIndex, onItemSelected: (_) {}),
          ),
          const VerticalDivider(width: 1, thickness: 1, color: DeltaniumTheme.dividerDark),
          Expanded(child: child),
        ],
      ),
    );
  }
}

/// Keeps [child] to a readable column on wide screens, centred; on a phone it simply fills the width.
class ContentWidth extends StatelessWidget {
  const ContentWidth({super.key, this.maxWidth = 760, required this.child});

  final double maxWidth;
  final Widget child;

  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: maxWidth),
          // Fill the column (up to maxWidth) rather than shrinking to the content.
          child: SizedBox(width: double.infinity, child: child),
        ),
      );
}
