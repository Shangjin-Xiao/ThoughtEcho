import 'dart:io';

import 'package:test/test.dart';
import 'package:xml/xml.dart';

const _androidNamespace = 'http://schemas.android.com/apk/res/android';
const _toolsNamespace = 'http://schemas.android.com/tools';

void main() {
  group('Android FileProvider config', () {
    test('declares cache FileProvider for Quill clipboard image sharing', () {
      final manifest = XmlDocument.parse(
        File('android/app/src/main/AndroidManifest.xml').readAsStringSync(),
      );

      final provider = manifest.findAllElements('provider').singleWhere(
            (element) =>
                element.getAttribute('name', namespace: _androidNamespace) ==
                'androidx.core.content.FileProvider',
          );

      expect(
        provider.getAttribute('authorities', namespace: _androidNamespace),
        r'${applicationId}.fileprovider',
      );
      expect(
        provider.getAttribute('exported', namespace: _androidNamespace),
        'false',
      );
      expect(
        provider.getAttribute(
          'grantUriPermissions',
          namespace: _androidNamespace,
        ),
        'true',
      );

      final metaData = provider.findElements('meta-data').singleWhere(
            (element) =>
                element.getAttribute('name', namespace: _androidNamespace) ==
                'android.support.FILE_PROVIDER_PATHS',
          );

      expect(
        metaData.getAttribute('resource', namespace: _androidNamespace),
        '@xml/file_paths',
      );
    });

    test('allows FileProvider access to app cache files', () {
      final filePaths = XmlDocument.parse(
        File('android/app/src/main/res/xml/file_paths.xml').readAsStringSync(),
      );

      final cachePath = filePaths.findAllElements('cache-path').single;

      expect(cachePath.getAttribute('name'), 'cache');
      expect(cachePath.getAttribute('path'), '.');
    });
  });

  group('Android ABI build variants', () {
    test('delegates rendering configuration to flavor placeholders', () {
      final manifest = XmlDocument.parse(
        File('android/app/src/main/AndroidManifest.xml').readAsStringSync(),
      );
      final application = manifest.findAllElements('application').single;

      expect(
        application.getAttribute('vmSafeMode', namespace: _androidNamespace),
        r'${vmSafeMode}',
      );

      final metadataByName = {
        for (final element in application.findElements('meta-data'))
          element.getAttribute('name', namespace: _androidNamespace):
              element.getAttribute('value', namespace: _androidNamespace),
      };

      expect(
        metadataByName['io.flutter.embedding.android.EnableSoftwareRendering'],
        r'${enableSoftwareRendering}',
      );
      expect(
        metadataByName['io.flutter.embedding.android.EnableImpeller'],
        r'${enableImpeller}',
      );
    });

    test('defines isolated 64-bit and ARM32 compatibility flavors', () {
      final buildGradle = File('android/app/build.gradle').readAsStringSync();

      expect(
        buildGradle.contains("flavorDimensions 'distribution'") ||
            buildGradle.contains('flavorDimensions "distribution"'),
        isTrue,
      );
      expect(buildGradle, contains('standard64 {'));
      expect(buildGradle, contains("abiFilters 'arm64-v8a'"));
      expect(buildGradle, contains("'vmSafeMode': 'false'"));
      expect(
        buildGradle,
        contains("'enableSoftwareRendering': 'false'"),
      );
      expect(buildGradle, contains("'enableImpeller': 'true'"));
      expect(buildGradle, contains('arm32Compat {'));
      expect(buildGradle, contains("abiFilters 'armeabi-v7a'"));
      expect(buildGradle, contains("'vmSafeMode': 'true'"));
      expect(buildGradle, contains("'enableSoftwareRendering': 'true'"));
      expect(buildGradle, contains("'enableImpeller': 'false'"));
      expect(buildGradle, contains('play {'));
      final playFlavorMatch = RegExp(
        r'play\s*\{([\s\S]*?)manifestPlaceholders\s*=\s*\[([\s\S]*?)\]',
      ).firstMatch(buildGradle);
      expect(playFlavorMatch, isNotNull);
      final playBody = playFlavorMatch!.group(1)!;
      final playAbiMatch =
          RegExp(r'abiFilters\s+([^\r\n]+)').firstMatch(playBody);
      expect(playAbiMatch, isNotNull);
      final configuredAbis = RegExp(r"'([^']+)'")
          .allMatches(playAbiMatch!.group(1)!)
          .map((m) => m.group(1)!)
          .toList();
      expect(configuredAbis, equals(['arm64-v8a']));
      final playPlaceholders = playFlavorMatch.group(2)!;
      expect(playPlaceholders, contains("'vmSafeMode': 'false'"));
      expect(playPlaceholders, contains("'enableSoftwareRendering': 'false'"));
      expect(playPlaceholders, contains("'enableImpeller': 'true'"));

      final gradleProperties =
          File('android/gradle.properties').readAsStringSync();
      expect(
        gradleProperties,
        matches(
          RegExp(
            r'^[ \t]*disable-abi-filtering[ \t]*=[ \t]*true[ \t]*$',
            multiLine: true,
          ),
        ),
      );
    });

    test('lets release CI build either or both ABI flavors', () {
      final workflow = File(
        '.github/workflows/flutter-release-build.yml',
      ).readAsStringSync();

      expect(workflow, contains('build_variant:'));
      expect(workflow, contains('standard64'));
      expect(workflow, contains('arm32Compat'));
      expect(workflow, contains(r'--flavor "$FLAVOR"'));
      expect(
        workflow,
        contains('--android-project-arg=disable-abi-filtering=true'),
      );
      expect(workflow, contains(r'local OUTPUT_FLAVOR="${FLAVOR,,}"'));
      expect(
        workflow,
        contains(r'app-$OUTPUT_FLAVOR-$BUILD_MODE.apk'),
      );
    });

    test('requires configured release signing for non-debug artifacts', () {
      final workflow = File(
        '.github/workflows/flutter-release-build.yml',
      ).readAsStringSync();
      final buildGradle = File('android/app/build.gradle').readAsStringSync();

      expect(workflow, contains('验证正式签名配置'));
      expect(workflow, contains('set -euo pipefail'));
      expect(workflow, contains('missing_secrets=()'));
      expect(workflow, contains('keytool -list'));
      expect(workflow, contains('keytool -importkeystore'));
      expect(workflow, contains(r'-srckeypass "$KEY_PASSWORD"'));
      expect(workflow, isNot(contains('keytool -genkeypair')));
      expect(workflow, isNot(contains("KEYSTORE_PASSWORD || 'android'")));
      expect(workflow, isNot(contains("KEY_PASSWORD || 'android'")));
      expect(workflow, isNot(contains("KEY_ALIAS || 'androiddebugkey'")));

      expect(buildGradle, isNot(contains('使用debug签名')));
      expect(buildGradle, isNot(contains("keyAlias 'androiddebugkey'")));
      expect(buildGradle, contains('hasReleaseSigningConfig'));
      expect(
        buildGradle,
        contains('Release/profile builds require a complete '),
      );
      expect(
        buildGradle,
        contains('profile {\n            initWith debug\n'
            '            signingConfig signingConfigs.release'),
      );
    });

    test(
        'removes native MMKV dependencies and initialization from Android build and application config',
        () {
      final application = File(
        'android/app/src/main/kotlin/com/shangjin/thoughtecho/ThoughtEchoApplication.kt',
      ).readAsStringSync();
      final buildGradle = File('android/app/build.gradle').readAsStringSync();
      final proguardRules =
          File('android/app/proguard-rules.pro').readAsStringSync();

      for (final content in [application, buildGradle, proguardRules]) {
        expect(content, isNot(contains('com.tencent.mmkv')));
        expect(content, isNot(contains('com.tencent:mmkv')));
      }
    });

    test(
        'isolates arm32 R8 disable flags and configures release native debug symbols',
        () {
      final buildGradle = File('android/app/build.gradle').readAsStringSync();
      final sharedProguardRules =
          File('android/app/proguard-rules.pro').readAsStringSync();
      final arm32ProguardRules =
          File('android/app/proguard-rules-arm32.pro').readAsStringSync();

      expect(sharedProguardRules, isNot(contains('-dontoptimize')));
      expect(sharedProguardRules, isNot(contains('-dontpreverify')));
      expect(arm32ProguardRules, contains('-dontoptimize'));
      expect(arm32ProguardRules, contains('-dontpreverify'));

      final arm32Block = RegExp(
        r'arm32Compat\s*\{[\s\S]*?\r?\n        \}',
      ).firstMatch(buildGradle);
      expect(arm32Block, isNotNull);
      expect(
        arm32Block!.group(0),
        contains("proguardFile 'proguard-rules-arm32.pro'"),
      );

      for (final flavor in ['standard64', 'play']) {
        final flavorBlock = RegExp(
          '$flavor' r'\s*\{[\s\S]*?\r?\n        \}',
        ).firstMatch(buildGradle);
        expect(flavorBlock, isNotNull);
        expect(
          flavorBlock!.group(0),
          isNot(contains('proguard-rules-arm32.pro')),
        );
      }

      final releaseBlock = RegExp(
        r'buildTypes\s*\{[\s\S]*?release\s*\{([\s\S]*?)\r?\n        \}',
      ).firstMatch(buildGradle);
      expect(releaseBlock, isNotNull);
      final releaseBody = releaseBlock!.group(1)!;
      expect(releaseBody, contains('proguard-android-optimize.txt'));
      expect(releaseBody, isNot(contains('proguard-rules-arm32.pro')));
      expect(
        releaseBody,
        matches(
          RegExp(
            r'ndk\s*\{\s*debugSymbolLevel\s*=\s*[\x27"]SYMBOL_TABLE[\x27"]\s*\}',
          ),
        ),
      );
    });
  });

  group('Android Play API 36 and foreground service manifest config', () {
    test('targets Android SDK 36 in build.gradle', () {
      final buildGradle = File('android/app/build.gradle').readAsStringSync();

      expect(
        buildGradle,
        matches(RegExp(r'^\s*targetSdkVersion\s+36\b', multiLine: true)),
      );
      expect(
        buildGradle,
        isNot(matches(RegExp(r'^\s*targetSdkVersion\s+35\b', multiLine: true))),
      );
    });

    test('removes unused FOREGROUND_SERVICE permissions from main manifest',
        () {
      final mainManifestRaw =
          File('android/app/src/main/AndroidManifest.xml').readAsStringSync();
      final mainManifest = XmlDocument.parse(mainManifestRaw);

      final permissionNames = mainManifest
          .findAllElements('uses-permission')
          .map(
            (element) => element.getAttribute(
              'name',
              namespace: _androidNamespace,
            ),
          )
          .whereType<String>()
          .toList();

      expect(
        permissionNames.where(
          (name) => name.startsWith('android.permission.FOREGROUND_SERVICE'),
        ),
        isEmpty,
      );
      expect(mainManifestRaw, isNot(contains('FOREGROUND_SERVICE')));
    });

    test(
        'strips foreground service permissions and plugin services in play manifest',
        () {
      final playManifest = XmlDocument.parse(
        File('android/app/src/play/AndroidManifest.xml').readAsStringSync(),
      );

      final removedPermissions = {
        for (final element in playManifest.findAllElements('uses-permission'))
          if (element.getAttribute('node', namespace: _toolsNamespace) ==
              'remove')
            element.getAttribute('name', namespace: _androidNamespace),
      };

      expect(
        removedPermissions,
        containsAll(<String>[
          'android.permission.FOREGROUND_SERVICE',
          'android.permission.FOREGROUND_SERVICE_DATA_SYNC',
        ]),
      );

      final application = playManifest.findAllElements('application').single;
      final removedServices = {
        for (final element in application.findElements('service'))
          if (element.getAttribute('node', namespace: _toolsNamespace) ==
              'remove')
            element.getAttribute('name', namespace: _androidNamespace),
      };

      expect(
        removedServices,
        containsAll(<String>[
          'com.baseflow.geolocator.GeolocatorLocationService',
          'androidx.work.impl.foreground.SystemForegroundService',
        ]),
      );
    });
  });
}
