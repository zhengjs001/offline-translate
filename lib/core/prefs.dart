import 'package:shared_preferences/shared_preferences.dart';

/// 键值存储抽象。
///
/// 线上用 [SharedPrefsStore]（`shared_preferences`），测试用 [MemoryStore]：
/// widget 测试跑在 FakeAsync 里，真实平台通道的回调永不返回，直接依赖
/// `SharedPreferences.getInstance()` 会把整个用例挂死。
abstract class KeyValueStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> remove(String key);

  /// 清空全部键。
  ///
  /// 「清除缓存」要做到「等同于重装」就靠这一下 —— 只删文件不动偏好，
  /// 重启后主题、语种、历史、同意状态全都还在，那就不叫清空。
  Future<void> clear();
}

/// 生产实现：包一层 SharedPreferences，便于替换与注入。
class SharedPrefsStore implements KeyValueStore {
  final SharedPreferences _sp;
  SharedPrefsStore(this._sp);

  static Future<SharedPrefsStore> open() async =>
      SharedPrefsStore(await SharedPreferences.getInstance());

  @override
  Future<String?> read(String key) async => _sp.getString(key);

  @override
  Future<void> write(String key, String value) => _sp.setString(key, value);

  @override
  Future<void> remove(String key) => _sp.remove(key);

  @override
  Future<void> clear() => _sp.clear();
}

/// 测试实现：纯内存，同步语义，可预置初值模拟「上次启动留下的数据」。
class MemoryStore implements KeyValueStore {
  final Map<String, String> values;
  MemoryStore([Map<String, String>? initial]) : values = initial ?? {};

  @override
  Future<String?> read(String key) async => values[key];

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> remove(String key) async {
    values.remove(key);
  }

  @override
  Future<void> clear() async => values.clear();
}
