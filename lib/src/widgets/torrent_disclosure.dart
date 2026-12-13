import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../managers/download_manager.dart';

class TorrentDisclosure {
  static Future<bool>? _pending;
  static Future<bool> confirm(BuildContext context) =>
      _pending ??= _confirm(context).whenComplete(() {
        _pending = null;
      });

  static Future<bool> _confirm(BuildContext context) async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.get('bt_sharing_notice') == true) return true;
    if (!context.mounted) return false;
    final manager = DownloadManager();
    final choice = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: const Text('BT 下载与分享'),
        content: const Text(
          'BT 下载期间会向其他节点上传已获得的分片，节点可以看到你的 IP。磁链哈希可能发送到公共缓存、Tracker 和 DHT，请勿提交私有资源。\n\n空闲做种会在下载完成后继续上传，消耗流量和电量。打开播放器或有下载进行时会暂停，可在设置中更改。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          if (manager.seedingEnabled)
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('允许空闲做种'),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('完成后停止分享'),
          ),
        ],
      ),
    );
    if (choice == null) return false;
    await manager.setSeedingEnabled(choice);
    await prefs.setBool('bt_sharing_notice', true);
    return true;
  }
}
