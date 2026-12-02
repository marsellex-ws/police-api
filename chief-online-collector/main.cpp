#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <shlobj.h>
#include <winhttp.h>
#include <tlhelp32.h>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>
#include <unordered_set>
#include <vector>
#include "../chief-collector/tray.hpp"

namespace fs = std::filesystem;
constexpr wchar_t title[] = L"Онлайн шефов Platinum";

struct InternetHandle {
    HINTERNET value;
    ~InternetHandle() { if (value) WinHttpCloseHandle(value); }
};

struct Response { DWORD code = 0; std::string body; };

Response api(const std::string& key, const std::string* body = nullptr) {
    InternetHandle session{WinHttpOpen(L"PoliceChiefOnline/1", WINHTTP_ACCESS_TYPE_AUTOMATIC_PROXY, nullptr, nullptr, 0)};
    if (!session.value) return {};
    WinHttpSetTimeouts(session.value, 4000, 4000, 4000, 10000);
    InternetHandle connection{WinHttpConnect(session.value, L"police-api-b2y4.onrender.com", 443, 0)};
    if (!connection.value) return {};
    InternetHandle request{WinHttpOpenRequest(connection.value, body ? L"POST" : L"GET",
        L"/api/portal/chiefs/online-collector", nullptr, nullptr, WINHTTP_DEFAULT_ACCEPT_TYPES, WINHTTP_FLAG_SECURE)};
    if (!request.value) return {};
    DWORD redirects = WINHTTP_OPTION_REDIRECT_POLICY_NEVER;
    WinHttpSetOption(request.value, WINHTTP_OPTION_REDIRECT_POLICY, &redirects, sizeof(redirects));
    const auto headers = L"Content-Type: application/json\r\nAuthorization: Bearer " + std::wstring(key.begin(), key.end());
    void* data = body ? const_cast<char*>(body->data()) : nullptr;
    const auto bytes = body ? static_cast<DWORD>(body->size()) : 0;
    if (!WinHttpSendRequest(request.value, headers.c_str(), static_cast<DWORD>(-1), data, bytes, bytes, 0) ||
        !WinHttpReceiveResponse(request.value, nullptr)) return {};

    Response result;
    DWORD size = sizeof(result.code);
    if (!WinHttpQueryHeaders(request.value, WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER,
        WINHTTP_HEADER_NAME_BY_INDEX, &result.code, &size, WINHTTP_NO_HEADER_INDEX)) return {};
    char buffer[2048];
    DWORD read = 0;
    do {
        if (!WinHttpReadData(request.value, buffer, sizeof(buffer), &read)) return {};
        result.body.append(buffer, read);
        if (result.body.size() > 8192) return {};
    } while (read);
    return result;
}

fs::path knownFolder(const KNOWNFOLDERID& id) {
    PWSTR data = nullptr;
    if (FAILED(SHGetKnownFolderPath(id, 0, nullptr, &data))) return {};
    const fs::path path(data);
    CoTaskMemFree(data);
    return path;
}

std::wstring chatText(const std::string& line) {
    if (line.empty()) return {};
    auto size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, line.data(), static_cast<int>(line.size()), nullptr, 0);
    const auto page = size ? CP_UTF8 : 1251;
    if (!size) size = MultiByteToWideChar(page, 0, line.data(), static_cast<int>(line.size()), nullptr, 0);
    std::wstring data(size, L'\0');
    if (size) MultiByteToWideChar(page, 0, line.data(), static_cast<int>(line.size()), data.data(), size);
    return data;
}

bool platinumChatSession(const fs::path& path) {
    std::ifstream log(path, std::ios::binary);
    if (!log) return false;
    bool endpoint = false, joined = false;
    std::string line;
    while (std::getline(log,line)) {
        const auto text = chatText(line);
        if (text.size()<11 || text.front()!=L'[' || text[9]!=L']') continue;
        const auto message = text.substr(11);
        if (message.starts_with(L"SA-MP ") && message.find(L"Запущен")!=std::wstring::npos) {
            endpoint=false;
            joined=false;
        }
        if (message.starts_with(L"Подключение к ") || message.starts_with(L"Connecting to ")) {
            endpoint = message.starts_with(L"Подключение к 185.71.66.21:7771...") ||
                       message.starts_with(L"Connecting to 185.71.66.21:7771...");
            joined = false;
        }
        if (message.starts_with(L"Подключён к ") || message.starts_with(L"Подключен к ") ||
            message.starts_with(L"Connected to ")) {
            joined = endpoint && message.find(L"Absolute Role Play | Platinum") != std::wstring::npos;
        }
        if (message.starts_with(L"Server closed the connection") || message.starts_with(L"Lost connection") ||
            message.starts_with(L"Disconnected") || message.starts_with(L"Потеряно соединение") ||
            message.starts_with(L"Сервер закрыл соединение") || message.starts_with(L"Отключён от сервера") ||
            message.starts_with(L"Отключен от сервера") || message.starts_with(L"Переподключение")) joined = false;
    }
    return joined;
}

