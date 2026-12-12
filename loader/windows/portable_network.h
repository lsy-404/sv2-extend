#pragma once
#include <windows.h>
#include <shellapi.h>
#include <shlobj.h>
#include <sddl.h>
#include <filesystem>
#include <fstream>
#include <string>
#include <vector>
#include "plugin_storage.h"

namespace portable_network {
namespace fs = std::filesystem;

inline std::wstring current_sid() {
    HANDLE token = nullptr;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return {};
    DWORD size = 0;
    GetTokenInformation(token, TokenUser, nullptr, 0, &size);
    std::vector<BYTE> data(size);
    bool ok = size && GetTokenInformation(token, TokenUser, data.data(), size, &size);
    CloseHandle(token);
    LPWSTR sid = nullptr;
    if (!ok || !ConvertSidToStringSidW(reinterpret_cast<TOKEN_USER *>(data.data())->User.Sid, &sid)) return {};
    std::wstring value(sid);
    LocalFree(sid);
    return value;
}

inline bool matches_target(const fs::path &directory, const fs::path &profile) {
    std::wstring target = L"\ufeff" + (profile / L"runtime" / L"Synthesizer V Studio 2 Pro" / L"synthv-studio.exe").wstring();
    std::wstring actual(target.size(), L'\0');
    std::ifstream stream(directory / L"target.txt", std::ios::binary);
    return stream.read(reinterpret_cast<char *>(actual.data()), actual.size() * sizeof(wchar_t)) &&
        stream.peek() == EOF && CompareStringOrdinal(actual.data(), int(actual.size()), target.data(),
                                                    int(target.size()), TRUE) == CSTR_EQUAL;
}

inline bool prepare(const fs::path &profile, bool required) {
    wchar_t program_files[MAX_PATH], filename[32768];
    if (FAILED(SHGetFolderPathW(nullptr, CSIDL_PROGRAM_FILES, nullptr, SHGFP_TYPE_CURRENT, program_files))) return false;
    auto directory = fs::path(program_files) / L"SV2ExtendNetwork";
    std::error_code error;
    if (fs::is_regular_file(directory / L"network-helper.exe", error) &&
        fs::is_regular_file(directory / L"target.txt", error)) {
        if (matches_target(directory, profile)) return true;
        if (required) MessageBoxW(nullptr, L"网络助手已绑定其他宿主，无法为当前配置启用联网保护。", L"Extend Loader", MB_ICONERROR);
        return false;
    }
    constexpr auto preference = "network-setup-declined";
    size_t length = 0;
    if (!required && plugin_storage::read("opensv2.loader", preference, nullptr, &length) != LOADER_ERR_NOT_FOUND) return false;
    DWORD count = GetModuleFileNameW(nullptr, filename, DWORD(std::size(filename)));
    if (!count || count >= std::size(filename)) return false;
    auto tool = fs::path(filename).parent_path() / L"Network" / L"ExtendNetwork.exe";
    if (!fs::is_regular_file(tool, error)) return false;
    auto detail = required
        ? L"当前配置要求在启动前阻止宿主联网。启用联网控制需要管理员确认。现在启用吗？"
        : L"要启用宿主联网控制吗？系统会请求管理员确认，为受管宿主配置网络助手。选择“否”可直接启动。";
    if (MessageBoxW(nullptr, detail, L"Extend Loader", MB_YESNO | MB_ICONQUESTION) != IDYES) {
        const uint8_t declined = 1;
        if (!required) plugin_storage::write("opensv2.loader", preference, &declined, 1);
        return false;
    }
    auto sid = current_sid();
    if (sid.empty()) return false;
    auto arguments = L"/PROFILE=\"" + profile.wstring() + L"\" /SID=" + sid + L" /NORESTART";
    SHELLEXECUTEINFOW process{};
    process.cbSize = sizeof process;
    process.fMask = SEE_MASK_NOCLOSEPROCESS;
    process.lpVerb = L"runas";
    process.lpFile = tool.c_str();
    process.lpParameters = arguments.c_str();
    process.nShow = SW_SHOWNORMAL;
    if (!ShellExecuteExW(&process) || !process.hProcess) return false;
    DWORD status = 1;
    if (WaitForSingleObject(process.hProcess, INFINITE) == WAIT_OBJECT_0) GetExitCodeProcess(process.hProcess, &status);
    CloseHandle(process.hProcess);
    return status == 0 && fs::is_regular_file(directory / L"network-helper.exe", error) &&
        matches_target(directory, profile);
}
}
