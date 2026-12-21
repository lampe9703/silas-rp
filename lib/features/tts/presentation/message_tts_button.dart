import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../app_providers.dart';
import '../../../core/network/api_exception.dart';
import '../../../shared/widgets/app_widgets.dart';
import '../data/tts_service.dart';

/// 助手消息气泡下方的朗读按钮。
///
/// 第一次点：合成并写入持久缓存；之后点：直接播缓存，不再请求 TTS。
/// 播放/合成中再点一次 = 停止。
class MessageTtsButton extends ConsumerWidget {
  const MessageTtsButton({
    super.key,
    required this.cardId,
    required this.sessionId,
    required this.messageId,
    required this.text,
  });

  final String cardId;
  final String sessionId;
  final String messageId;
  final String text;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tts = ref.watch(ttsServiceProvider);
    final scheme = Theme.of(context).colorScheme;

    return ListenableBuilder(
      listenable: Listenable.merge([tts.status, tts.currentKey]),
      builder: (context, _) {
        final active = tts.currentKey.value == messageId &&
            tts.status.value != TtsPlaybackStatus.idle;
        final loading =
            active && tts.status.value == TtsPlaybackStatus.loading;
        final playing =
            active && tts.status.value == TtsPlaybackStatus.playing;
        final label = loading ? '生成语音…' : (playing ? '停止' : '朗读');
        return Padding(
          padding: const EdgeInsets.only(top: 4, left: 3),
          child: InkWell(
            borderRadius: BorderRadius.circular(20),
            onTap: () => _onTap(context, ref, tts, active),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: scheme.primary.withOpacity(0.10),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (loading)
                    SizedBox(
                      width: 12,
                      height: 12,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: scheme.primary,
                      ),
                    )
                  else
                    Icon(
                      playing
                          ? Icons.stop_circle_outlined
                          : Icons.volume_up_rounded,
                      size: 14,
                      color: scheme.primary,
                    ),
                  const SizedBox(width: 4),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 10.5,
                      height: 1.3,
                      color: scheme.primary,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _onTap(
    BuildContext context,
    WidgetRef ref,
    TtsService tts,
    bool active,
  ) async {
    if (active) {
      await tts.stop();
      return;
    }
    if (ref.read(settingsRepositoryProvider).ttsApiConfigs().isEmpty) {
      showToast(
        context,
        '还没有语音模型：请先在「设置 → API 配置」添加一条用途为语音模型的配置',
      );
      return;
    }
    try {
      await tts.speakMessage(
        cardId: cardId,
        sessionId: sessionId,
        messageId: messageId,
        rawText: text,
        key: messageId,
      );
    } on ApiException catch (e) {
      if (context.mounted) showToast(context, e.userMessage);
    } catch (e) {
      if (context.mounted) showToast(context, '朗读失败：$e');
    }
  }
}
