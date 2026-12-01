# Сборщик госновостей шефов

1. В админке откройте «Руководство полиции» → «Сборщик госновостей».
2. Скачайте `chief-collector.exe` и `chief-collector.key`, положите в одну папку.
3. Запустите программу на ПК с SA-MP. Сбор начинается с новых строк и продолжается в трее. Если чатлог хранится в другой папке, перетащите `chatlog.txt` на EXE.

Кнопка «Свернуть в трей» и крестик прячут окно. Нажмите на значок у часов, чтобы открыть его. Для остановки выберите «Выход» в окне или в меню значка.

Ключ отправляется только API портала по HTTPS. Выпуск нового ключа отключает предыдущий.
Программа читает стандартный чатлог из папки «Документы», поддерживает UTF‑8 и Windows‑1251 и передаёт только полицейские госновости.
Позиция в журнале сохраняется в `%LOCALAPPDATA%\PoliceChiefCollector`.
Время в чатлоге интерпретируется по Москве. Почасовой онлайн отдельно начисляет база по свежим отметкам World Script.

## Сборка

Windows x64, C++20, WinHTTP. Для llvm-mingw:

```sh
x86_64-w64-mingw32-windres collector.rc -O coff -o collector-icon.o
x86_64-w64-mingw32-clang++ -std=c++20 -O2 -static -municode -mwindows -Wl,--strip-all main.cpp collector-icon.o -lwinhttp -lshell32 -lole32 -luuid -luser32 -lgdi32 -o chief-collector.exe
```

Команда `chief-collector.exe --preview chatlog.txt > preview.jsonl` выводит отобранные строки и время события в JSON без отправки. Под Linux режим просмотра можно собрать командой `g++ -std=c++20 main.cpp -o chief-preview`.
