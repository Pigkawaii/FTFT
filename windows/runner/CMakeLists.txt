cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

add_executable(${BINARY_NAME} WIN32
  "flutter_window.cpp"
  "main.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

apply_standard_settings(${BINARY_NAME})

# Gỡ _HAS_EXCEPTIONS=0 và /WX để tương thích với C++/WinRT
get_target_property(RUNNER_DEFS ${BINARY_NAME} COMPILE_DEFINITIONS)
if(RUNNER_DEFS)
  list(REMOVE_ITEM RUNNER_DEFS "_HAS_EXCEPTIONS=0")
  set_target_properties(${BINARY_NAME} PROPERTIES COMPILE_DEFINITIONS "${RUNNER_DEFS}")
endif()

get_target_property(RUNNER_OPTS ${BINARY_NAME} COMPILE_OPTIONS)
if(RUNNER_OPTS)
  list(REMOVE_ITEM RUNNER_OPTS "/WX")
  set_target_properties(${BINARY_NAME} PROPERTIES COMPILE_OPTIONS "${RUNNER_OPTS}")
endif()

# Dùng C++20 để WinRT dùng <coroutine> chuẩn thay cho <experimental/coroutine>
target_compile_features(${BINARY_NAME} PRIVATE cxx_std_20)
target_compile_options(${BINARY_NAME} PRIVATE /permissive- /EHsc /bigobj)

target_compile_definitions(${BINARY_NAME} PRIVATE
  "FLUTTER_VERSION=\"${FLUTTER_VERSION}\""
  "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}"
  "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}"
  "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}"
  "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}"
  "NOMINMAX"
  "_SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS"
)

target_link_libraries(${BINARY_NAME} PRIVATE
  flutter
  flutter_wrapper_app
  "dwmapi.lib"
  "windowsapp.lib"
)
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

add_dependencies(${BINARY_NAME} flutter_assemble)