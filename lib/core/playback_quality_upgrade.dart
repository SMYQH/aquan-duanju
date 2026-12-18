/// 播放中探测 v5 的可选清晰度。当前已播放的媒体保持在原档位。
library;

/// 已在 appchain 开播时，允许探测 v5 是否提供更多档位。
const Set<String> kDegradedPlaybackChannels = {'appchain'};

/// 自动升级探测退避（开播后第 1 轮；仍未升级再第 2 轮）。
///
/// 8s 覆盖「令牌/会话就绪慢」这一最大概率场景；30s 兜底网络抖动。
const List<Duration> kQualityUpgradeProbeDelays = [
  Duration(seconds: 8),
  Duration(seconds: 30),
];

/// 当前通道是否值得后台探测 v5 升级：仅明确的回退通道；v5* 是主通道无需
/// 探测，空串/app-sdk/本地档位语义不可靠不探测。
bool shouldProbeQualityUpgrade(String? channel) =>
    kDegradedPlaybackChannels.contains(channel?.trim());

/// 探测结果是否值得采纳：必须是 v5 通道，且档位集合（去重）严格多于当前。
/// 不比较具体档位名——不同通道的标签体系不同，数量增益即解锁了更多选择。
bool qualityUpgradeAdoptable({
  required List<String> currentLabels,
  required List<String> incomingLabels,
  required String? incomingChannel,
}) {
  if (incomingChannel == null || !incomingChannel.trim().startsWith('v5')) {
    return false;
  }
  return incomingLabels.toSet().length > currentLabels.toSet().length;
}
