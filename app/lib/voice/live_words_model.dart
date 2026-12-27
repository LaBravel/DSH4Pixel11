import 'package:flutter_riverpod/flutter_riverpod.dart';
// ProviderListenable is the type both a page's WidgetRef and a provider's Ref
// take; it is only exported from the misc library.
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;

import '../state/android_features.dart' show operatingSystemProvider;
import '../state/streaming_asr_model_state.dart';
import '../state/streaming_asr_state.dart';
import 'native_trial.dart';
import 'streaming_asr_model.dart';

/// What live words need from Riverpod: [read] to see the platform and the
/// model store, [listen] to hold a probe provider while it runs.
typedef LiveWordsRead = T Function<T>(ProviderListenable<T> provider);
typedef LiveWordsListen =
    ProviderSubscription<T> Function<T>(
      ProviderListenable<T> provider,
      void Function(T? previous, T next) listener,
    );

/// What live words run on here: HarmonyOS's own recognizer once its probe says
/// ready, the downloaded model elsewhere. Null when there is none; a failed
/// HarmonyOS probe throws, as the model store does.
Future<({StreamingAsrModel model, NativeTrial? trial})?> liveWordsModel(WidgetRef ref) =>
    liveWordsFrom(ref.read, ref.listenManual);

/// The same, for the app's own dictation controller (lib/state/voice_input.dart):
/// a [Ref] outlives the page that started listening.
Future<({StreamingAsrModel model, NativeTrial? trial})?> liveWordsModelOfRef(Ref ref) =>
    liveWordsFrom(ref.read, ref.listen);

Future<({StreamingAsrModel model, NativeTrial? trial})?> liveWordsFrom(
  LiveWordsRead read,
  LiveWordsListen listen,
) async {
  if (read(operatingSystemProvider) == 'ohos') {
    // The probe is autoDispose: held while it runs, re-asked next time.
    final probe = listen(ohosStreamingAsrReadyProvider, (_, _) {});
    try {
      final ready = await read(ohosStreamingAsrReadyProvider.future);
      return ready == SystemAsrReadiness.ready ? (model: const StreamingAsrModel.system(), trial: null) : null;
    } finally {
      probe.close();
    }
  }
  final models = await read(streamingAsrModelStoreProvider.future);
  final model = await models.installed();
  return model == null ? null : (model: model, trial: models.trial);
}