DWORD singleGameProcess() {
    const HANDLE snapshot=CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS,0);
    if (snapshot==INVALID_HANDLE_VALUE) return 0;
    PROCESSENTRY32W entry{};
    entry.dwSize=sizeof(entry);
    DWORD pid=0;
    if (Process32FirstW(snapshot,&entry)) do {
        if (_wcsicmp(entry.szExeFile,L"gta_sa.exe")!=0 && _wcsicmp(entry.szExeFile,L"gta-sa.exe")!=0) continue;
        if (pid) { pid=0; break; }
        pid=entry.th32ProcessID;
    } while (Process32NextW(snapshot,&entry));
    CloseHandle(snapshot);
    return pid;
}

bool currentChatlog(const fs::path& path,DWORD gamePid) {
    WIN32_FILE_ATTRIBUTE_DATA file{};
    if (!GetFileAttributesExW(path.c_str(),GetFileExInfoStandard,&file)) return false;
    const auto game=OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION,FALSE,gamePid);
    if (!game) return false;
    FILETIME started{},ended{},kernel{},user{};
    const auto timings=GetProcessTimes(game,&started,&ended,&kernel,&user);
    CloseHandle(game);
    return timings && CompareFileTime(&file.ftLastWriteTime,&started)>=0 && platinumChatSession(path);
}

bool gameModuleReady(const fs::path& folder,DWORD gamePid) {
    std::ifstream input(folder/L"samp-game.tsv",std::ios::binary);
    DWORD seenPid=0;
    std::time_t heartbeat=0;
    const auto now=std::time(nullptr);
    return (input >> seenPid >> heartbeat) && seenPid==gamePid && heartbeat<=now && heartbeat>=now-9;
}

std::string readDialog(const fs::path& folder,DWORD gamePid,const std::string& nickname,const TrayWindow& tray) {
    static unsigned requestNumber=0;
    const auto id=std::to_string(std::time(nullptr))+"-"+std::to_string(GetCurrentProcessId())+"-"+std::to_string(++requestNumber);
    const auto stage=folder/L"samp-request.tmp";
    const auto request=folder/L"samp-request.tsv";
    std::ofstream output(stage,std::ios::binary|std::ios::trunc);
    output << id << '\n' << gamePid << '\n' << nickname << '\n';
    output.close();
    if (!output || !MoveFileExW(stage.c_str(),request.c_str(),MOVEFILE_REPLACE_EXISTING)) return {};
    for (int attempts=0;attempts<40 && !tray.wait(100);++attempts) {
        std::ifstream input(folder/L"samp-response.tsv",std::ios::binary);
        std::string identifier,result;
        if (std::getline(input,identifier) && identifier==id && std::getline(input,result) && result.size()<1024)
            return result;
    }
    DeleteFileW(request.c_str());
    return {};
}

std::string quote(const std::string& value) {
    static constexpr char hex[] = "0123456789abcdef";
    std::string out = "\"";
    for (unsigned char ch : value) {
        if (ch=='"' || ch=='\\') out += '\\';
        if (ch<32) {
            out += "\\u00";
            out += hex[ch>>4];
            out += hex[ch&15];
        } else out += static_cast<char>(ch);
    }
    return out+'"';
}

