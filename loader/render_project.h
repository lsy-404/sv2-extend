#pragma once

#ifdef _WIN32
#include "windows/vendor/json.hpp"
nlohmann::json loader_render_project(const nlohmann::json &arguments);
#else
#include <stddef.h>
extern "C" void loader_render_project(const char *arguments, void (*complete)(const char *, size_t, void *), void *context);
#endif
