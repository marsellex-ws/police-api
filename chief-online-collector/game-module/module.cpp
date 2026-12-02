#ifndef NOMINMAX
#define NOMINMAX
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <MinHook.h>

#include <array>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <cstdlib>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <string>
#include <string_view>

namespace {
namespace fs = std::filesystem;
using Clock = std::chrono::steady_clock;

struct ClientLayout {
    BYTE marker;
    unsigned username, game, pools, playerPool, localId;
    unsigned remotePlayers, nameLength, name, npc, command, dialog, showDialog, input;
};

// Layouts used by the supplied game integration, including the 0.3DL client.
constexpr std::array<ClientLayout,3> layouts{{
    {0xD8,0x219A6F,0x21A0F8,0x3CD,0x18,4,0x2E,0x1C,0x0C,0x04,0x65C60,0x21A0B8,0x6B9C0,0x21A0E8},
    {0xA8,0x219A77,0x21A100,0x3C5,0x08,0,0x26,0x24,0x14,0x08,0x65D30,0x21A0C0,0x6BA70,0x21A0F0},
    {0x78,0x2AC187,0x2ACA24,0x3DE,0x08,0,0x26,0x24,0x14,0x04,0x69340,0x2AC9E0,0x6FA50,0x2ACA14}
}};
constexpr int maxPlayers=1004;
constexpr unsigned dialogOpen=0x28;
constexpr unsigned chatOpen=0x14E0;

template<class T>
bool read(uintptr_t address,T& value) {
    SIZE_T size=0;
    return address && ReadProcessMemory(GetCurrentProcess(),reinterpret_cast<const void*>(address),
        &value,sizeof(value),&size) && size==sizeof(value);
}

uintptr_t ptr(uintptr_t address) {
    uintptr_t value=0;
    return read(address,value) ? value : 0;
}

std::string cstring(uintptr_t address,std::size_t limit) {
    std::string text;
    if (!address) return text;
    for (std::size_t i=0;i<limit;++i) {
        char ch=0;
        if (!read(address+i,ch)) return {};
        if (!ch) return text;
        text.push_back(ch);
    }
    return {};
}

std::wstring wide(std::string_view text,UINT codepage) {
    if (text.empty()) return {};
    const auto flags=codepage==CP_UTF8 ? MB_ERR_INVALID_CHARS : 0;
    const auto count=MultiByteToWideChar(codepage,flags,text.data(),static_cast<int>(text.size()),nullptr,0);
    if (!count) return {};
    std::wstring result(count,L'\0');
    MultiByteToWideChar(codepage,flags,text.data(),static_cast<int>(text.size()),result.data(),count);
    return result;
}

std::string utf8(const std::wstring& text) {
    const auto count=WideCharToMultiByte(CP_UTF8,0,text.data(),static_cast<int>(text.size()),nullptr,0,nullptr,nullptr);
    if (!count) return {};
    std::string result(count,'\0');
    WideCharToMultiByte(CP_UTF8,0,text.data(),static_cast<int>(text.size()),result.data(),count,nullptr,nullptr);
    return result;
}

std::wstring normalized(std::wstring_view value) {
    std::wstring result;
    bool separator=false;
    for (const wchar_t ch:value) {
        if (ch==L' ' || ch==L'_' || ch==L'\t') {
            separator=!result.empty();
        } else {
            if (separator) result+=L'_';
            separator=false;
            result+=ch;
        }
    }
    return result;
}

bool sameName(std::wstring_view raw,const std::wstring& wanted) {
    const auto actual=normalized(raw);
    return !actual.empty() && actual.size()==wanted.size() &&
        CompareStringOrdinal(actual.data(),static_cast<int>(actual.size()),
            wanted.data(),static_cast<int>(wanted.size()),TRUE)==CSTR_EQUAL;
}

std::wstring withoutColors(std::wstring_view raw) {
    std::wstring result;
    for (std::size_t i=0;i<raw.size();++i) {
        if (raw[i]==L'{') {
            const auto end=raw.find(L'}',i+1);
            if (end!=std::wstring_view::npos && (end-i==7 || end-i==9) &&
                raw.substr(i+1,end-i-1).find_first_not_of(L"0123456789abcdefABCDEF")==std::wstring_view::npos) {
                i=end;
                continue;
            }
        }
        result+=raw[i];
    }
    return result;
}

bool matchesCaption(const std::wstring& caption,const std::wstring& nickname,int playerId) {
    const auto plain=withoutColors(caption);
    const auto marker=L"["+std::to_wstring(playerId)+L"]";
    const auto end=plain.find(marker);
    return end!=std::wstring::npos && sameName(std::wstring_view(plain).substr(0,end),nickname);
}

struct Job {
    std::mutex gate;
    std::condition_variable changed;
    std::wstring nickname;
    std::string result;
    Clock::time_point deadline{};
    int playerId=-1;
    unsigned generation=0;
    bool pending=false;
} job;

using DialogShow=void(__thiscall*)(void*,int,int,const char*,const char*,const char*,const char*,BOOL);
using SendCommand=void(__stdcall*)(const char*);
DialogShow originalShow=nullptr;
uintptr_t dialogTarget=0;
UINT probeMessage=0;

void finish(unsigned generation,std::string result) {
    {
        const std::lock_guard lock(job.gate);
        if (!job.pending || generation!=job.generation) return;
        job.result=std::move(result);
        job.pending=false;
    }
    job.changed.notify_one();
}

void __fastcall captureDialog(void* self,void*,int id,int style,const char* caption,const char* text,
        const char* left,const char* right,BOOL serverSide) {
    if (serverSide && caption) {
        const std::lock_guard lock(job.gate);
        if (job.pending && job.playerId>=0 && Clock::now()<job.deadline) {
            const auto title=wide(cstring(reinterpret_cast<uintptr_t>(caption),768),1251);
            if (matchesCaption(title,job.nickname,job.playerId)) {
                job.result=std::to_string(job.playerId)+"\t"+utf8(title);
                job.pending=false;
                job.changed.notify_one();
                return;
            }
        }
    }
    originalShow(self,id,style,caption,text,left,right,serverSide);
}

bool executableIn(uintptr_t address,uintptr_t base) {
    MEMORY_BASIC_INFORMATION memory{};
    if (!VirtualQuery(reinterpret_cast<const void*>(address),&memory,sizeof(memory)) ||
        memory.State!=MEM_COMMIT || memory.Type!=MEM_IMAGE ||
        reinterpret_cast<uintptr_t>(memory.AllocationBase)!=base) return false;
    return memory.Protect==PAGE_EXECUTE || memory.Protect==PAGE_EXECUTE_READ ||
           memory.Protect==PAGE_EXECUTE_READWRITE || memory.Protect==PAGE_EXECUTE_WRITECOPY;
}

bool prepareDialogueHook(uintptr_t base,uintptr_t address) {
    if (dialogTarget) return address==dialogTarget;
    BYTE first=0;
    if (!executableIn(address,base) || !read(address,first) ||
        first==0xE9 || first==0xEB || first==0xCC) return false;
    if (MH_Initialize()!=MH_OK) return false;
    LPVOID trampoline=nullptr;
    auto target=reinterpret_cast<LPVOID>(address);
    if (MH_CreateHook(target,reinterpret_cast<LPVOID>(&captureDialog),&trampoline)!=MH_OK) {
        MH_Uninitialize();
        return false;
    }
    originalShow=reinterpret_cast<DialogShow>(trampoline);
    if (MH_EnableHook(target)!=MH_OK) {
        MH_RemoveHook(target);
        MH_Uninitialize();
        originalShow=nullptr;
        return false;
    }
    dialogTarget=address;
    return true;
}

std::string remoteName(uintptr_t remote,const ClientLayout& layout) {
    int length=0;
    if (!read(remote+layout.nameLength,length) || length<1 || length>24) return {};
    const auto address=length<=15 ? remote+layout.name : ptr(remote+layout.name);
    return cstring(address,static_cast<std::size_t>(length)+1);
}

int findUniquePlayer(uintptr_t base,uintptr_t pool,const ClientLayout& layout,const std::wstring& wanted) {
    uint16_t localId=0;
    if (!read(pool+layout.localId,localId) || localId>=maxPlayers) return -2;

    const auto own=wide(cstring(base+layout.username,25),1251);
    int match=sameName(own,wanted) ? localId : -1;
    for (int id=0;id<maxPlayers;++id) {
        if (id==localId) continue;
        const auto remote=ptr(pool+layout.remotePlayers+static_cast<unsigned>(id)*sizeof(uintptr_t));
        if (!remote) continue;
        int npc=0;
        if (!read(remote+layout.npc,npc) || npc || !sameName(wide(remoteName(remote,layout),1251),wanted)) continue;
        if (match>=0) return -2;
        match=id;
    }
    return match;
}

void requestOnGameThread() {
    unsigned generation=0;
    std::wstring wanted;
    {
        const std::lock_guard lock(job.gate);
        if (!job.pending || job.playerId>=0 || Clock::now()>=job.deadline) return;
        wanted=job.nickname;
        generation=job.generation;
    }

    const auto base=reinterpret_cast<uintptr_t>(GetModuleHandleW(L"samp.dll"));
    BYTE marker=0;
    if (!base || !read(base+0x1036,marker)) return finish(generation,"WAIT_GAME");
    const ClientLayout* layout=nullptr;
    for (const auto& candidate:layouts) if (candidate.marker==marker) layout=&candidate;
    if (!layout) return finish(generation,"UNSUPPORTED");

    const auto game=ptr(base+layout->game);
    const auto pools=game ? ptr(game+layout->pools) : 0;
    const auto players=pools ? ptr(pools+layout->playerPool) : 0;
    if (!players) return finish(generation,"WAIT_GAME");

    const auto id=findUniquePlayer(base,players,*layout,wanted);
    if (id==-1) return finish(generation,"OFFLINE");
    if (id<0) return finish(generation,"UNKNOWN");

    const auto dialog=ptr(base+layout->dialog), input=ptr(base+layout->input);
    uint32_t dialogActive=0;
    uint8_t inputActive=0;
    if (!dialog || !input || !read(dialog+dialogOpen,dialogActive) ||
        !read(input+chatOpen,inputActive) || dialogActive || inputActive) return finish(generation,"BUSY");
    if (!executableIn(base+layout->command,base) ||
        !prepareDialogueHook(base,base+layout->showDialog)) return finish(generation,"UNSUPPORTED");

    {
        const std::lock_guard lock(job.gate);
        if (!job.pending || generation!=job.generation || Clock::now()>=job.deadline) return;
        job.playerId=id;
    }
    // SA-MP expects Windows-1251 commands. The second byte is Cyrillic «и».
    const std::string command="/\xE8 "+std::to_string(id);
    reinterpret_cast<SendCommand>(base+layout->command)(command.c_str());
}

LRESULT CALLBACK gameMessage(int code,WPARAM wParam,LPARAM lParam) {
    if (code==HC_ACTION && lParam) {
        const auto* message=reinterpret_cast<const CWPSTRUCT*>(lParam);
        if (message->message==probeMessage) requestOnGameThread();
    }
    return CallNextHookEx(nullptr,code,wParam,lParam);
}

BOOL CALLBACK findWindow(HWND window,LPARAM output) {
    DWORD pid=0;
    GetWindowThreadProcessId(window,&pid);
    if (pid!=GetCurrentProcessId() || !IsWindowVisible(window) || GetWindow(window,GW_OWNER)) return TRUE;
    *reinterpret_cast<HWND*>(output)=window;
    return FALSE;
}

std::string inspectPlayer(std::wstring nickname) {
    HWND window=nullptr;
    EnumWindows(findWindow,reinterpret_cast<LPARAM>(&window));
    if (!window) return "WAIT_GAME";
    const auto thread=GetWindowThreadProcessId(window,nullptr);
    const auto hook=SetWindowsHookExW(WH_CALLWNDPROC,gameMessage,nullptr,thread);
    if (!hook) return "WAIT_GAME";

    {
        const std::lock_guard lock(job.gate);
        ++job.generation;
        job.nickname=std::move(nickname);
        job.result.clear();
        job.deadline=Clock::now()+std::chrono::milliseconds(2800);
        job.playerId=-1;
        job.pending=true;
    }
    DWORD_PTR ignored=0;
    const auto dispatched=SendMessageTimeoutW(window,probeMessage,0,0,SMTO_ABORTIFHUNG|SMTO_BLOCK,600,&ignored);
    UnhookWindowsHookEx(hook);

    std::unique_lock lock(job.gate);
    if (dispatched) job.changed.wait_until(lock,job.deadline,[]{return !job.pending;});
    job.pending=false;
    if (!job.result.empty()) return job.result;
    return dispatched ? "NO_DIALOG" : "PAUSED";
}

void publish(const fs::path& folder,const std::wstring& filename,const std::string& data) {
    auto stage=folder/(filename+L"."+std::to_wstring(GetCurrentProcessId())+L".tmp");
    std::ofstream output(stage,std::ios::binary|std::ios::trunc);
    output << data;
    output.close();
    if (output) MoveFileExW(stage.c_str(),(folder/filename).c_str(),MOVEFILE_REPLACE_EXISTING);
}

void readRequest(const fs::path& folder) {
    const auto request=folder/L"samp-request.tsv";
    std::ifstream input(request,std::ios::binary);
    if (!input) return;
    std::string identifier,pid,name;
    std::getline(input,identifier);
    std::getline(input,pid);
    std::getline(input,name);
    input.close();
    if (pid!=std::to_string(GetCurrentProcessId())) return;
    if (!DeleteFileW(request.c_str()) || identifier.size()<12 || identifier.size()>45 ||
        identifier.find_first_not_of("0123456789-")!=std::string::npos ||
        name.size()<2 || name.size()>256 || name.find_first_of("\r\t")!=std::string::npos) return;
    const auto now=std::time(nullptr);
    const auto issued=std::strtoll(identifier.c_str(),nullptr,10);
    if (issued>now || issued<now-8) return;
    const auto nickname=normalized(wide(name,CP_UTF8));
    if (nickname.size()<2 || nickname.size()>64) return;
    auto result=inspectPlayer(nickname);
    publish(folder,L"samp-response.tsv",identifier+"\n"+result+"\n");
}

DWORD WINAPI worker(void* module) {
    HMODULE pinned=nullptr;
    if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_PIN|GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS,
            reinterpret_cast<LPCWSTR>(module),&pinned)) return 0;
    wchar_t local[32768];
    const auto count=GetEnvironmentVariableW(L"LOCALAPPDATA",local,32768);
    probeMessage=RegisterWindowMessageW(L"PoliceChiefOnline.Platinum.Probe.v1");
    if (!count || count>=32768 || !probeMessage) return 0;
    const auto folder=fs::path(local)/L"PoliceChiefOnline";
    std::error_code error;
    fs::create_directories(folder,error);
    if (error) return 0;
    std::time_t heartbeat=0;
    while (true) {
        const auto now=std::time(nullptr);
        if (now>=heartbeat || now+5<heartbeat) {
            heartbeat=now+3;
            publish(folder,L"samp-game.tsv",std::to_string(GetCurrentProcessId())+"\t"+std::to_string(now)+"\n");
        }
        readRequest(folder);
        Sleep(125);
    }
}
}

BOOL WINAPI DllMain(HINSTANCE module,DWORD reason,LPVOID) {
    if (reason==DLL_PROCESS_ATTACH) {
        DisableThreadLibraryCalls(module);
        if (const auto thread=CreateThread(nullptr,0,worker,module,0,nullptr)) CloseHandle(thread);
    }
    return TRUE;
}
