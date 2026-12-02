#pragma once

#include <windows.h>
#include <shellapi.h>
#include <iterator>
#include <mutex>
#include <thread>
#include <utility>

class TrayWindow {
public:
    explicit TrayWindow(std::wstring title=L"Сборщик АШ") : title_(std::move(title)) {}

    bool stopping() const { return wait(0); }
    bool wait(DWORD milliseconds) const { return WaitForSingleObject(stop_,milliseconds)==WAIT_OBJECT_0; }

    void report(std::wstring text) const {
        {
            const std::lock_guard lock(statusLock_);
            latest_=std::move(text);
        }
        PostMessageW(window_,refreshMessage,0,0);
    }

    template<class Work>
    int run(HINSTANCE instance,Work work) {
        stop_=CreateEventW(nullptr,TRUE,FALSE,nullptr);
        if (!stop_) return startupError();
        icon_=LoadIconW(instance,MAKEINTRESOURCEW(101));
        if (!icon_) icon_=LoadIconW(nullptr,IDI_APPLICATION);
        taskbarCreated_=RegisterWindowMessageW(L"TaskbarCreated");

        WNDCLASSW cls{};
        cls.lpfnWndProc=dispatch;
        cls.hInstance=instance;
        cls.hCursor=LoadCursorW(nullptr,IDC_ARROW);
        cls.hIcon=icon_;
        cls.hbrBackground=reinterpret_cast<HBRUSH>(COLOR_WINDOW+1);
        cls.lpszClassName=L"PoliceChiefCollectorWindow";
        if (!RegisterClassW(&cls)) return startupError();
        if (!CreateWindowExW(0,cls.lpszClassName,title_.c_str(),WS_OVERLAPPED|WS_CAPTION|WS_SYSMENU|WS_MINIMIZEBOX,
                CW_USEDEFAULT,CW_USEDEFAULT,465,202,nullptr,nullptr,instance,this) || !status_ || !minimize_)
            return startupError();

        addIcon();
        ShowWindow(window_,SW_SHOW);
        workerRunning_=true;
        std::thread worker([this,work] {
            int result=1;
            try {
                result=work(*this);
            } catch (...) {
                report(L"Сборщик остановился из-за ошибки. Перезапустите программу.");
            }
            PostMessageW(window_,workerFinished,static_cast<WPARAM>(result),0);
        });

        MSG message{};
        while (GetMessageW(&message,nullptr,0,0)>0) {
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
        SetEvent(stop_);
        worker.join();
        CloseHandle(stop_);
        return workerResult_;
    }

private:
    const std::wstring title_;
    static constexpr UINT trayMessage=WM_APP+1,refreshMessage=WM_APP+2,workerFinished=WM_APP+3;
    static constexpr UINT openCommand=1,minimizeCommand=2,exitCommand=3;
    HWND window_=nullptr,status_=nullptr,minimize_=nullptr;
    HICON icon_=nullptr;
    HANDLE stop_=nullptr;
    UINT taskbarCreated_=0;
    bool iconAdded_=false,workerRunning_=false,closing_=false;
    int workerResult_=0;
    mutable std::mutex statusLock_;
    mutable std::wstring latest_;

    int startupError() const {
        if (window_) DestroyWindow(window_);
        if (stop_) CloseHandle(stop_);
        MessageBoxW(nullptr,L"Не удалось открыть окно сборщика.",title_.c_str(),MB_OK|MB_ICONERROR);
        return 1;
    }

    NOTIFYICONDATAW iconData() const {
        NOTIFYICONDATAW data{};
        data.cbSize=sizeof(data);
        data.hWnd=window_;
        data.uID=1;
        return data;
    }

    void addIcon() {
        auto data=iconData();
        data.uFlags=NIF_MESSAGE|NIF_ICON|NIF_TIP;
        data.uCallbackMessage=trayMessage;
        data.hIcon=icon_;
        lstrcpynW(data.szTip,title_.c_str(),static_cast<int>(std::size(data.szTip)));
        iconAdded_=Shell_NotifyIconW(NIM_ADD,&data);
    }

    void show() const {
        ShowWindow(window_,SW_RESTORE);
        SetForegroundWindow(window_);
    }

    void hide() {
        if (!iconAdded_) addIcon();
        if (iconAdded_) ShowWindow(window_,SW_HIDE);
        else ShowWindow(window_,SW_MINIMIZE);
    }

    void exit() {
        if (closing_) return;
        closing_=true;
        if (!workerRunning_) {
            DestroyWindow(window_);
            return;
        }
        SetEvent(stop_);
        show();
        SetWindowTextW(status_,L"Завершение работы…");
        EnableWindow(minimize_,FALSE);
    }

    void menu() {
        const auto popup=CreatePopupMenu();
        if (!popup) return;
        AppendMenuW(popup,MF_STRING,openCommand,L"Открыть");
        AppendMenuW(popup,MF_STRING,exitCommand,L"Выход");
        POINT cursor{};
        GetCursorPos(&cursor);
        SetForegroundWindow(window_);
        const auto command=TrackPopupMenu(popup,TPM_RETURNCMD|TPM_RIGHTBUTTON,cursor.x,cursor.y,0,window_,nullptr);
        DestroyMenu(popup);
        if (command==openCommand) show();
        if (command==exitCommand) exit();
        PostMessageW(window_,WM_NULL,0,0);
    }

    static LRESULT CALLBACK dispatch(HWND window,UINT message,WPARAM wp,LPARAM lp) {
        if (message==WM_NCCREATE) {
            const auto create=reinterpret_cast<CREATESTRUCTW*>(lp);
            auto* self=static_cast<TrayWindow*>(create->lpCreateParams);
            self->window_=window;
            SetWindowLongPtrW(window,GWLP_USERDATA,reinterpret_cast<LONG_PTR>(self));
        }
        auto* self=reinterpret_cast<TrayWindow*>(GetWindowLongPtrW(window,GWLP_USERDATA));
        return self?self->handle(message,wp,lp):DefWindowProcW(window,message,wp,lp);
    }

    LRESULT handle(UINT message,WPARAM wp,LPARAM lp) {
        if (taskbarCreated_ && message==taskbarCreated_) {
            addIcon();
            if (!iconAdded_) show();
            return 0;
        }
        switch (message) {
        case WM_CREATE: {
            const auto instance=reinterpret_cast<CREATESTRUCTW*>(lp)->hInstance;
            status_=CreateWindowW(L"STATIC",L"Запуск сборщика…",WS_CHILD|WS_VISIBLE|SS_LEFT,
                18,18,408,52,window_,nullptr,instance,nullptr);
            minimize_=CreateWindowW(L"BUTTON",L"Свернуть в трей",WS_CHILD|WS_VISIBLE|WS_TABSTOP,
                18,99,148,34,window_,reinterpret_cast<HMENU>(minimizeCommand),instance,nullptr);
            const auto quit=CreateWindowW(L"BUTTON",L"Выход",WS_CHILD|WS_VISIBLE|WS_TABSTOP,
                174,99,86,34,window_,reinterpret_cast<HMENU>(exitCommand),instance,nullptr);
            const auto font=reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT));
            for (const auto control : {status_,minimize_,quit}) SendMessageW(control,WM_SETFONT,font,TRUE);
            return 0;
        }
        case WM_SYSCOMMAND:
            if ((wp&0xfff0)==SC_MINIMIZE && (iconAdded_ || !closing_)) {
                if (!iconAdded_) addIcon();
                if (iconAdded_) {
                    ShowWindow(window_,SW_HIDE);
                    return 0;
                }
            }
            break;
        case WM_CLOSE:
            if (!closing_) {
                if (workerRunning_) hide();
                else exit();
            }
            return 0;
        case WM_COMMAND:
            if (LOWORD(wp)==minimizeCommand && !closing_) hide();
            if (LOWORD(wp)==exitCommand) exit();
            return 0;
        case trayMessage:
            if (lp==WM_LBUTTONUP) show();
            if (lp==WM_RBUTTONUP) menu();
            return 0;
        case refreshMessage:
            if (!closing_) {
                const std::lock_guard lock(statusLock_);
                SetWindowTextW(status_,latest_.c_str());
            }
            return 0;
        case workerFinished:
            workerRunning_=false;
            workerResult_=static_cast<int>(wp);
            if (closing_) DestroyWindow(window_);
            else if (workerResult_!=0) show();
            return 0;
        case WM_DESTROY: {
            SetEvent(stop_);
            auto data=iconData();
            Shell_NotifyIconW(NIM_DELETE,&data);
            PostQuitMessage(0);
            return 0;
        }
        }
        return DefWindowProcW(window_,message,wp,lp);
    }
};
