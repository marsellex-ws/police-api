#include <algorithm>
#include <cstdint>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <regex>
#include <sstream>
#include <string>
#include <vector>

#ifdef _WIN32
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <shlobj.h>
#include <winhttp.h>
#include <cstdio>
#include "tray.hpp"
#endif

namespace fs = std::filesystem;

std::string utf8(const std::string& line) {
#ifdef _WIN32
    if (line.empty() || MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, line.data(), static_cast<int>(line.size()), nullptr, 0))
        return line;
    const int size = MultiByteToWideChar(1251, 0, line.data(), static_cast<int>(line.size()), nullptr, 0);
    if (!size) return {};
    std::wstring wide(size, L'\0');
    MultiByteToWideChar(1251, 0, line.data(), static_cast<int>(line.size()), wide.data(), size);
    const int bytes = WideCharToMultiByte(CP_UTF8, 0, wide.data(), size, nullptr, 0, nullptr, nullptr);
    std::string result(bytes, '\0');
    WideCharToMultiByte(CP_UTF8, 0, wide.data(), size, result.data(), bytes, nullptr, nullptr);
    return result;
#else
    return line;
#endif
}

std::string escape(const std::string& value) {
    std::string result;
    for (unsigned char ch : value) {
        if (ch == '"' || ch == '\\') result += '\\';
        if (ch >= 32) result += static_cast<char>(ch);
    }
    return result;
}

std::string officialNews(std::string line, std::time_t now) {
    static const std::regex colors(R"(\{[a-zA-Z0-9]{3,8}\})");
    line = std::regex_replace(utf8(line), colors, "");
    if (line.starts_with("\xef\xbb\xbf")) line.erase(0, 3);
    if (line.ends_with('\r')) line.pop_back();
    if (line.size() < 12 || line.size() > 2700 || line[0] != '[' ||
        line[3] != ':' || line[6] != ':' || line[9] != ']') return {};
    const auto text = line.find_first_not_of(" \t", 10);
    if (text == std::string::npos || line.compare(text, std::string("[Гос.Новости Полиция ").size(), "[Гос.Новости Полиция ") != 0)
        return {};
    for (int i : {1, 2, 4, 5, 7, 8}) if (line[i] < '0' || line[i] > '9') return {};
    const int hour = std::stoi(line.substr(1, 2)), minute = std::stoi(line.substr(4, 2)), second = std::stoi(line.substr(7, 2));
    if (hour > 23 || minute > 59 || second > 59) return {};
    constexpr std::time_t offset = 3 * 3600, day = 86400;
    auto observed = ((now + offset) / day) * day - offset + hour * 3600 + minute * 60 + second;
    if (observed > now + 120) observed -= day;
    const auto utc = *std::gmtime(&observed);
    std::ostringstream result;
    result << "{\"line\":\"" << escape(line) << "\",\"at\":\"" << std::put_time(&utc, "%Y-%m-%dT%H:%M:%SZ") << "\"}";
    return result.str();
}

std::string batch(const std::vector<std::string>& rows) {
    std::string payload = "{\"lines\":[";
    bool first = true;
    for (const auto& row : rows) {
        if (!first) payload += ',';
        payload += row;
        first = false;
    }
    return payload + "]}";
}

int preview(const fs::path& path) {
    std::ifstream input(path, std::ios::binary);
    if (!input) return 1;
    std::string line;
    while (std::getline(input, line)) {
        const auto row = officialNews(line, std::time(nullptr));
        if (!row.empty()) std::cout << row << '\n';
    }
    return 0;
}

#ifdef _WIN32
struct InternetHandle {
    HINTERNET value;
    ~InternetHandle() { if (value) WinHttpCloseHandle(value); }
};

