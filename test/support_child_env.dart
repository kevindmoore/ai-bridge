// Prints the variable names the bridge would pass to Claude Code, so a test
// can run it with hostile API variables set in its own environment.
import 'dart:convert';

import 'package:ai_bridge/bridge.dart';

void main() => print(jsonEncode(childEnvironment('probe').keys.toList()));
