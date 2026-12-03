import 'package:deltanium_app/widgets/renewal_warning.dart';
import 'package:deltanium_app/app/router.dart';
import 'package:deltanium_app/config/brand.dart';
import 'package:deltanium_app/config/theme.dart';
import 'package:deltanium_app/features/posts/screens/following_posts_screen.dart';
import 'package:deltanium_app/features/posts/screens/my_posts_screen.dart';
import 'package:deltanium_app/features/posts/screens/public_posts_screen.dart';
import 'package:deltanium_app/models/user_profile.dart';
import 'package:deltanium_app/services/chat_service.dart';
import 'package:deltanium_app/widgets/navigation_menu.dart';
import 'package:deltanium_app/l10n/app_lang.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:google_fonts/google_fonts.dart';

class LocalUserHomeScreen extends StatefulWidget {
  final UserProfile userProfile;

  const LocalUserHomeScreen({Key? key, required this.userProfile}) : super(key: key);

  @override
  State<LocalUserHomeScreen> createState() => _LocalUserHomeScreenState();
}

class _LocalUserHomeScreenState extends State<LocalUserHomeScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabController;
  int _selectedIndex = 0;
  int _unreadMessageCount = 0;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this);
    _loadUnreadCount();
  }

  Future<void> _loadUnreadCount() async {
    try {
      final count = await ChatService.getUnreadCount();
      if (mounted) setState(() => _unreadMessageCount = count);
    } catch (_) {}
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AppLangBuilder(builder: _build);

  Widget _build(BuildContext context) {
    final screenWidth = MediaQuery.of(context).size.width;
    final isDesktop = screenWidth >= 980;

    return Scaffold(
      backgroundColor: Brand.ink,
      drawer: !isDesktop
          ? Drawer(
              backgroundColor: Brand.ink,
              child: NavigationMenu(
                selectedIndex: _selectedIndex,
                onItemSelected: (index) {
                  setState(() => _selectedIndex = index);
                  Navigator.pop(context);
                  _handleNavigationItemSelected(index);
                },
                handleOwnNavigation: true,
              ),
            )
          : null,
      body: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (isDesktop)
            SizedBox(
              width: 248,
              child: NavigationMenu(
                selectedIndex: _selectedIndex,
                onItemSelected: (index) {
                  setState(() => _selectedIndex = index);
                  _handleNavigationItemSelected(index);
                },
                handleOwnNavigation: true,
              ),
            ),
          if (isDesktop)
            const VerticalDivider(width: 1, thickness: 1, color: DeltaniumTheme.dividerDark),
          Expanded(
            child: Column(
              children: [
                if (!isDesktop) _buildTopBar(),
                const RenewalWarning(),
                Container(
                  decoration: const BoxDecoration(
                    border: Border(
                      bottom: BorderSide(color: DeltaniumTheme.dividerDark),
                    ),
                  ),
                  child: TabBar(
                    controller: _tabController,
                    labelColor: Brand.sand,
                    unselectedLabelColor: Brand.muted,
                    indicatorColor: Brand.sand,
                    indicatorWeight: 2.5,
                    dividerColor: Colors.transparent,
                    labelStyle: GoogleFonts.manrope(
                      fontWeight: FontWeight.w700,
                      fontSize: 14,
                    ),
                    unselectedLabelStyle: GoogleFonts.manrope(
                      fontWeight: FontWeight.w500,
                      fontSize: 14,
                    ),
                    tabs: [
                      Tab(text: tr('home.tab.mine')),
                      Tab(text: tr('home.tab.following')),
                      Tab(text: tr('home.tab.public')),
                    ],
                  ),
                ),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: ColoredBox(
                          color: Brand.inkSoft,
                          child: Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 680),
                              child: TabBarView(
                                physics: const NeverScrollableScrollPhysics(),
                                controller: _tabController,
                                children: const [
                                  MyPostsScreen(),
                                  FollowingPostsScreen(),
                                  PublicPostsScreen(),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Phone only: on a wide screen the sidebar has all of this.
  Widget _buildTopBar() {
    return Container(
      height: 56,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: const BoxDecoration(
        color: Brand.ink,
        border: Border(
          bottom: BorderSide(color: DeltaniumTheme.dividerDark),
        ),
      ),
      child: Row(
        children: [
          Builder(
            builder: (context) => IconButton(
              icon: const Icon(Icons.menu_rounded, color: Brand.text),
              onPressed: () => Scaffold.of(context).openDrawer(),
            ),
          ),
          Text(
            'Deltanium',
            style: GoogleFonts.syne(
              color: Brand.text,
              fontWeight: FontWeight.w700,
              fontSize: 18,
            ),
          ),
          const Spacer(),
          IconButton(
            tooltip: tr('nav.messages'),
            onPressed: () => context.go(AppRoutes.messages),
            icon: Badge(
              isLabelVisible: _unreadMessageCount > 0,
              label: Text(
                _unreadMessageCount > 99 ? '99+' : '$_unreadMessageCount',
                style: const TextStyle(fontSize: 10, color: Brand.ink),
              ),
              backgroundColor: Brand.sand,
              child: const Icon(Icons.mail_outline_rounded, color: Brand.muted),
            ),
          ),
        ],
      ),
    );
  }

  void _handleNavigationItemSelected(int index) {
    switch (index) {
      case 0:
        break;
      case 1:
        context.go(AppRoutes.search);
        break;
      case 2:
        context.go(AppRoutes.localUserProfile, extra: widget.userProfile);
        break;
      case 3:
        context.go(AppRoutes.messages);
        break;
      case 4:
        context.go(AppRoutes.transactions);
        break;
    }
  }
}
