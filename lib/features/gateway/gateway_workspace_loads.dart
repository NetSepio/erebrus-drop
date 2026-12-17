/// The gateway lists that are fetched per workspace.
enum GatewayLoad { nodes, files }

/// Ties gateway node and file lists to the workspace they were fetched for.
///
/// Switching workspace (or account) starts a new generation. A load begun
/// earlier may still finish, but its result is dropped, and it no longer
/// blocks a load for the new workspace.
class GatewayWorkspaceLoads {
  int _generation = 0;
  final Map<GatewayLoad, int> _running = <GatewayLoad, int>{};

  /// Starts a new workspace; results of loads begun before now are stale.
  void switchWorkspace() => _generation++;

  /// A ticket for a [kind] load, or null when one is already running for the
  /// current workspace.
  int? begin(GatewayLoad kind) {
    if (_running[kind] == _generation) return null;
    _running[kind] = _generation;
    return _generation;
  }

  /// Whether a load holding [ticket] may still publish its result.
  bool isCurrent(int ticket) => ticket == _generation;

  /// Whether a [kind] load is running for the current workspace.
  bool isLoading(GatewayLoad kind) => _running[kind] == _generation;

  /// Ends the [kind] load holding [ticket]. A newer load is left running.
  void end(GatewayLoad kind, int ticket) {
    if (_running[kind] == ticket) _running.remove(kind);
  }
}
