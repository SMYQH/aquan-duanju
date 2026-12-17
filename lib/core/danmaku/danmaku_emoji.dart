import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart'
    show
        InlineSpan,
        PlaceholderDimensions,
        SizedBox,
        TextPainter,
        TextSpan,
        TextStyle,
        WidgetSpan;

import 'danmaku_emoji_catalog.dart';

/// 弹幕表情短码：内置图片 + 红果别名 + 按需解码缓存。
///
/// 资源随 exe 打包，绘制期同步取图；网络不可用时行为完全一致。
/// 参考 MyDouyin/internal/app/{danmaku.go,ui.go} 的图文混排模型：
/// 短码 → 对象占位 → 一次性排版 → 逐帧只贴图。
class DanmakuEmojiRegistry {
  DanmakuEmojiRegistry._();

  static final DanmakuEmojiRegistry instance = DanmakuEmojiRegistry._();

  final Map<String, DanmakuStickerImage> _images = {};
  final Set<String> _missing = <String>{};
  final Set<String> _inflight = <String>{};
  bool _loading = false;

  /// 图片就绪后通知 painter 重建排版缓存（首帧先文字、随后贴图）。
  final ValueNotifier<int> changed = ValueNotifier<int>(0);

  @visibleForTesting
  int get debugLoadedCount => _images.length;

  @visibleForTesting
  int get debugFailedCount => _missing.length;

  /// 红果 / 番茄短码 → 抖音官方短码（别名表未命中则原样）。
  String canonicalOf(String tag) => kDanmakuEmojiAliases[tag] ?? tag;

  /// 该短码（含别名）是否有内置图片。
  bool isKnown(String tag) => kDanmakuEmojiAssets.containsKey(canonicalOf(tag));

  /// 绘制期同步取图；未加载 / 解码失败返回 null，调用方按文字降级。
  DanmakuStickerImage? imageFor(String tag) => _images[canonicalOf(tag)];

  /// 启动预加载全部内置表情（小尺寸解码，约 2MB 显存）。
  /// 幂等；失败项静默跳过，绝不阻塞启动。
  Future<void> preloadAll() async {
    if (_loading || _images.isNotEmpty) return;
    _loading = true;
    try {
      // 分批解码：一次性并发 214 张会把图片解码队列压垮（实测测试环境挂起）。
      final List<String> tags = kDanmakuEmojiAssets.keys.toList();
      const int batch = 16;
      for (var i = 0; i < tags.length; i += batch) {
        final int end = i + batch < tags.length ? i + batch : tags.length;
        await Future.wait<void>(tags.sublist(i, end).map(_load));
      }
    } catch (_) {
      // 单个资源失败已在 _load 内吞掉；这里只兜住意外异常。
    } finally {
      _loading = false;
      changed.value++;
    }
  }

  /// 供弹幕层调用；不等待完成（首次进播放器时通常已就绪）。
  void ensureLoaded() {
    if (_loading || _images.isNotEmpty) return;
    preloadAll();
  }

