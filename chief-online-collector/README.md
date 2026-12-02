# Онлайн шефов Platinum

Windows-сборщик сверяет список игроков через модуль PoliceScript. Для найденного шефа он читает заголовок `/и ID` до отрисовки. Совпадающий диалог перехватывается, пункты меню не выбираются. Отметка `VIP` необязательна. При статусе «Отошёл» или неоднозначном заголовке начисление пропускается. Подсчёт ведётся по одному подтверждённому присутствию в час, по 0,5 АШ.

## Подключение на Windows

1. Распакуйте приложение и откройте отдельную копию исходников из предоставленного `PoliceScript.zip`.
2. В корне этой копии примените команду `git apply --check путь\к\PoliceScript-online.patch`, затем `git apply путь\к\PoliceScript-online.patch`.
3. Соберите обновлённый PoliceScript командой `build.cmd`. Используется штатная сборка проекта с .NET 8 SDK и Visual Studio 2022 Build Tools с поддержкой C++ Win32. Запускайте `DIST\PoliceScript.exe` после закрытия прежнего PoliceScript и перезапуска SA-MP.
4. Положите действующий `chief-collector.key` из раздела «Руководство полиции» рядом с `chief-online-collector.exe`. Один ключ можно использовать для обоих сборщиков.
5. Подключитесь к Platinum в одном окне игры, оставьте обновлённый PoliceScript запущенным и откройте сборщик. Крестик сворачивает его в трей. Остановить сбор можно через «Выход» в меню значка.

Сборщик проверяет подключение к Platinum по стандартному чатлогу SA-MP. При открытом игровом чате или стороннем диалоге он повторяет проверку позднее.

## Сборка сборщика

Из корня репозитория с llvm-mingw:

```sh
x86_64-w64-mingw32-windres chief-collector/collector.rc -I chief-collector -O coff -o collector-icon.o
x86_64-w64-mingw32-clang++ -std=c++20 -O2 -static -municode -mwindows -Wl,--strip-all chief-online-collector/main.cpp collector-icon.o -lwinhttp -lshell32 -lole32 -luuid -luser32 -lgdi32 -o chief-online-collector.exe
```
