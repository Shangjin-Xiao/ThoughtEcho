import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

/// 判断当前目标平台是否为桌面端（Windows / macOS / Linux）。
bool isDesktopTargetPlatform(TargetPlatform platform) {
  return platform == TargetPlatform.windows ||
      platform == TargetPlatform.macOS ||
      platform == TargetPlatform.linux;
}

/// 仅在桌面端包裹原生 [Scrollbar]，移动端保持原生无常显滚动条体验。
Widget wrapWithDesktopScrollbar(
  BuildContext context, {
  ScrollController? controller,
  bool? thumbVisibility,
  required Widget child,
}) {
  if (isDesktopTargetPlatform(Theme.of(context).platform)) {
    return Scrollbar(
      controller: controller,
      thumbVisibility: thumbVisibility,
      child: child,
    );
  }
  return child;
}

/// 全局自定义 [ScrollBehavior] 扩展。
///
/// 在默认 [MaterialScrollBehavior] 基础之上，将 [PointerDeviceKind.mouse]
/// 加入 [dragDevices]，允许桌面端（macOS/Windows/Linux）使用鼠标指针直接拖拽滚动列表或滚动条。
class AppScrollBehavior extends MaterialScrollBehavior {
  const AppScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.stylus,
        PointerDeviceKind.invertedStylus,
      };
}

/// 编辑器局部 [ScrollBehavior] 扩展。
///
/// 从 [dragDevices] 中移除 [PointerDeviceKind.mouse]，避免桌面端使用鼠标在富文本
/// 编辑器或文本输入框内拖拽选中文本、移动光标时手势被外层 [Scrollable] 抢占并触发页面意外滚动。
class EditorScrollBehavior extends MaterialScrollBehavior {
  const EditorScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => {
        PointerDeviceKind.touch,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.stylus,
        PointerDeviceKind.invertedStylus,
      };
}
