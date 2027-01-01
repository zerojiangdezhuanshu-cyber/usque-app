import 'engine_client.dart';

/// Android-only build: the platform engine is always the MethodChannel
/// client. Desktop engine clients were removed; this stub keeps the
/// factory seam so callers do not change.
EngineClient createDefaultEngineClient() => MethodChannelEngineClient();
