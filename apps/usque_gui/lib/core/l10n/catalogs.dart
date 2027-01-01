import 'en.dart';
import 'ja.dart';
import 'ko.dart';
import 'zh_cn.dart';
import 'zh_hk.dart';
import 'zh_tw.dart';

export 'en.dart';
export 'ja.dart';
export 'ko.dart';
export 'zh_cn.dart';
export 'zh_hk.dart';
export 'zh_tw.dart';

/// Catalog id → string table. Ids match [AppStrings.resolveCatalogId].
const Map<String, Map<String, String>> kCatalogs =
    <String, Map<String, String>>{
      'en': kEnCatalog,
      'zh_CN': kZhCnCatalog,
      'zh_HK': kZhHkCatalog,
      'zh_TW': kZhTwCatalog,
      'ja': kJaCatalog,
      'ko': kKoCatalog,
    };

const List<String> kPlaceholderTokens = <String>[
  '{count}',
  '{current}',
  '{field}',
  '{line}',
  '{lines}',
  '{message}',
  '{reason}',
  '{total}',
  '{updated}',
];
