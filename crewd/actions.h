#pragma once

#include <string>

namespace crewd {

// True when a command or message sent to an agent looks destructive
// (rm -rf, git push --force, reset --hard, drop table, kubectl delete, etc.)
// and must always wait for explicit human confirmation.
bool isDestructiveCommand(const std::string &text);

} // namespace crewd
