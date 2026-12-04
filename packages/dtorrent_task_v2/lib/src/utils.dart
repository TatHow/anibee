
import 'package:dtorrent_task_v2/dtorrent_task_v2.dart';

String generatePeerId([String prefix = idPrefix]) {
  // 0.2.38: alphanumeric only. The old base64 suffix could contain
  // '+' '/' '=' — '+' decodes as a space in the announce query
  // (peer_id is sent unencoded), mangling the id trackers store.
  const String chars =
      'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
  final List<int> r = randomBytes(12);
  final String suffix = r.map((int b) => chars[b % chars.length]).join();
  return prefix + suffix;
}

List<int>? hexString2Buffer(String hexStr) {
  // ignore: prefer_is_empty
  if (hexStr.isEmpty || hexStr.length.remainder(2) != 0) return null;
  var size = hexStr.length ~/ 2;
  var re = <int>[];
  for (var i = 0; i < size; i++) {
    var s = hexStr.substring(i * 2, i * 2 + 2);
    var byte = int.parse(s, radix: 16);
    re.add(byte);
  }
  return re;
}

/// pow(2, 14)
///
/// download piece max size
const defaultRequestLength = 16384;

/// pow(2,17)
///
/// Remote is request piece length large or eqaul this length
/// , it must close the connection
const maxRequestLength = 131072;
