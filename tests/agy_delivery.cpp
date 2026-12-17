#include "terminal.h"

#include <chrono>
#include <cstdio>
#include <thread>

using namespace std::chrono_literals;

int main() {
    crewd::Terminal term("test", "agy", "/tmp");
    term.setSkipPermissions(true);
    term.setCommand({"/bin/sh", "-c", "stty raw -echo; printf 'ready'; cat"});
    term.attach(8, 48);
    const auto waitFor = [&](const std::string &word) {
        const auto limit = std::chrono::steady_clock::now() + 3s;
        while (std::chrono::steady_clock::now() < limit) {
            crewd::Loop::instance().runOnce(10);
            if (term.text(0, 0, 7, 47).find(word) != std::string::npos)
                return true;
        }
        return false;
    };
    if (!waitFor("ready"))
        return 1;

    std::string rule;
    for (int i = 0; i < term.cols(); ++i)
        rule += "─";
    const auto draw = [&](const std::string &input) {
        term.feed("\033[2J\033[5;1H" + rule + "\r\n> " + input + "\r\n" + rule +
                  "\r\nGemini\033]7501;state=idle\007");
    };
    const std::string line = "[Crew] Message from Supervisor: hello";
    term.character('x', VTERM_MOD_NONE);
    if (!waitFor("x"))
        return 2;
    draw("x");
    std::this_thread::sleep_for(500ms);
    if (term.sendMessage(line))
        return 3;

    // Erasing the last character leaves no Enter event to clear the draft flag.
    term.key(VTERM_KEY_BACKSPACE, VTERM_MOD_NONE);
    draw("");
    if (term.sendMessage(line))
        return 4;
    std::this_thread::sleep_for(500ms);
    term.feed("\033]7501;state=working\007");
    if (term.sendMessage(line))
        return 5;
    term.feed("\033]7501;state=idle\007");
    if (!term.sendMessage(line)) {
        std::fprintf(stderr, "Empty idle agy prompt still blocks delivery\n");
        return 6;
    }
    return waitFor("hello") ? 0 : 7;
}