DWORD send(const std::string& payload, const std::string& key) {
    InternetHandle session{WinHttpOpen(L"Police Chief Collector/1.0", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, nullptr, nullptr, 0)};
    if (!session.value) return 0;
    WinHttpSetTimeouts(session.value, 5000, 5000, 5000, 35000);
    InternetHandle connection{WinHttpConnect(session.value, L"police-api-b2y4.onrender.com", INTERNET_DEFAULT_HTTPS_PORT, 0)};
    if (!connection.value) return 0;
    InternetHandle request{WinHttpOpenRequest(connection.value,L"POST",L"/api/portal/chiefs/collector",
        nullptr,WINHTTP_NO_REFERER,WINHTTP_DEFAULT_ACCEPT_TYPES,WINHTTP_FLAG_SECURE)};
    if (!request.value) return 0;
    DWORD noRedirect = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
    WinHttpSetOption(request.value,WINHTTP_OPTION_REDIRECT_POLICY,&noRedirect,sizeof(noRedirect));
    const auto headers = L"Content-Type: application/json\r\nAuthorization: Bearer " + std::wstring(key.begin(),key.end());
    if (!WinHttpSendRequest(request.value,headers.c_str(),static_cast<DWORD>(-1),
        const_cast<char*>(payload.data()),static_cast<DWORD>(payload.size()),static_cast<DWORD>(payload.size()),0)
        || !WinHttpReceiveResponse(request.value,nullptr)) return 0;
    DWORD status = 0, size = sizeof(status);
    if (!WinHttpQueryHeaders(request.value,WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
        WINHTTP_HEADER_NAME_BY_INDEX,&status,&size,WINHTTP_NO_HEADER_INDEX)) return 0;
    return status;
}

fs::path knownFolder(const KNOWNFOLDERID& id) {
    PWSTR folder = nullptr;
    if (FAILED(SHGetKnownFolderPath(id,0,nullptr,&folder))) return {};
    const fs::path result{folder};
    CoTaskMemFree(folder);
    return result;
}

std::string anchor(std::ifstream& log,std::uintmax_t offset) {
    const auto count = static_cast<std::streamsize>(std::min<std::uintmax_t>(offset,96));
    log.clear();
    log.seekg(static_cast<std::streamoff>(offset-count));
    std::string data(static_cast<std::size_t>(count),'\0');
    if (count && !log.read(data.data(),count)) return "-";
    if (!count) return "-";
    std::uint64_t digest = 14695981039346656037ull;
    for (unsigned char ch : data) digest = (digest ^ ch) * 1099511628211ull;
    std::ostringstream result;
    result << std::hex << digest;
    return result.str();
}

