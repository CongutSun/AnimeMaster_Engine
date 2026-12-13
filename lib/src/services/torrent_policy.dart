import 'package:dtorrent_parser/dtorrent_parser.dart';

class PrivateTorrentException implements Exception {
  const PrivateTorrentException();
  @override
  String toString() => '私有种子需要专用下载器。当前下载器无法限制公共节点发现，已阻止传输。';
}

class TorrentPolicy {
  static void requirePublic(Torrent torrent) {
    if (torrent.private == true) throw const PrivateTorrentException();
  }

  static void checkHash(Torrent torrent, String expected) {
    if (expected.isNotEmpty &&
        torrent.infoHash.toUpperCase() != expected.toUpperCase()) {
      throw const FormatException('种子文件与资源哈希不一致');
    }
  }
}
