import 'package:flutter/material.dart';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:deltanium_app/config/theme.dart';
import 'package:deltanium_app/services/auth_service.dart';
import 'package:deltanium_app/services/crypto_service.dart';
import 'package:deltanium_app/services/file_crypto_service.dart';
import 'package:deltanium_app/features/posts/screens/my_posts_screen.dart';
import 'package:deltanium_app/features/posts/widgets/optimized_post_list.dart';
import 'package:deltanium_app/services/app_logger.dart';
import 'package:deltanium_app/services/store_node_directory.dart';
import 'package:deltanium_app/l10n/app_lang.dart';


class FollowingPostsScreen extends StatefulWidget {
  const FollowingPostsScreen({Key? key}) : super(key: key);

  @override
  _FollowingPostsScreenState createState() => _FollowingPostsScreenState();
}

class _FollowingPostsScreenState extends State<FollowingPostsScreen> {
  final AuthService _authService = AuthService();
  
  bool _isLoading = true;
  String _loadingMessage = tr('feed.following.loading');
  String? _errorMessage;
  String? _userPublicKey;
  String? _userMnemonic;
  
  List<Map<String, dynamic>> _storeNodes = [];
  Map<String, List<PostMetadata>> _postsByNode = {};
  
  // Performance tracking
  final Map<String, int> _timingLog = {};
  DateTime? _loadStartTime;
  
  @override
  void initState() {
    super.initState();
    // Check cache status when entering Following Posts
    FileCryptoService.checkCacheStatus();
    _loadUserInfo();
  }
  
  // Helper method to log timing
  void _logTiming(String operation, int milliseconds) {
    _timingLog[operation] = milliseconds;
    AppLogger.log('⏱️ TIMING: $operation took ${milliseconds}ms');
  }
  
  // Helper method to start timing
  DateTime _startTiming(String operation) {
    final startTime = DateTime.now();
    AppLogger.log('⏱️ TIMING: Starting $operation...');
    return startTime;
  }
  
  // Helper method to end timing
  void _endTiming(String operation, DateTime startTime) {
    final duration = DateTime.now().difference(startTime).inMilliseconds;
    _logTiming(operation, duration);
  }
  
  Future<void> _loadUserInfo() async {
    final startTime = _startTiming('Load User Info');
    
    final authInfo = await _authService.getCurrentAuthInfo();
    if (authInfo != null) {
      setState(() {
        _userPublicKey = authInfo['publicKey'];
        _userMnemonic = authInfo['mnemonic'];
      });
      
      _endTiming('Load User Info', startTime);
      _loadFollowingPosts();
    } else {
      _endTiming('Load User Info', startTime);
      setState(() {
        _isLoading = false;
        _errorMessage = tr('feed.notSignedIn');
      });
    }
  }
  
