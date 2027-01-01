/// Each release publishes an immutable APK URL and an update manifest.
/// A mirror may be selected at build time without changing the update protocol.
class AppUpdates {
  static const manifestUrl = String.fromEnvironment(
    'STREAMBOX_UPDATE_URL',
    defaultValue:
        'https://github.com/huangj17/StreamBox-APP/releases/latest/download/update.json',
  );
  static const maxApkBytes = 512 * 1024 * 1024;

  static Uri requireHttps(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      throw const FormatException('更新地址必须是有效的 HTTPS 地址');
    }
    return uri;
  }

  static Uri validateUrl(String value, {String manifest = manifestUrl}) {
    final mirror = Uri.tryParse(manifest);
    if (mirror != null && mirror.scheme == 'http') {
      final uri = Uri.tryParse(value);
      if (uri != null &&
          (uri.scheme == 'http' || uri.scheme == 'https') &&
          uri.host.isNotEmpty &&
          uri.userInfo.isEmpty &&
          !uri.hasFragment &&
          (uri.scheme == 'https' || uri.host == mirror.host)) {
        return uri;
      }
      throw const FormatException('局域网更新地址无效或与更新服务主机不一致');
    }
    return requireHttps(value);
  }
}