int follow(const std::string& key,const fs::path& folder,const fs::path& log,const TrayWindow& tray) {
    std::string lastHour;
    std::ifstream checkpoint(folder/L"last-hour");
    checkpoint >> lastHour;
    checkpoint.close();
    std::string checkingHour;
    std::unordered_set<std::string> checked;
    while (!tray.stopping()) {
        const auto localHour=std::to_string(std::time(nullptr)/3600);
        if (lastHour==localHour) {
            tray.wait(8000);
            continue;
        }
        const auto gamePid=singleGameProcess();
        if (!gamePid || !currentChatlog(log,gamePid)) {
            tray.report(L"Ожидаю подключения SA-MP к Platinum в одном окне.");
            tray.wait(12000);
            continue;
        }
        if (!gameModuleReady(folder,gamePid)) {
            tray.report(L"SA-MP подключён. Ожидаю модуль PoliceChiefOnline.asi.");
            tray.wait(12000);
            continue;
        }
        const auto roster=api(key);
        if (roster.code==401 || roster.code==403) {
            tray.report(L"Ключ сборщика недействителен.");
            return 1;
        }
        if (roster.code!=200) {
            tray.report(L"API пока недоступен. Повтор через 20 секунд.");
            tray.wait(20000);
            continue;
        }
        std::istringstream rows(roster.body);
        std::string hour;
        if (!std::getline(rows,hour) || hour.empty() || hour.find_first_not_of("0123456789")!=std::string::npos) {
            tray.wait(20000);
            continue;
        }
        if (hour==lastHour) {
            tray.wait(20000);
            continue;
        }
        if (checkingHour!=hour) {
            checkingHour=hour;
            checked.clear();
        }
        std::vector<std::string> observed;
        std::string payload="{\"hour\":"+hour+",\"players\":[";
        bool first=true;
        std::wstring retryMessage;
        for (int i=0; i<3 && !tray.stopping(); ++i) {
            std::string line;
            if (!std::getline(rows,line)) break;
            const auto one=line.find('\t'), two=one==std::string::npos ? one : line.find('\t',one+1);
            if (two==std::string::npos) continue;
            const auto department=line.substr(0,one), account=line.substr(one+1,two-one-1), nickname=line.substr(two+1);
            if (checked.contains(line)) continue;
            const auto reply=readDialog(folder,gamePid,nickname,tray);
            if (reply=="OFFLINE") {
                observed.push_back(line);
                continue;
            }
            const auto sep=reply.find('\t');
            if (sep==std::string::npos || sep==0 || sep>4 || reply.substr(0,sep).find_first_not_of("0123456789")!=std::string::npos) {
                if (reply=="UNSUPPORTED")
                    retryMessage=L"Игровой модуль не поддерживает эту сборку SA-MP.";
                else if (reply=="PAUSED" || reply=="NO_DIALOG")
                    retryMessage=L"Игра не вернула диалог. Повторю проверку через 30 секунд.";
                else if (reply=="BUSY")
                    retryMessage=L"Открыт игровой чат или диалог. Повторю проверку через 30 секунд.";
                else if (retryMessage.empty())
                    retryMessage=L"Ожидаю ответ игрового модуля.";
                continue;
            }
            observed.push_back(line);
            if (!first) payload+=',';
            first=false;
            payload+="{\"department\":"+quote(department)+",\"account\":"+quote(account)+",\"nickname\":"+quote(nickname)+
                ",\"id\":"+reply.substr(0,sep)+",\"caption\":"+quote(reply.substr(sep+1))+"}";
        }
        if (tray.stopping()) break;
        if (singleGameProcess()!=gamePid || !currentChatlog(log,gamePid)) continue;
        payload+="]}";
        if (!first && api(key,&payload).code!=200) {
            tray.report(L"Не удалось отправить проверку. Повтор через 20 секунд.");
            tray.wait(20000);
            continue;
        }
        checked.insert(observed.begin(),observed.end());
        if (!retryMessage.empty()) {
            tray.report(std::move(retryMessage));
            tray.wait(30000);
            continue;
        }
        lastHour=hour;
        std::ofstream state(folder/L"last-hour",std::ios::trunc);
        state << lastHour << '\n';
        tray.report(L"Проверка Platinum завершена. Следующая проверка в начале нового часа.");
    }
    return 0;
}

int WINAPI wWinMain(HINSTANCE instance,HINSTANCE,PWSTR,int) {
    wchar_t exe[32768];
    const auto count=GetModuleFileNameW(nullptr,exe,32768);
    if (!count || count>=32768) return 1;
    std::ifstream credentials(fs::path(exe).parent_path()/L"chief-collector.key");
    std::string key;
    credentials >> key;
    if (key.size()!=64 || key.find_first_not_of("0123456789abcdef")!=std::string::npos) {
        MessageBoxW(nullptr,L"Положите chief-collector.key из админки рядом с программой.",title,MB_OK|MB_ICONINFORMATION);
        return 1;
    }

    const auto mutex=CreateMutexW(nullptr,TRUE,L"Local\\PoliceChiefOnline");
    if (!mutex) return 1;
    if (GetLastError()==ERROR_ALREADY_EXISTS) {
        CloseHandle(mutex);
        MessageBoxW(nullptr,L"Сборщик уже запущен. Его значок в трее.",title,MB_OK|MB_ICONINFORMATION);
        return 1;
    }
    const auto local=knownFolder(FOLDERID_LocalAppData), docs=knownFolder(FOLDERID_Documents);
    if (local.empty() || docs.empty()) { CloseHandle(mutex); return 1; }
    const auto folder=local/L"PoliceChiefOnline";
    std::error_code error;
    fs::create_directories(folder,error);
    if (error) { CloseHandle(mutex); return 1; }
    const auto chatlog=docs/L"GTA San Andreas User Files"/L"SAMP"/L"chatlog.txt";
    TrayWindow tray(title);
    const auto result=tray.run(instance,[&](const TrayWindow& window){return follow(key,folder,chatlog,window);});
    CloseHandle(mutex);
    return result;
}