  Future<void> _loadFollowingPosts() async {
    if (_userPublicKey == null || _userMnemonic == null) {
      setState(() {
        _isLoading = false;
        _errorMessage = tr('feed.noCredentials');
      });
      return;
    }

    setState(() {
      _isLoading = true;
      _loadingMessage = tr('feed.following.loading');
      _errorMessage = null;
      _loadStartTime = DateTime.now();
    });

    try {
      final storeNodes = await StoreNodeDirectory.listNodes();
      setState(() {
        _loadingMessage = tr('feed.fromNodes', {'n': '${storeNodes.length}'});
      });

      final nodeStartTime = _startTiming('Load Following Posts');
      final Map<String, List<PostMetadata>> postsByNode = {};
      var anySuccess = false;
      final List<String> errors = [];
      // A post is replicated on several Stores: show it once.
      final seenFileIds = <String>{};

      for (final node in storeNodes) {
        final nodeEndpoint = node['endpoint'] as String;
        final nodeId = node['id'] as String;

        try {
          final timestamp = (DateTime.now().millisecondsSinceEpoch / 1000).floor().toString();
          const method = 'GET';
          const path = '/api/post/followers-feed';
          const bodyHash = '';
          final dataToSign = '$method$path$timestamp$bodyHash';
          final signature = await CryptoService.sign(dataToSign, _userMnemonic!);

          final httpStart = DateTime.now();
          AppLogger.log('🌐 HTTP GET $nodeEndpoint$path START ${httpStart.toIso8601String()}');
          final postsResponse = await http.get(
            Uri.parse('$nodeEndpoint$path'),
            headers: {
              'X-User-PubKey': CryptoService.normalizePublicKey(_userPublicKey!),
              'X-Timestamp': timestamp,
              'X-Signature': signature,
            },
          );
          AppLogger.log(
            '🌐 HTTP GET $nodeEndpoint$path END ${DateTime.now().toIso8601String()} '
            '(${DateTime.now().difference(httpStart).inMilliseconds}ms) code=${postsResponse.statusCode}',
          );

          if (postsResponse.statusCode != 200) {
            errors.add('$nodeEndpoint → HTTP ${postsResponse.statusCode}');
            continue;
          }

          anySuccess = true;
          final responseBody = json.decode(postsResponse.body);
          late final List<dynamic> postsJson;
          if (responseBody is Map<String, dynamic> && responseBody.containsKey('posts')) {
            postsJson = responseBody['posts'] as List<dynamic>;
          } else if (responseBody is List<dynamic>) {
            postsJson = responseBody;
          } else {
            errors.add('$nodeEndpoint → unexpected response format');
            continue;
          }

          final List<PostMetadata> decryptedPosts = [];
          for (final post in postsJson) {
            try {
              final postMetadata = PostMetadata.fromJson(post as Map<String, dynamic>);
              if (seenFileIds.contains(postMetadata.fileId)) continue;
              final decryptedPost = await MyPostsScreen.tryDecryptPostStatic(
                postMetadata,
                nodeEndpoint,
                _userMnemonic!,
                currentUserPublicKey: _userPublicKey!,
              );
              if (decryptedPost != null && seenFileIds.add(postMetadata.fileId)) {
                decryptedPosts.add(decryptedPost);
              }
            } catch (e) {
              AppLogger.log('Failed to process post from $nodeEndpoint: $e');
            }
          }
          postsByNode[nodeId] = decryptedPosts;
        } catch (e) {
          AppLogger.log('Error loading followers-feed from $nodeEndpoint: $e');
          errors.add('$nodeEndpoint → $e');
        }
      }

      _endTiming('Load Following Posts', nodeStartTime);

      if (!anySuccess) {
        throw Exception(
          errors.isEmpty
              ? 'No store nodes returned following posts'
              : errors.join('; '),
        );
      }

      setState(() {
        _storeNodes = storeNodes;
        _postsByNode = postsByNode;
        _isLoading = false;
        if (_loadStartTime != null) {
          final totalTime = DateTime.now().difference(_loadStartTime!).inMilliseconds;
          _logTiming('Total Load Time', totalTime);
        }
      });
    } catch (e) {
      AppLogger.log('Error loading following posts: $e');
      setState(() {
        _isLoading = false;
        _errorMessage = tr('feed.failed', {'e': e.toString()});
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDarkMode = Theme.of(context).brightness == Brightness.dark;

    if (_isLoading) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(
              valueColor: AlwaysStoppedAnimation<Color>(
                isDarkMode ? DeltaniumTheme.primaryTan : DeltaniumTheme.primaryBrown,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              _loadingMessage,
              style: TextStyle(
                color: isDarkMode
                    ? DeltaniumTheme.darkTextSecondaryColor
                    : DeltaniumTheme.lightTextSecondaryColor,
              ),
            ),
          ],
        ),
      );
    }

    if (_errorMessage != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline, size: 64, color: Colors.red),
              const SizedBox(height: 16),
              Text(
                tr('common.errorTitle'),
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                  color: isDarkMode
                      ? DeltaniumTheme.darkTextPrimaryColor
                      : DeltaniumTheme.lightTextPrimaryColor,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                _errorMessage!,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: isDarkMode
                      ? DeltaniumTheme.darkTextSecondaryColor
                      : DeltaniumTheme.lightTextSecondaryColor,
                ),
              ),
              const SizedBox(height: 16),
              ElevatedButton(
                onPressed: _loadFollowingPosts,
                child: Text(tr('common.retry')),
              ),
            ],
          ),
        ),
      );
    }

    return _buildPostsList(isDarkMode);
  }

  Widget _buildPostsList(bool isDarkMode) {
    return OptimizedPostList(
      postsByNode: _postsByNode,
      storeNodes: _storeNodes,
      isDarkMode: isDarkMode,
      userPublicKey: _userPublicKey,
      userMnemonic: _userMnemonic,
      onRefresh: _loadFollowingPosts,
      emptyMessage: tr('feed.following.empty'),
      emptySubMessage: tr('feed.following.emptySub'),
    );
  }

} 
