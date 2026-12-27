/// Conversation reminders: the Host-wide catalog, filtered to the sessions a
/// task involves.
library;

import 'features_api.dart';
import 'session_api.dart';

extension SessionSchedulesApi on DshClient {
  Future<List<ScheduleTask>> sessionSchedules(String sessionId) async => [
    for (final task in await scheduleCatalog())
      if (task.active && task.involvedSessionIds.contains(sessionId)) task,
  ];
}
