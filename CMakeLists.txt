cmake_minimum_required(VERSION 3.21)
project(crew VERSION 0.4.0 LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

# A server that only runs agents for windows elsewhere needs just crewd:
# `cmake -DCREW_DAEMON_ONLY=ON` builds it alone. It needs nothing but a C++
# compiler; a window can also install it there by itself (see bin/build-crewd).
option(CREW_DAEMON_ONLY "Build only crewd, for a computer that runs agents for Crew windows elsewhere" OFF)
set(CREW_BUILD_NUMBER "0" CACHE STRING "Monotonic CI build number (0 for local builds)")
set(CREW_BUILD_CHANNEL "stable" CACHE STRING "Build release channel (stable or edge)")
set(CREW_GIT_SHA "" CACHE STRING "Short git commit SHA baked into the binary")
if(NOT CREW_GIT_SHA)
  execute_process(
    COMMAND git rev-parse --short=7 HEAD
    WORKING_DIRECTORY ${CMAKE_SOURCE_DIR}
    OUTPUT_VARIABLE CREW_GIT_SHA
    OUTPUT_STRIP_TRAILING_WHITESPACE
    ERROR_QUIET)
endif()
string(TIMESTAMP CREW_BUILD_DATE "%Y-%m-%dT%H:%M:%SZ" UTC)

# libvterm, as released (3rdparty/libvterm), so crewd and the window agree on
# its cells and neither needs it installed.
file(GLOB vterm_sources CONFIGURE_DEPENDS 3rdparty/libvterm/src/*.c)
add_library(vterm STATIC ${vterm_sources})
set_target_properties(vterm PROPERTIES C_STANDARD 99 POSITION_INDEPENDENT_CODE ON)
target_include_directories(vterm PUBLIC 3rdparty/libvterm/include)
target_compile_options(vterm PRIVATE -w)

# crewd: the agents' terminals, in plain C++. The window shares only its
# protocol.h, and links the rest for look mode and the tests.
set(crewd_sources
  crewd/actions.cpp crewd/actions.h
  crewd/config.cpp crewd/config.h
  crewd/daemon.cpp crewd/daemon.h
  crewd/inspector.cpp crewd/inspector.h
  crewd/loop.cpp crewd/loop.h
  crewd/mcp.cpp crewd/mcp.h
  crewd/messages.cpp crewd/stream.cpp
  crewd/supervisor_agent.cpp crewd/supervisor_agent.h
  crewd/observer.cpp crewd/observer.h
  crewd/protocol.h
  crewd/rows.cpp crewd/rows.h
  crewd/system.cpp crewd/system.h
  crewd/terminal.cpp crewd/terminal.h
  crewd/transcript.cpp crewd/transcript.h
  crewd/value.cpp crewd/value.h)
add_library(crewd_core STATIC ${crewd_sources})
target_include_directories(crewd_core PUBLIC crewd)
target_link_libraries(crewd_core PUBLIC vterm)
# forkpty is in libutil on Linux, and in the C library on macOS.
if(NOT APPLE)
  target_link_libraries(crewd_core PUBLIC util)
endif()
target_compile_options(crewd_core PRIVATE -Wall -Wextra)

add_executable(crewd crewd/main.cpp)
target_link_libraries(crewd PRIVATE crewd_core)
target_compile_options(crewd PRIVATE -Wall -Wextra)

include(GNUInstallDirs)
# On macOS the window carries crewd inside Crew.app instead.
if(NOT APPLE OR CREW_DAEMON_ONLY)
  install(TARGETS crewd RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR})
endif()

if(CREW_DAEMON_ONLY)
  return()
endif()

set(CMAKE_AUTOMOC ON)
set(CMAKE_AUTORCC ON)
find_package(Qt6 REQUIRED COMPONENTS Core Gui Network Qml Quick QuickControls2 Test WebSockets Multimedia)
find_package(ZLIB REQUIRED)
find_package(Threads REQUIRED)

option(CREW_TINYASR "Build and link the vendored TinyASR on-device speech recognition library" ON)
set(CREW_HAS_TINYASR 0)
if(CREW_TINYASR)
  find_program(CARGO_EXECUTABLE cargo HINTS "$ENV{HOME}/.cargo/bin")
  if(CARGO_EXECUTABLE)
    set(TINYASR_TARGET_DIR "${CMAKE_BINARY_DIR}/tinyasr-target")
    set(TINYASR_LIB "${TINYASR_TARGET_DIR}/release/libtinyasr.a")
    file(GLOB_RECURSE tinyasr_sources CONFIGURE_DEPENDS
      ${CMAKE_SOURCE_DIR}/3rdparty/tinyasr/Cargo.toml
      ${CMAKE_SOURCE_DIR}/3rdparty/tinyasr/src/*.rs
      ${CMAKE_SOURCE_DIR}/3rdparty/tinyasr/include/*.h)
    add_custom_command(
      OUTPUT ${TINYASR_LIB}
      COMMAND ${CARGO_EXECUTABLE} build --release --features c-api
        --manifest-path ${CMAKE_SOURCE_DIR}/3rdparty/tinyasr/Cargo.toml
        --target-dir ${TINYASR_TARGET_DIR}
      DEPENDS ${tinyasr_sources}
      COMMENT "Building TinyASR on-device speech recognizer")
    add_custom_target(tinyasr_build DEPENDS ${TINYASR_LIB})
    add_library(tinyasr STATIC IMPORTED GLOBAL)
    set_target_properties(tinyasr PROPERTIES
      IMPORTED_LOCATION ${TINYASR_LIB}
      INTERFACE_INCLUDE_DIRECTORIES ${CMAKE_SOURCE_DIR}/3rdparty/tinyasr/include)
    add_dependencies(tinyasr tinyasr_build)
    set(CREW_HAS_TINYASR 1)
  else()
    message(WARNING "cargo not found; building Crew without on-device TinyASR support")
  endif()
endif()

option(CREW_KOKORO_TTS "Fetch and link sherpa-onnx static libraries for on-device Kokoro-82M TTS" ON)
set(CREW_HAS_KOKORO_TTS 0)
set(SHERPA_ONNX_DIR "${CMAKE_BINARY_DIR}/sherpa-onnx" CACHE PATH "Directory containing sherpa-onnx lib/*.a")
if(CREW_KOKORO_TTS)
  if(NOT EXISTS "${SHERPA_ONNX_DIR}/lib/libsherpa-onnx-c-api.a")
    find_program(BASH_EXECUTABLE bash)
    if(BASH_EXECUTABLE)
      execute_process(
        COMMAND ${BASH_EXECUTABLE} "${CMAKE_SOURCE_DIR}/bin/fetch-sherpa-onnx" --desktop "${SHERPA_ONNX_DIR}"
        RESULT_VARIABLE sherpa_fetch_rc)
      if(NOT sherpa_fetch_rc EQUAL 0)
        message(WARNING "bin/fetch-sherpa-onnx failed (${sherpa_fetch_rc}); building without on-device Kokoro TTS")
      endif()
    endif()
  endif()
  if(EXISTS "${SHERPA_ONNX_DIR}/lib/libsherpa-onnx-c-api.a" AND EXISTS "${SHERPA_ONNX_DIR}/lib/libonnxruntime.a")
    set(SHERPA_ONNX_LIBS
      "${SHERPA_ONNX_DIR}/lib/libsherpa-onnx-c-api.a"
      "${SHERPA_ONNX_DIR}/lib/libsherpa-onnx-core.a"
      "${SHERPA_ONNX_DIR}/lib/libsherpa-onnx-kaldifst-core.a"
      "${SHERPA_ONNX_DIR}/lib/libsherpa-onnx-fstfar.a"
      "${SHERPA_ONNX_DIR}/lib/libsherpa-onnx-fstlookahead.a"
      "${SHERPA_ONNX_DIR}/lib/libsherpa-onnx-fstngram.a"
      "${SHERPA_ONNX_DIR}/lib/libsherpa-onnx-fst.a"
      "${SHERPA_ONNX_DIR}/lib/libkaldi-decoder-core.a"
      "${SHERPA_ONNX_DIR}/lib/libkaldi-native-fbank-core.a"
      "${SHERPA_ONNX_DIR}/lib/libkaldi-native-io-core.a"
      "${SHERPA_ONNX_DIR}/lib/libkaldi-hmm-gmm-core.a"
      "${SHERPA_ONNX_DIR}/lib/libkissfft-float.a"
      "${SHERPA_ONNX_DIR}/lib/libssentencepiece_core.a"
      "${SHERPA_ONNX_DIR}/lib/libutf8proc.a"
      "${SHERPA_ONNX_DIR}/lib/libonnxruntime.a")
    set(CREW_HAS_KOKORO_TTS 1)
  endif()
endif()

# Everything else but main.cpp is the window's, shared by the app and the
# tests, so each source compiles once and a new file in src/ needs no line
# here.
file(GLOB crew_sources CONFIGURE_DEPENDS src/*.cpp src/*.h)
list(REMOVE_ITEM crew_sources ${CMAKE_SOURCE_DIR}/src/main.cpp)
if(APPLE)
  enable_language(OBJCXX)
  list(REMOVE_ITEM crew_sources ${CMAKE_SOURCE_DIR}/src/macbridge_stub.cpp)
  list(APPEND crew_sources ${CMAKE_SOURCE_DIR}/src/macbridge.mm)
  set_source_files_properties(${CMAKE_SOURCE_DIR}/src/macbridge.mm PROPERTIES COMPILE_OPTIONS "-fobjc-arc")
endif()
add_library(crew_core STATIC ${crew_sources})
target_include_directories(crew_core PUBLIC src)
target_link_libraries(crew_core PUBLIC
  crewd_core Qt6::Core Qt6::Gui Qt6::Network Qt6::Qml Qt6::Quick Qt6::QuickControls2
  Qt6::WebSockets Qt6::Multimedia ZLIB::ZLIB Threads::Threads ${CMAKE_DL_LIBS})
if(CREW_HAS_TINYASR)
  add_dependencies(crew_core tinyasr_build)
  target_link_libraries(crew_core PUBLIC tinyasr)
  if(NOT APPLE)
    target_link_libraries(crew_core PUBLIC m)
  endif()
endif()
if(CREW_HAS_KOKORO_TTS)
  target_include_directories(crew_core PUBLIC ${CMAKE_SOURCE_DIR}/3rdparty/sherpa-onnx/include)
  if(APPLE)
    target_link_libraries(crew_core PUBLIC ${SHERPA_ONNX_LIBS} "-framework Accelerate")
  else()
    target_link_libraries(crew_core PUBLIC -Wl,--start-group ${SHERPA_ONNX_LIBS} -Wl,--end-group m)
  endif()
endif()
if(APPLE)
  target_link_libraries(crew_core PUBLIC "-framework AppKit" "-framework Foundation" "-framework UserNotifications")
endif()
target_compile_definitions(crew_core PUBLIC
  CREW_VERSION="${CMAKE_PROJECT_VERSION}"
  CREW_GIT_SHA="${CREW_GIT_SHA}"
  CREW_BUILD_NUMBER=${CREW_BUILD_NUMBER}
  CREW_BUILD_CHANNEL="${CREW_BUILD_CHANNEL}"
  CREW_BUILD_DATE="${CREW_BUILD_DATE}"
  CREW_HAS_TINYASR=${CREW_HAS_TINYASR}
  CREW_HAS_KOKORO_TTS=${CREW_HAS_KOKORO_TTS})
target_compile_options(crew_core PRIVATE -Wall -Wextra)

# What the window installs crewd from on a computer it reaches over ssh:
# ready-built crewd binaries, when bin/build-crewd has made them in dist/,
# and crewd's source, to build it there when none of them runs there. The
# window unpacks it there and runs crewd/install.sh from it.
file(GLOB crewd_binaries CONFIGURE_DEPENDS RELATIVE ${CMAKE_SOURCE_DIR} ${CMAKE_SOURCE_DIR}/dist/crewd-*-*)
file(GLOB crewd_bundled_source RELATIVE ${CMAKE_SOURCE_DIR} CONFIGURE_DEPENDS
  ${CMAKE_SOURCE_DIR}/crewd/*.cpp ${CMAKE_SOURCE_DIR}/crewd/*.h
  ${CMAKE_SOURCE_DIR}/3rdparty/libvterm/include/*.h
  ${CMAKE_SOURCE_DIR}/3rdparty/libvterm/src/*.c ${CMAKE_SOURCE_DIR}/3rdparty/libvterm/src/*.h
  ${CMAKE_SOURCE_DIR}/3rdparty/libvterm/src/*.inc ${CMAKE_SOURCE_DIR}/3rdparty/libvterm/src/encoding/*.inc)
set(crewd_bundle_files LICENSE 3rdparty/libvterm/LICENSE crewd/install.sh ${crewd_bundled_source} ${crewd_binaries})
set(crewd_bundle_depends)
foreach(file ${crewd_bundle_files})
  list(APPEND crewd_bundle_depends ${CMAKE_SOURCE_DIR}/${file})
endforeach()
add_custom_command(
  OUTPUT ${CMAKE_BINARY_DIR}/crewd-bundle.tar.gz
  COMMAND ${CMAKE_COMMAND} -E tar czf ${CMAKE_BINARY_DIR}/crewd-bundle.tar.gz ${crewd_bundle_files}
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR}
  DEPENDS ${crewd_bundle_depends}
  COMMENT "Packing crewd for other computers")
set_source_files_properties(${CMAKE_BINARY_DIR}/crewd-bundle.tar.gz PROPERTIES QT_RESOURCE_ALIAS crewd-bundle.tar.gz)
# One target makes it, so the app and the tests don't both pack it at once.
add_custom_target(crewd_bundle DEPENDS ${CMAKE_BINARY_DIR}/crewd-bundle.tar.gz)
function(add_crewd_bundle target)
  add_dependencies(${target} crewd_bundle)
  qt_add_resources(${target} crewd_bundle PREFIX "/" FILES ${CMAKE_BINARY_DIR}/crewd-bundle.tar.gz)
endfunction()

add_executable(crew src/main.cpp src/resources.qrc)
target_link_libraries(crew PRIVATE crew_core)
add_crewd_bundle(crew)

# On macOS the window is Crew.app, with crewd inside it beside the window's
# own program (Contents/MacOS), where the window looks for it first.
if(APPLE)
  if(CREW_BUILD_NUMBER AND NOT CREW_BUILD_NUMBER STREQUAL "0")
    set(CREW_BUNDLE_VERSION "${CREW_BUILD_NUMBER}")
  else()
    set(CREW_BUNDLE_VERSION "${CMAKE_PROJECT_VERSION}")
  endif()
  set_target_properties(crew PROPERTIES
    MACOSX_BUNDLE ON
    OUTPUT_NAME Crew
    MACOSX_BUNDLE_INFO_PLIST ${CMAKE_SOURCE_DIR}/share/Info.plist.in
    MACOSX_BUNDLE_BUNDLE_NAME Crew
    MACOSX_BUNDLE_GUI_IDENTIFIER com.hudack.crew.mac
    MACOSX_BUNDLE_ICON_FILE crew.icns
    MACOSX_BUNDLE_BUNDLE_VERSION ${CREW_BUNDLE_VERSION}
    MACOSX_BUNDLE_SHORT_VERSION_STRING ${CMAKE_PROJECT_VERSION})
  # Qt asks macOS for the microphone through a permission plugin that only
  # qt_add_executable links by itself (it reads the usage descriptions in
  # Info.plist). crew is a plain add_executable, so without this Qt answers
  # "denied" at once and macOS never shows its prompt. The plugin comes in two
  # halves: importing it links the one that checks, and the property, which
  # says Info.plist has the usage description, links the one that asks.
  qt_import_plugins(crew INCLUDE Qt6::QDarwinMicrophonePermissionPlugin)
  set_target_properties(crew PROPERTIES _qt_has_QDarwinMicrophonePermissionPlugin_usage_description TRUE)
  target_sources(crew PRIVATE share/crew.icns)
  set_source_files_properties(share/crew.icns PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
  add_dependencies(crew crewd)
  add_custom_command(TARGET crew POST_BUILD
    COMMAND ${CMAKE_COMMAND} -E copy $<TARGET_FILE:crewd> $<TARGET_FILE_DIR:crew>/crewd
    COMMENT "Putting crewd in Crew.app")
endif()

# The tests load the real Main.qml, so they carry the resources too, and run
# the real crewd for what goes through --stdio.
enable_testing()
add_executable(agy_delivery_test tests/agy_delivery.cpp)
target_link_libraries(agy_delivery_test PRIVATE crewd_core)
add_test(NAME agy_delivery COMMAND agy_delivery_test)

add_executable(crew_tests tests/crew_tests.cpp src/resources.qrc)
target_link_libraries(crew_tests PRIVATE crew_core Qt6::Test)
add_crewd_bundle(crew_tests)
target_compile_definitions(crew_tests PRIVATE CREWD_PROGRAM="$<TARGET_FILE:crewd>"
  CREW_SOURCE_DIR="${CMAKE_SOURCE_DIR}")
add_dependencies(crew_tests crewd)
add_test(NAME crew_tests COMMAND crew_tests)
set_tests_properties(crew_tests PROPERTIES ENVIRONMENT QT_QPA_PLATFORM=offscreen)

# `cmake --install build --prefix ~/.local` puts the app in the launcher
# before it is packaged; a package installs the same files under /usr.
if(APPLE)
  # `cmake --install build --prefix ~/Applications` (or /Applications) puts
  # Crew.app there; bin/package-macos makes it self-contained with
  # macdeployqt, for a computer without Qt.
  install(TARGETS crew BUNDLE DESTINATION .)
  # So macOS remembers what it was allowed from one build to the next.
  install(CODE "execute_process(COMMAND \"${CMAKE_SOURCE_DIR}/bin/sign-macos\"
    \"\$ENV{DESTDIR}\${CMAKE_INSTALL_PREFIX}/Crew.app\" COMMAND_ERROR_IS_FATAL ANY)")
  return()
endif()
install(TARGETS crew RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR})
install(FILES share/crew.desktop DESTINATION ${CMAKE_INSTALL_DATADIR}/applications)
install(FILES share/crew.svg DESTINATION ${CMAKE_INSTALL_DATADIR}/icons/hicolor/scalable/apps)
install(FILES share/agent-skills/crew/SKILL.md DESTINATION ${CMAKE_INSTALL_DATADIR}/crew/agent-skills/crew)
install(FILES LICENSE DESTINATION ${CMAKE_INSTALL_DATADIR}/licenses/crew)
