#pragma once

#include <functional>
#include <string>

#include "value.h"

namespace crewd {

// Sends one CBOR request frame to crewd and reads one reply frame.
using DaemonRequestFn = std::function<bool(const Value &request, Value *reply)>;

// Processes a single JSON-RPC 2.0 MCP message. Returns true and populates
// `*reply` when a response must be sent; returns false for notifications.
bool handleMcpRequest(const Value &request, const DaemonRequestFn &daemonRequest, Value *reply);

// Runs the stdio MCP server (`crewd --mcp`), speaking newline-delimited
// JSON-RPC 2.0 on stdin/stdout and forwarding Crew fleet tools to `socketPath`.
int runMcpServer(const std::string &socketPath);

} // namespace crewd
