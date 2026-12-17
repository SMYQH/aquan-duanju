import 'dart:ui' as ui;

import 'package:aquan_duanju/core/danmaku/danmaku_emoji.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final images = <String, DanmakuStickerImage>{};
  const stickerAssets = {
    '[鼓掌]': 'e017.webp',
    '[笑哭]': 'e068.webp',
    '[爽]': 'e134.webp',
  };

  setUpAll(() async {
    for (final entry in stickerAssets.entries) {
      final data = await rootBundle.load('assets/danmaku_emoji/${entry.value}');
      final codec = await ui.instantiateImageCodec(
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        targetWidth: 40,
      );
      final frame = await codec.getNextFrame();
      codec.dispose();
      images[entry.key] = await DanmakuStickerImage.fromImage(frame.image);
    }
  });

  tearDownAll(() {
    for (final sticker in images.values) {
      sticker.image.dispose();
    }
  });

  test('未就绪和未收录的短码保持原文', () {
    const text = '看第[3]集[爽][火星表情] ×2';
    final paragraph = layoutDanmakuParagraph(
      text,
      style: const TextStyle(fontSize: 16),
      stickerFor: (_) => null,
    );
    addTearDown(paragraph.dispose);
    expect(paragraph.text.text!.toPlainText(), text);
    expect(paragraph.stickers, isEmpty);
  });

  test('不同字号下表情和文字共用行中线，按原比例绘制', () {
    for (final size in [12.0, 16.0, 28.0]) {
      final paragraph = layoutDanmakuParagraph(
        '好看[鼓掌]太爽了[爽][笑哭] ×3',
        style: TextStyle(fontSize: size),
        strokeStyle: TextStyle(fontSize: size, foreground: ui.Paint()),
        stickerFor: (tag) => images[tag],
      );
      addTearDown(paragraph.dispose);
      final line = paragraph.text.computeLineMetrics().single;
      final middle = line.baseline + (line.descent - line.ascent) / 2;
      final placements = paragraph.stickers;
      final strokeBoxes = paragraph.stroke!.inlinePlaceholderBoxes!;
      final boxes = paragraph.text.inlinePlaceholderBoxes!;
      expect(placements.map((item) => item.sticker), [
        images['[鼓掌]'],
        images['[爽]'],
        images['[笑哭]'],
      ]);
      expect(paragraph.stroke!.width, paragraph.text.width);
      for (var i = 0; i < placements.length; i++) {
        final placement = placements[i];
        expect(placement.rect.center.dy, closeTo(middle, 0.5));
        expect(
          placement.rect.width / placement.rect.height,
          closeTo(
            placement.sticker.source.width / placement.sticker.source.height,
            0.001,
          ),
        );
        expect(
          placement.rect.height,
          inInclusiveRange(size, size * 1.12 + 0.001),
        );
        expect(strokeBoxes[i].toRect(), boxes[i].toRect());
        expect(placement.rect.left, greaterThan(boxes[i].left));
        expect(placement.rect.right, lessThan(boxes[i].right));
        if (i > 0) {
          expect(
            placement.rect.left,
            greaterThan(placements[i - 1].rect.right),
          );
        }
      }
      expect(placements.last.rect.width, greaterThan(placements[1].rect.width));
      expect(paragraph.text.text!.toPlainText(), endsWith(' ×3'));
    }
  });

  test('纯表情弹幕也以同字号的文字行高定位', () {
    const style = TextStyle(fontSize: 16);
    final reference = layoutDanmakuParagraph('好看', style: style);
    final paragraph = layoutDanmakuParagraph(
      '[鼓掌][笑哭]',
      style: style,
      stickerFor: (tag) => images[tag],
    );
    addTearDown(reference.dispose);
    addTearDown(paragraph.dispose);
    expect(paragraph.stickers, hasLength(2));
    expect(paragraph.text.height, closeTo(reference.text.height, 1));
    expect(paragraph.stickers.first.rect.center.dy, greaterThan(5));
  });

  test('图片预处理去掉明显透明留边', () async {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawRect(
      const ui.Rect.fromLTWH(8, 10, 20, 9),
      ui.Paint()..color = const ui.Color(0xFFFFAA00),
    );
    final picture = recorder.endRecording();
    final image = await picture.toImage(40, 40);
    picture.dispose();
    addTearDown(image.dispose);

    final sticker = await DanmakuStickerImage.fromImage(image);

    expect(sticker.source, const ui.Rect.fromLTRB(7, 9, 29, 20));
  });

  test('别名与官方短码都识别', () {
    final registry = DanmakuEmojiRegistry.instance;
    expect(registry.canonicalOf('[爽]'), '[好开心]');
    expect(registry.isKnown('[爽]'), isTrue);
    expect(registry.isKnown('[鼓掌]'), isTrue);
    expect(registry.isKnown('[火星表情]'), isFalse);
  });
}
