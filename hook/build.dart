import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

void main(List<String> args) => build(args, (input, output) async {
  // Test-only escape hatch for hosts without a native C toolchain. Normal app
  // builds never set this; they must compile workspace_file. The hooks runner
  // only forwards NIX_-prefixed environment variables.
  if (Platform.environment['NIX_SKIP_KELIVO_NATIVE_HOOKS'] == '1') return;
  if (!input.config.buildCodeAssets) return;
  await CBuilder.library(
    name: 'workspace_file',
    assetName: 'core/services/workspace/workspace_file_permissions.dart',
    sources: ['native/workspace_file.c'],
    libraries: [if (input.config.code.targetOS == OS.windows) 'advapi32'],
  ).run(input: input, output: output);
});