int follow(const fs::path& path,const fs::path& folder,const std::string& key,const TrayWindow& tray) {
    const auto state = folder / L"chatlog.position";
    const auto stage = folder / L"chatlog.position.tmp";
    std::uintmax_t offset = 0;
    std::time_t saved = 0;
    std::string previous;
    std::ifstream checkpoint(state);
    bool initialized = static_cast<bool>(checkpoint >> offset >> saved >> previous);
    checkpoint.close();
    bool waiting = false;
    tray.report(L"Сбор полицейских госновостей запущен.");
    while (!tray.stopping()) {
        std::error_code error;
        const auto size = fs::file_size(path,error);
        std::ifstream log(path,std::ios::binary);
        if (!log || error) {
            if (!waiting) tray.report(L"Ожидаю чатлог. Запустите SA-MP или перетащите chatlog.txt на программу.");
            waiting = true;
            tray.wait(3000);
            continue;
        }
        if (waiting) tray.report(L"Чатлог найден. Сбор госновостей запущен.");
        waiting = false;
        const auto now = std::time(nullptr);
        bool reset = false;
        if (!initialized || now-saved>23*3600) {
            reset = true;
            offset = size;
            previous = anchor(log,offset);
            saved = now;
            initialized = true;
        } else if (offset>size || (offset && anchor(log,offset)!=previous)) {
            reset = true;
            offset = 0;
            previous = "-";
        }
        log.clear();
        log.seekg(static_cast<std::streamoff>(offset));
        auto next = offset;
        std::vector<std::string> rows;
        std::string line;
        std::size_t bytes = 0;
        while (rows.size()<50 && bytes<42000 && std::getline(log,line) && !log.eof()) {
            next += line.size()+1;
            const auto row = officialNews(line,now);
            if (!row.empty()) {
                bytes += row.size();
                rows.push_back(row);
            }
        }
        if (tray.stopping()) break;
        if (!rows.empty()) {
            const auto status = send(batch(rows),key);
            if (status==401 || status==403) {
                tray.report(L"Ключ сборщика недействителен. Скачайте новый в админке.");
                return 1;
            }
            if (status!=200) {
                tray.report(L"Нет подтверждения от сервера (" + std::to_wstring(status) + L"). Повтор через 10 секунд.");
                tray.wait(10000);
                continue;
            }
            tray.report(L"Отправлено строк госновостей: " + std::to_wstring(rows.size()));
        }
        if (reset || offset != next) {
            offset = next;
            previous = anchor(log,offset);
            saved = now;
            std::ofstream output(stage,std::ios::trunc);
            output << offset << ' ' << saved << ' ' << previous << '\n';
            output.close();
            if (output) MoveFileExW(stage.c_str(),state.c_str(),MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
        }
        if (offset>=size || rows.empty()) tray.wait(2000);
    }
    return 0;
}

int startupMessage(const wchar_t* text) {
    MessageBoxW(nullptr,text,L"Сборщик АШ",MB_OK|MB_ICONINFORMATION);
    return 1;
}

int WINAPI wWinMain(HINSTANCE instance,HINSTANCE,PWSTR,int) {
    int argc=0;
    auto argv=CommandLineToArgvW(GetCommandLineW(),&argc);
    if (!argv) return startupMessage(L"Не удалось прочитать параметры запуска.");
    const bool previewMode=argc==3 && std::wstring(argv[1])==L"--preview";
    const auto selected=argc>1?fs::path(argv[previewMode?2:1]):fs::path{};
    LocalFree(argv);
    if (previewMode) {
        const auto stdoutHandle=GetStdHandle(STD_OUTPUT_HANDLE);
        if ((!stdoutHandle || stdoutHandle==INVALID_HANDLE_VALUE) && AttachConsole(ATTACH_PARENT_PROCESS))
            _wfreopen(L"CONOUT$",L"w",stdout);
        SetConsoleOutputCP(CP_UTF8);
        return preview(selected);
    }

    wchar_t exe[32768];
    const DWORD length=GetModuleFileNameW(nullptr,exe,32768);
    const auto location=length && length<32768?fs::path(exe).parent_path():fs::current_path();
    std::ifstream credentials(location/L"chief-collector.key");
    std::string key;
    credentials >> key;
    if (key.size()!=64 || key.find_first_not_of("0123456789abcdef")!=std::string::npos)
        return startupMessage(L"Скачайте chief-collector.key из админки и положите рядом с программой.");

    const auto documents=knownFolder(FOLDERID_Documents);
    const auto local=knownFolder(FOLDERID_LocalAppData);
    if (local.empty() || (selected.empty() && documents.empty()))
        return startupMessage(L"Windows не вернула папку пользователя.");

    const auto chatlog=selected.empty()?documents/L"GTA San Andreas User Files"/L"SAMP"/L"chatlog.txt":selected;
    const auto folder=local/L"PoliceChiefCollector";
    std::error_code error;
    fs::create_directories(folder,error);
    if (error) return startupMessage(L"Не удалось создать папку состояния.");

    const auto mutex=CreateMutexW(nullptr,TRUE,L"Local\\PoliceChiefCollector");
    if (!mutex || GetLastError()==ERROR_ALREADY_EXISTS) {
        if (mutex) CloseHandle(mutex);
        return startupMessage(L"Сборщик уже запущен. Его значок находится в трее.");
    }
    TrayWindow tray;
    const auto result=tray.run(instance,[&](const TrayWindow& window){return follow(chatlog,folder,key,window);});
    CloseHandle(mutex);
    return result;
}

#else
int main(int argc,char** argv) {
    return argc==3 && std::string(argv[1])=="--preview" ? preview(argv[2]) : 1;
}
#endif
