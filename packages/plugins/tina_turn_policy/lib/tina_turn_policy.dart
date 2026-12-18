import 'package:tina_engine_2/tina_engine_2.dart';

import 'src/turn_policy.dart';

export 'src/turn_policy.dart';

/// Whether the turn policy ended this turn: a stop attributed to the
/// plugin and marked as its failure. For a status view or a caller that
/// has only the outcome.
bool endedByTurnPolicy(Outcome outcome) =>
    outcome.stopRequest?.pluginId == turnPolicyPluginId &&
    outcome.stopRequest?.failure == true;
