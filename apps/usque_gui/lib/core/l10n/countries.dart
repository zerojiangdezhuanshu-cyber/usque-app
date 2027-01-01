import '../iso_countries.dart';

import 'countries/ja.dart';
import 'countries/ko.dart';
import 'countries/zh_cn.dart';
import 'countries/zh_hk.dart';
import 'countries/zh_tw.dart';

/// Display names only; routing and filtering continue to use ISO codes.
final kCountryCatalogs = <String, Map<String, String>>{
  'en': {for (final country in kIsoCountries) country.code: country.name},
  'ja': kCountriesJa,
  'ko': kCountriesKo,
  'zh_CN': kCountriesZhCn,
  'zh_HK': kCountriesZhHk,
  'zh_TW': kCountriesZhTw,
};
