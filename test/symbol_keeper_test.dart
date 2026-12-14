import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The iOS release link keeps only the mln_* functions the keeper table
/// references; every other one is dead-stripped, and Dart's dlsym lookup
/// fails at run time, in release builds only. So the table must name every
/// function the bindings are generated for.
void main() {
  test('the iOS symbol keeper lists every ffigen function', () {
    final ffigen = File('ffigen.yaml').readAsStringSync();
    final functionsBlock = ffigen
        .split('functions:')[1]
        .split(RegExp(r'^\S', multiLine: true))
        .first;
    final bound = RegExp(
      r"- '(mln_\w+)'",
    ).allMatches(functionsBlock).map((m) => m[1]!).toSet();

    final keeper = File(
      'ios/flutter_map_maplibre/Sources/flutter_map_maplibre/mln_symbol_keeper.c',
    ).readAsStringSync();
    final kept = RegExp(
      r'\(void\*\)(mln_\w+)',
    ).allMatches(keeper).map((m) => m[1]!).toSet();

    expect(bound, isNotEmpty);
    expect(bound.difference(kept), isEmpty, reason: 'missing from keeper');
    expect(kept.difference(bound), isEmpty, reason: 'kept but not bound');
  });
}