  Future<void> _load(String tag) async {
    final String canonical = canonicalOf(tag);
    if (_images.containsKey(canonical) ||
        _missing.contains(canonical) ||
        !_inflight.add(canonical)) {
      return;
    }
    final String? asset = kDanmakuEmojiAssets[canonical];
    if (asset == null) {
      _missing.add(canonical);
      _inflight.remove(canonical);
      return;
    }
    try {
      final ByteData data = await rootBundle.load(
        'assets/danmaku_emoji/$asset',
      );
      final ui.Codec codec = await ui.instantiateImageCodec(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        targetWidth: 40,
      );
      final ui.Image image;
      try {
        image = (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
      _images[canonical] = await DanmakuStickerImage.fromImage(image);
    } catch (_) {
      // 资源缺失 / 解码失败：该短码永久退化为文字，不影响其它表情。
      _missing.add(canonical);
    } finally {
      _inflight.remove(canonical);
    }
  }
}

/// 表情的可见区域在解码阶段计算，滚动期间直接取用。
class DanmakuStickerImage {
  const DanmakuStickerImage(this.image, this.source);

  final ui.Image image;
  final ui.Rect source;

  static Future<DanmakuStickerImage> fromImage(ui.Image image) async {
    final width = image.width;
    final height = image.height;
    final full = ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble());
    try {
      final rgba = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (rgba == null) return DanmakuStickerImage(image, full);
      var left = width;
      var top = height;
      var right = 0;
      var bottom = 0;
      for (var y = 0; y < height; y++) {
        for (var x = 0; x < width; x++) {
          if (rgba.getUint8((y * width + x) * 4 + 3) < 16) continue;
          left = math.min(left, x);
          top = math.min(top, y);
          right = math.max(right, x + 1);
          bottom = math.max(bottom, y + 1);
        }
      }
      if (left >= right || top >= bottom) {
        return DanmakuStickerImage(image, full);
      }
      // 多留一个源像素，保留图案边缘的半透明抗锯齿。
      final source = ui.Rect.fromLTRB(
        math.max(0, left - 1).toDouble(),
        math.max(0, top - 1).toDouble(),
        math.min(width, right + 1).toDouble(),
        math.min(height, bottom + 1).toDouble(),
      );
      return DanmakuStickerImage(image, source);
    } catch (_) {
      // 平台读不出像素时仍可用原图排版。
      return DanmakuStickerImage(image, full);
    }
  }
}

typedef DanmakuStickerPlacement = ({DanmakuStickerImage sticker, ui.Rect rect});

class DanmakuParagraph {
  const DanmakuParagraph(this.text, this.stroke, this.stickers);

  final TextPainter text;
  final TextPainter? stroke;
  final List<DanmakuStickerPlacement> stickers;

  void dispose() {
    text.dispose();
    stroke?.dispose();
  }
}

final RegExp _tagPattern = RegExp(r'\[[^\[\]\r\n]{1,8}\]');
const _stickerPlaceholder = WidgetSpan(
  alignment: ui.PlaceholderAlignment.middle,
  child: SizedBox.shrink(),
);

/// 表情占位与文字由同一段落确定位置。原图未就绪时保留短码文字。
DanmakuParagraph layoutDanmakuParagraph(
  String text, {
  required TextStyle style,
  TextStyle? strokeStyle,
  DanmakuStickerImage? Function(String tag)? stickerFor,
}) {
  final lookup = stickerFor ?? DanmakuEmojiRegistry.instance.imageFor;
  final textSize = style.fontSize!;
  final spans = <InlineSpan>[];
  final dimensions = <PlaceholderDimensions>[];
  final images = <({DanmakuStickerImage sticker, ui.Size size})>[];
  var last = 0;
  for (final match in _tagPattern.allMatches(text)) {
    final sticker = lookup(match.group(0)!);
    if (sticker == null) continue;
    if (match.start > last) {
      spans.add(TextSpan(text: text.substring(last, match.start)));
    }
    final source = sticker.source;
    final scale = math.min(
      textSize * 1.12 / source.height,
      textSize * 1.42 / source.width,
    );
    final size = ui.Size(source.width * scale, source.height * scale);
    images.add((sticker: sticker, size: size));
    spans.add(_stickerPlaceholder);
    dimensions.add(
      PlaceholderDimensions(
        // 使用文字行中线，但图片不参与计算行高。
        size: ui.Size(size.width + textSize * 0.12, 1),
        alignment: ui.PlaceholderAlignment.middle,
      ),
    );
    last = match.end;
  }
  if (last < text.length) spans.add(TextSpan(text: text.substring(last)));

  TextPainter layout(TextStyle textStyle) {
    return TextPainter(
        text: images.isEmpty
            ? TextSpan(text: text, style: textStyle)
            : TextSpan(children: spans, style: textStyle),
        textDirection: ui.TextDirection.ltr,
      )
      ..setPlaceholderDimensions(dimensions)
      ..layout();
  }

  final painter = layout(style);
  final boxes = painter.inlinePlaceholderBoxes ?? const <ui.TextBox>[];
  return DanmakuParagraph(
    painter,
    strokeStyle == null ? null : layout(strokeStyle),
    [
      for (final (index, box) in boxes.indexed)
        (
          sticker: images[index].sticker,
          rect: ui.Rect.fromCenter(
            center: box.toRect().center,
            width: images[index].size.width,
            height: images[index].size.height,
          ),
        ),
    ],
  );
}
