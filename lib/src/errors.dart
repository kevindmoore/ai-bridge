/// An error reported back to the MCP client as a tool error result.
class ToolError implements Exception {
  ToolError(this.message, {this.data});
  final String message;
  final Map<String, Object?>? data;
  @override
  String toString() => message;
}
