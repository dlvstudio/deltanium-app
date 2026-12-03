import 'package:deltanium_app/utils/server_time.dart';
import 'package:deltanium_app/l10n/app_lang.dart';
/// Model for user discovery and search functionality
class DiscoveredUser {
  final String publicKey;
  final String? displayName;
  final String? bio;
  final String? avatarUrl;
  final DateTime joinDate;
  final int postsCount;
  final int followersCount;
  final int followingCount;
  final bool isFollowing;
  final DateTime? lastActive;

  DiscoveredUser({
    required this.publicKey,
    this.displayName,
    this.bio,
    this.avatarUrl,
    required this.joinDate,
    this.postsCount = 0,
    this.followersCount = 0,
    this.followingCount = 0,
    this.isFollowing = false,
    this.lastActive,
  });

  factory DiscoveredUser.fromJson(Map<String, dynamic> json) {
    return DiscoveredUser(
      publicKey: json['publicKey'] ?? '',
      displayName: json['displayName'],
      bio: json['bio'],
      avatarUrl: json['avatarUrl'],
      joinDate: ServerTime.tryParse(json['joinDate'] ?? '') ?? DateTime.now(),
      postsCount: json['postsCount'] ?? 0,
      followersCount: json['followersCount'] ?? 0,
      followingCount: json['followingCount'] ?? 0,
      isFollowing: json['isFollowing'] ?? false,
      lastActive: json['lastActive'] != null 
          ? ServerTime.tryParse(json['lastActive']) 
          : null,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'publicKey': publicKey,
      'displayName': displayName,
      'bio': bio,
      'avatarUrl': avatarUrl,
      'joinDate': joinDate.toUtc().toIso8601String(),
      'postsCount': postsCount,
      'followersCount': followersCount,
      'followingCount': followingCount,
      'isFollowing': isFollowing,
      'lastActive': lastActive?.toUtc().toIso8601String(),
    };
  }

  String get shortPublicKey {
    return '${publicKey.substring(0, 6)}...${publicKey.substring(publicKey.length - 4)}';
  }

  String get formattedJoinDate {
    final now = DateTime.now();
    final difference = now.difference(joinDate);
    
    if (difference.inDays < 1) {
      return tr('joined.today');
    } else if (difference.inDays < 7) {
      return tr(difference.inDays > 1 ? 'joined.days' : 'joined.day', {'n': '${difference.inDays}'});
    } else if (difference.inDays < 30) {
      final weeks = (difference.inDays / 7).floor();
      return tr(weeks > 1 ? 'joined.weeks' : 'joined.week', {'n': '$weeks'});
    } else if (difference.inDays < 365) {
      final months = (difference.inDays / 30).floor();
      return tr(months > 1 ? 'joined.months' : 'joined.month', {'n': '$months'});
    } else {
      final years = (difference.inDays / 365).floor();
      return tr(years > 1 ? 'joined.years' : 'joined.year', {'n': '$years'});
    }
  }

  String get lastActiveFormatted {
    if (lastActive == null) return tr('active.recently');
    
    final now = DateTime.now();
    final difference = now.difference(lastActive!);
    
    if (difference.inMinutes < 1) {
      return tr('active.now');
    } else if (difference.inMinutes < 60) {
      return tr('active.ago', {'t': tr('time.m', {'n': '${difference.inMinutes}'})});
    } else if (difference.inHours < 24) {
      return tr('active.ago', {'t': tr('time.h', {'n': '${difference.inHours}'})});
    } else if (difference.inDays < 7) {
      return tr('active.ago', {'t': tr('time.d', {'n': '${difference.inDays}'})});
    } else {
      return tr('active.ago', {'t': tr('time.w', {'n': '${(difference.inDays / 7).floor()}'})});
    }
  }

  DiscoveredUser copyWith({
    String? publicKey,
    String? displayName,
    String? bio,
    String? avatarUrl,
    DateTime? joinDate,
    int? postsCount,
    int? followersCount,
    int? followingCount,
    bool? isFollowing,
    DateTime? lastActive,
  }) {
    return DiscoveredUser(
      publicKey: publicKey ?? this.publicKey,
      displayName: displayName ?? this.displayName,
      bio: bio ?? this.bio,
      avatarUrl: avatarUrl ?? this.avatarUrl,
      joinDate: joinDate ?? this.joinDate,
      postsCount: postsCount ?? this.postsCount,
      followersCount: followersCount ?? this.followersCount,
      followingCount: followingCount ?? this.followingCount,
      isFollowing: isFollowing ?? this.isFollowing,
      lastActive: lastActive ?? this.lastActive,
    );
  }
} 