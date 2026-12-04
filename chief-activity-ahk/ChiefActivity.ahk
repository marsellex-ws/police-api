#Requires AutoHotkey v1.1.33+
#NoEnv
#SingleInstance Ignore
#Persistent

collector := new ChiefActivity()
collector.Start()
return

class ChiefActivity {
    Start() {
        this.primaryUrl := "https://pbwgvyhchpzmgqjyqxzv.supabase.co/functions/v1/pd-chief-collector/"
        this.backupUrl := "https://police-api-b2y4.onrender.com/api/portal/chiefs/"
        this.baseUrl := this.primaryUrl
        this.chatPath := A_MyDocuments "\GTA San Andreas User Files\SAMP\chatlog.txt"
        EnvGet, appData, LOCALAPPDATA
        this.statePath := appData "\PoliceChiefActivityAHK"
        statePath := this.statePath
        FileCreateDir, %statePath%
        this.queuePath := statePath "\pending-news.jsonl"
        this.queue := []
        if (queueFile := FileOpen(this.queuePath, "r", "UTF-8")) {
            while (!queueFile.AtEOF && this.queue.Length() < 200) {
                record := Trim(queueFile.ReadLine(), "`r`n")
                if (record != "")
                    this.queue.Push(record)
            }
            queueFile.Close()
        }

        keyFile := FileOpen(A_ScriptDir "\chief-collector.key", "r", "UTF-8")
        this.key := keyFile ? Trim(keyFile.Read(128), " `t`r`n") : ""
        if (keyFile)
            keyFile.Close()
        if (!RegExMatch(this.key, "^[0-9a-f]{64}$")) {
            MsgBox, 48, Сборщик АШ, Положите действующий chief-collector.key рядом со скриптом.
            ExitApp
        }

        this.offset := -1
        this.anchor := ""
        this.connectedLog := false
        this.platinumEndpoint := false
        this.newsRetry := 0
        this.onlineRetry := 0
        this.staffRetry := 0
        this.reader := new PlatinumRoster()
        this.timer := ObjBindMethod(this, "Tick")
        Menu, Tray, Tip, Сборщик АШ Platinum
        Menu, Tray, NoStandard
        Menu, Tray, Add, Статус, ChiefCollectorStatus
        Menu, Tray, Default, Статус
        Menu, Tray, Add, Локальный чат АШ, ChiefCollectorOpenChat
        Menu, Tray, Add, Проверить связь, ChiefCollectorCheckConnection
        Menu, Tray, Add
        Menu, Tray, Add, Выход, ChiefCollectorExit
        this.Report("Ожидаю чатлог и подключение к Platinum.")
        timer := this.timer
        SetTimer, % timer, 1000
    }

    Tick() {
        if (this.busy)
            return
        this.busy := true
        try {
            this.Poll("diagnostic")
            if (this.invalidKey)
                return
            this.ReadChat()
            this.Poll("news")
            this.Poll("online")
            this.Poll("staff")
            this.Poll("manual")
            if (this.invalidKey)
                return
            if (!IsObject(this.news) && this.queue.Length() && A_TickCount >= this.newsRetry)
                this.SendNews()
            if (!IsObject(this.staff) && A_TickCount >= this.staffRetry)
                this.SendStaffOnline()
            localHour := SubStr(A_NowUTC, 1, 10)
            if (!IsObject(this.online) && this.connectedLog && this.lastHour != localHour && A_TickCount >= this.onlineRetry)
                this.Begin("online", "roster", "GET", "online-collector", "", {localHour: localHour})
        } catch error {
            this.Report("Ошибка сборщика. Повтор через 20 секунд.")
            this.newsRetry := A_TickCount + 20000
            this.onlineRetry := A_TickCount + 20000
            this.staffRetry := A_TickCount + 20000
        } finally {
            this.busy := false
        }
    }

    ReadChat() {
        if (this.queue.Length() >= 200 || !(log := FileOpen(this.chatPath, "r", "CP0")))
            return
        try {
            if (this.offset < 0) {
                ; Learn the current server from the log without replaying old news on startup.
                this.ignoreUntil := log.Length
                this.offset := 0
            } else if (this.offset > log.Length || this.anchor != this.Anchor(log, this.offset)) {
                this.ignoreUntil := 0
                this.offset := 0
                this.connectedLog := false
                this.platinumEndpoint := false
                this.skipLong := false
            }
            log.Pos := this.offset
            size := Min(65536, log.Length - this.offset)
            if (size <= 0)
                return
            VarSetCapacity(bytes, size + 1, 0)
            count := log.RawRead(bytes, size)
            start := 0
            initialQueueSize := this.queue.Length()
            Loop, %count% {
                index := A_Index - 1
                if (NumGet(bytes, index, "UChar") != 10)
                    continue
                if (!this.skipLong && index - start < 4096) {
                    line := this.Decode(&bytes + start, index - start)
                    this.ProcessLine(line, this.offset + A_Index > this.ignoreUntil)
                }
                this.skipLong := false
                start := A_Index
                if (this.queue.Length() >= 200)
                    break
            }
            if (!start && count = 65536) {
                this.skipLong := true
                start := count
            }
            this.offset += start
            this.anchor := this.Anchor(log, this.offset)
            if (this.queue.Length() != initialQueueSize)
                this.SaveQueue()
        } finally {
            log.Close()
        }
    }

    Anchor(log, position) {
        size := Min(48, position)
        log.Pos := position - size
        VarSetCapacity(bytes, size + 1, 0)
        read := log.RawRead(bytes, size)
        result := ""
        Loop, %read%
            result .= Format("{:02x}", NumGet(bytes, A_Index - 1, "UChar"))
        return result
    }

    Decode(address, size) {
        if (!size)
            return ""
        utf8 := DllCall("MultiByteToWideChar", "UInt", 65001, "UInt", 8, "Ptr", address
            , "Int", size, "Ptr", 0, "Int", 0)
        return StrGet(address, size, utf8 ? "UTF-8" : "CP1251")
    }

    ProcessLine(line, isNew) {
        line := Trim(line, " `t`r" Chr(0xFEFF))
        line := RegExReplace(line, "\{[a-zA-Z0-9]{3,8}\}")
        if (!RegExMatch(line, "^\[([01]\d|2[0-3]):([0-5]\d):([0-5]\d)\]\h*(.*)$", parts))
            return
        message := parts4
        if (RegExMatch(message, "i)^SA-MP .*Запущен")) {
            this.connectedLog := false
            this.platinumEndpoint := false
        } else if (RegExMatch(message, "i)^(Подключение к|Connecting to)\h+")) {
            this.connectedLog := false
            this.platinumEndpoint := RegExMatch(message, "i)^(Подключение к|Connecting to)\h+185\.71\.66\.21:7771(?:\D|$)")
        } else if (RegExMatch(message, "i)^(Подключ[её]н к|Connected to)\h+")) {
            this.connectedLog := this.platinumEndpoint && InStr(message, "Absolute Role Play | Platinum")
        } else if (RegExMatch(message, "i)^(Disconnected|Lost connection|Server closed the connection|Потеряно соединение|Сервер закрыл соединение|Отключ[её]н от сервера|Переподключение)")) {
            this.connectedLog := false
        }
        if (isNew && this.connectedLog) {
            record := this.NewsRecord(line, message, parts1 parts2 parts3)
            if (record != "")
                this.queue.Push(record)
        }
    }

    NewsRecord(line, message, clock) {
        if (StrLen(line) > 850
            || !RegExMatch(message, "i)^\[Гос\.\h*Новости\h+Полиция\h+(Лос[\h–-]+Сантос|Сан[\h–-]+Фиерро|Лас[\h–-]+Вентурас)\h*\]\h*[^:\[\]]{2,64}:\h*\S"))
            return ""
        at := this.UtcFromMoscow(clock)
        return "{" this.Quote("line") ":" this.Quote(line) "," this.Quote("at") ":" this.Quote(at) "}"
    }

    UtcFromMoscow(clock) {
        nowMoscow := A_NowUTC
        EnvAdd, nowMoscow, 3, Hours
        grace := nowMoscow
        EnvAdd, grace, 2, Minutes
        at := SubStr(nowMoscow, 1, 8) clock
        if (at > grace)
            EnvAdd, at, -1, Days
        EnvAdd, at, -3, Hours
        return RegExReplace(at, "^(\d{4})(\d\d)(\d\d)(\d\d)(\d\d)(\d\d)$", "$1-$2-$3T$4:$5:$6Z")
    }

    SaveQueue() {
        temp := this.queuePath ".tmp"
        if (!(file := FileOpen(temp, "w", "UTF-8-RAW")))
            return
        for _, record in this.queue
            file.Write(record "`n")
        file.Close()
        destination := this.queuePath
        FileMove, %temp%, %destination%, 1
    }

    Quote(text) {
        slash := Chr(92), q := Chr(34)
        text := StrReplace(text, slash, slash slash)
        text := StrReplace(text, q, slash q)
        text := RegExReplace(text, "[\x00-\x1f]", " ")
        return q text q
    }

    Bytes(text) {
        size := StrPut(text, "UTF-8") - 1
        VarSetCapacity(buffer, size + 1, 0)
        StrPut(text, &buffer, size + 1, "UTF-8")
        result := ComObjArray(0x11, size)
        Loop, %size%
            result[A_Index - 1] := NumGet(buffer, A_Index - 1, "UChar")
        return result
    }

    Begin(channel, kind, method, route, payload, detail, endpoint := "", retried := false) {
        if (endpoint = "")
            endpoint := this.baseUrl
        edge := endpoint = this.primaryUrl
        pending := {kind: kind, method: method, route: route, payload: payload, detail: detail, endpoint: endpoint
            , retried: retried, expires: A_TickCount + (edge ? 39000 : 95000)}
        try {
            request := ComObjCreate("WinHttp.WinHttpRequest.5.1")
            request.SetTimeouts(8000, 10000, 10000, edge ? 18000 : 65000)
            request.Open(method, endpoint route, true)
            request.Option(6) := false
            request.SetRequestHeader("Authorization", "Bearer " this.key)
            if (method = "POST") {
                request.SetRequestHeader("Content-Type", "application/json; charset=utf-8")
                request.Send(this.Bytes(payload))
            } else {
                request.Send()
            }
            pending.request := request
            this[channel] := pending
        } catch error {
            if (!this.TryBackup(channel, pending))
                this.RequestFailure(channel, this.TransportMessage(this.TransportErrorCode(error)))
        }
    }

    TryBackup(channel, pending) {
        if (pending.retried || this.backupUrl = "")
            return false
        other := pending.endpoint = this.primaryUrl ? this.backupUrl : this.primaryUrl
        if (other = "" || other = pending.endpoint)
            return false
        this.Begin(channel, pending.kind, pending.method, pending.route, pending.payload, pending.detail, other, true)
        return true
    }

    Poll(channel) {
        pending := this[channel]
        if (!IsObject(pending))
            return
        completed := false
        status := 0
        body := ""
        try {
            completed := pending.request.WaitForResponse(0)
            status := pending.request.Status
            body := pending.request.ResponseText
            if (status = 200 && !completed && pending.method = "GET") {
                expected := Trim(pending.request.GetResponseHeader("Content-Length"), " `t`r`n")
                if (!RegExMatch(expected, "^\d+$") || (StrPut(body, "UTF-8") - 1) != (expected + 0))
                    status := 0
            }
        } catch error {
            code := this.TransportErrorCode(error)
            ; A status or header can be unavailable while a background request is still in flight.
            if (code && code != 12019 && code != 12101 && code != 12150)
                pending.errorCode := code
            if (status = 200)
                status := 0
        }
        if (status = 200 && pending.method = "POST" && !RegExMatch(body, "s)^\s*\{.*\}\s*$"))
            status := 0
        if (!status && !completed && !pending.errorCode && A_TickCount < pending.expires)
            return
        if (!status && !completed)
            try pending.request.Abort()
        this.Delete(channel)
        if ((!status || status >= 500) && this.TryBackup(channel, pending))
            return
        if (status = 200)
            this.baseUrl := pending.endpoint
        if (!status) {
            failure := pending.errorCode ? this.TransportMessage(pending.errorCode)
                : completed ? "API вернул неполный ответ" : "истекло время ожидания ответа API"
            this.RequestFailure(channel, failure)
            return
        }
        if (channel = "diagnostic") {
            if (status = 200)
                this.LocalMessage("Связь с сайтом есть. Ключ принят." (pending.endpoint = this.primaryUrl ? " Маршрут Supabase." : pending.endpoint = this.backupUrl ? " Маршрут Render." : ""))
            else
                this.RequestFailure(channel, this.HttpFailure(status))
            return
        }
        if (channel = "manual") {
            try this.ManualResponse(status, body, pending)
            catch error
                this.LocalMessage("Сайт: ошибка проверки команды.")
            return
        }
        if (status = 401 || status = 403) {
            this.invalidKey := true
            this.Report("Ключ сборщика недействителен. Замените файл и перезапустите AHK.")
        } else if (status != 200) {
            this.RequestFailure(channel, this.HttpFailure(status))
        } else if (pending.kind = "news") {
            this.queue.RemoveAt(1, pending.detail.count)
            this.SaveQueue()
            this.Report("Госновости обработаны. " this.CreditStatus(body))
        } else if (pending.kind = "staff") {
            this.staffRetry := pending.detail.next
            this.Report("Сотрудников в сети: " pending.detail.count ". Сайт получил замер.")
        } else if (pending.kind = "roster") {
            this.CheckOnline(body, pending.detail.localHour)
        } else if (pending.kind = "online") {
            this.lastHour := pending.detail.localHour
            this.Report("Проверка онлайна завершена. " this.CreditStatus(body))
        }
    }

    TransportErrorCode(error) {
        if (!RegExMatch(error.Message " " error.Extra, "i)\b(?:0x)?8007([0-9a-f]{4})\b", match))
            return 0
        return DllCall("msvcrt\wcstoul", "WStr", match1, "Ptr", 0, "Int", 16, "CDecl UInt")
    }

    TransportMessage(code) {
        static reasons := {12002:"тайм-аут ответа API", 12007:"адрес API не найден (DNS)"
            , 12029:"не удалось подключиться к API", 12030:"соединение с API прервано"
            , 12157:"ошибка защищённого соединения", 12175:"ошибка сертификата HTTPS"}
        return (reasons.HasKey(code) ? reasons[code] : "сбой соединения с API") (code ? " (WinHTTP " code ")" : "")
    }

    HttpFailure(status) {
        if (status = 401 || status = 403)
            return "сервер отклонил ключ (HTTP " status ")"
        return "сервер ответил HTTP " status
    }

    RequestFailure(channel, reason) {
        if (channel = "manual" || channel = "diagnostic") {
            this.LocalMessage("Сайт: " reason ".")
        } else {
            this[channel "Retry"] := A_TickCount + 20000
            activity := channel = "news" ? "Госновости" : channel = "staff" ? "Сотрудники в сети" : "Онлайн"
            this.Report(activity ": " reason ". Повтор через 20 секунд.")
        }
    }

    CheckConnection() {
        this.ShowTestChat()
        if (IsObject(this.diagnostic))
            return
        this.LocalMessage("Проверяю связь с сайтом и ключ сборщика…")
        this.Begin("diagnostic", "diagnostic", "GET", "online-collector", "", {})
    }

    CreditStatus(body) {
        count := this.ResponseNumber(body, "credited")
        return count != "" ? "Начислений: " count "." : ""
    }

    ResponseNumber(body, field) {
        needle := Chr(34) field Chr(34) "\s*:\s*(\d+)"
        return RegExMatch(body, needle, hit) ? hit1 : ""
    }

    SendNews() {
        count := Min(this.queue.Length(), 12)
        items := ""
        Loop, %count%
            items .= (A_Index = 1 ? "" : ",") this.queue[A_Index]
        this.Begin("news", "news", "POST", "collector", "{" this.Quote("lines") ":[" items "]}", {count: count})
    }

    SendStaffOnline() {
        count := this.reader.Snapshot(true)
        if (!RegExMatch(count, "^\d+$")) {
            this.staffRetry := A_TickCount + 20000
            return
        }
        payload := "{" this.Quote("count") ":" count "}"
        this.Begin("staff", "staff", "POST", "staff-online", payload, {count: count, next: A_TickCount + 300000})
    }

    CheckOnline(payload, localHour) {
        if (!this.connectedLog)
            return
        rows := StrSplit(RTrim(payload, "`r`n"), "`n", "`r")
        if (!rows.Length() || !RegExMatch(rows[1], "^\d+$")) {
            this.onlineRetry := A_TickCount + 20000
            return
        }
        roster := this.reader.Snapshot()
        if (!IsObject(roster)) {
            this.onlineRetry := A_TickCount + 30000
            this.Report("Ожидаю доступ к списку игроков Platinum.")
            return
        }
        items := ""
        for index, row in rows {
            if (index = 1)
                continue
            fields := StrSplit(row, "`t")
            if (fields.Length() != 3 || !RegExMatch(fields[1], "^(LSPD|SFPD|LVPD)$")
                || !RegExMatch(fields[2], "^\d{1,20}$"))
                continue
            id := this.reader.GetPlayerIdByName(roster, fields[3], player)
            if (id < 0)
                continue
            items .= (items = "" ? "" : ",") this.OnlineItem(fields, player)
        }
        if (items = "") {
            this.lastHour := localHour
            this.Report("Почасовая проверка: шефы не найдены в списке игроков.")
            return
        }
        body := this.OnlineBody(rows[1], items)
        this.Begin("online", "online", "POST", "online-collector", body, {localHour: localHour})
    }

    OnlineItem(fields, player) {
        return "{" this.Quote("department") ":" this.Quote(fields[1]) ","
            . this.Quote("account") ":" this.Quote(fields[2]) ","
            . this.Quote("nickname") ":" this.Quote(fields[3]) ","
            . this.Quote("observedNickname") ":" this.Quote(player.nickname) ","
            . this.Quote("id") ":" player.id "}"
    }

    OnlineBody(hour, items) {
        return "{" this.Quote("source") ":" this.Quote("ahk-player-list") ","
            . this.Quote("hour") ":" hour "," this.Quote("players") ":[" items "]}"
    }

    ShowTestChat() {
        if (!this.testChat) {
            Gui, ChiefTest:New, +Hwndframe +MinimizeBox, Локальный чат АШ
            Gui, ChiefTest:Font, s10, Segoe UI
            Gui, ChiefTest:Add, Edit, r10 w575 ReadOnly -Wrap HScroll +Hwndhistory
            Gui, ChiefTest:Add, Edit, w455 +Hwndinput
            Gui, ChiefTest:Add, Button, x+8 yp w110 Default gChiefCollectorSubmit, Проверить
            this.testChat := frame
            this.testHistory := history
            this.testInput := input
            if (this.history = "")
                this.LocalMessage("Команды .онллс, .онлсф, .онллв, .собеслс, .собессф, .собеслв, .мплс, .мпсф, .мплв, .таб ID")
        }
        widget := this.testHistory
        GuiControl, ChiefTest:, %widget%, % this.history
        Gui, ChiefTest:Show
        widget := this.testInput
        GuiControl, ChiefTest:Focus, %widget%
    }

    SubmitTestChat() {
        widget := this.testInput
        GuiControlGet, command, ChiefTest:, %widget%
        GuiControl, ChiefTest:, %widget%,
        this.ManualCommand(command)
    }

    LocalMessage(text) {
        this.history := SubStr(this.history text "`r`n", -7500)
        if (this.testHistory) {
            widget := this.testHistory
            GuiControl, ChiefTest:, %widget%, % this.history
            SendMessage, 0xB1, -1, -1,, ahk_id %widget%
            SendMessage, 0xB7, 0, 0,, ahk_id %widget%
        }
        this.Report(text)
    }

    ManualCommand(text) {
        text := Trim(text, " `t`r`n")
        if (text = "")
            return
        if (RegExMatch(text, "i)^\.?таб\h+(\d{1,4})$", slot) && slot1 < 1004) {
            this.ShowTabPlayer(slot1 + 0)
            return
        }
        if (!RegExMatch(text, "i)^\.?(онл|собес|мп)(лс|сф|лв)$", command)) {
            this.LocalMessage("Команда не найдена. Например, .онллс или .собеслс")
            return
        }
        if (this.invalidKey || IsObject(this.manual)) {
            this.LocalMessage(this.invalidKey ? "Проверьте ключ сборщика." : "Дождитесь ответа на предыдущую команду.")
            return
        }
        static departments := {"лс":"LSPD", "сф":"SFPD", "лв":"LVPD"}
        StringLower, kind, command1
        StringLower, suffix, command2
        this.LocalMessage("> ." kind suffix)
        detail := {kind: kind, department: departments[suffix]}
        try this.Begin("manual", "manual-roster", "GET", "online-collector", "", detail)
        catch error
            this.LocalMessage("Сайт: не удалось отправить запрос.")
    }

    ShowTabPlayer(id) {
        details := {slots: {}, read: 0}
        roster := this.reader.Snapshot(false, details)
        if (!IsObject(roster))
            return this.LocalMessage("Игровой список Platinum недоступен.")
        if (details.slots.HasKey(id))
            status := details.slots[id]
        else
            status := "записи нет в списке клиента"
        this.LocalMessage("Tab ID " id ": " status ". Прочитано ников: " details.read ".")
    }

    ManualResponse(status, body, pending) {
        if (status != 200) {
            if (status = 409)
                this.LocalMessage("Сайт: проверь назначение шефа, номер аккаунта и дату назначения.")
            else if (status = 422)
                this.LocalMessage("Сайт: запись не распознана.")
            else
                this.RequestFailure("manual", this.HttpFailure(status))
            return
        }
        if (pending.kind != "manual-roster") {
            if (this.ResponseNumber(body, "credited") != 1
                || !RegExMatch(body, Chr(34) "points" Chr(34) "\s*:\s*(\d+(?:\.\d+)?)", score)) {
                this.LocalMessage("Сайт: нет подтверждения начисления.")
                return
            }
            points := StrReplace(RegExReplace(score1, "\.0+$"), ".", ",")
            replayed := RegExMatch(body, Chr(34) "replayed" Chr(34) "\s*:\s*true")
            this.LocalMessage("Сайт: " (replayed ? "ранее начислено " : "начислено ") points " АШ.")
            return
        }
        detail := pending.detail
        rows := StrSplit(RTrim(body, "`r`n"), "`n", "`r")
        if (!RegExMatch(rows[1], "^\d+$"))
            return this.LocalMessage("Сайт: список шефов не получен.")

        selected := ""
        for index, row in rows {
            if (index = 1)
                continue
            fields := StrSplit(row, "`t")
            if (fields.Length() = 3 && fields[1] = detail.department && RegExMatch(fields[2], "^\d{1,20}$"))
                selected := fields
        }
        if (!IsObject(selected))
            return this.LocalMessage("Сайт: у " detail.department " нет назначенного шефа.")

        if (detail.kind = "онл") {
            details := {slots: {}, read: 0}
            roster := this.reader.Snapshot(false, details)
            if (!IsObject(roster))
                return this.LocalMessage("Игровой список Platinum недоступен.")
            id := this.reader.GetPlayerIdByName(roster, selected[3], player)
            if (id < 0)
                return this.LocalMessage(selected[3] " не найден по нику (ID -1). Прочитано ников: " details.read ". Проверь .таб ID.")
            this.LocalMessage(selected[3] " в сети, ID " id ".")
            this.SendManualCredit(detail, selected, "player", this.OnlineItem(selected, player))
            return
        }

        static cities := {LSPD: "Лос Сантос", SFPD: "Сан Фиерро", LVPD: "Лас Вентурас"}
        nowMoscow := A_NowUTC
        EnvAdd, nowMoscow, 3, Hours
        clock := SubStr(nowMoscow, 9, 6)
        time := RegExReplace(clock, "^(..)(..)(..)$", "$1:$2:$3")
        headline := detail.kind = "собес" ? "Собеседование началось. [ТЕСТ]" : "МП: проверка начисления. [ТЕСТ]"
        message := "[Гос.Новости Полиция " cities[detail.department] "] " selected[3] ": " headline
        line := "[" time "] " message
        record := this.NewsRecord(line, message, clock)
        if (record = "")
            return this.LocalMessage("Тестовая строка не прошла фильтр госновостей.")
        this.LocalMessage(line)
        this.SendManualCredit(detail, selected, "news", record)
    }

    SendManualCredit(detail, selected, field, evidence) {
        VarSetCapacity(guid, 16, 0)
        VarSetCapacity(wide, 78, 0)
        if (DllCall("ole32\CoCreateGuid", "Ptr", &guid, "Int") != 0
            || !DllCall("ole32\StringFromGUID2", "Ptr", &guid, "Ptr", &wide, "Int", 39, "Int"))
            return this.LocalMessage("Не удалось создать номер запроса.")
        requestId := SubStr(StrGet(&wide, "UTF-16"), 2, 36)
        payload := "{" this.Quote("requestId") ":" this.Quote(requestId) ","
            . this.Quote("department") ":" this.Quote(selected[1]) ","
            . this.Quote("account") ":" this.Quote(selected[2]) ","
            . this.Quote(field) ":" evidence "}"
        this.Begin("manual", "manual-credit", "POST", "manual-credit", payload, detail)
    }

    Report(text) {
        this.status := text
        tip := "Сборщик АШ Platinum`n" text
        Menu, Tray, Tip, %tip%
    }
}

ChiefCollectorStatus:
    MsgBox, 64, Сборщик АШ Platinum, % collector.status
return

^+F10::
ChiefCollectorOpenChat:
    collector.ShowTestChat()
return

ChiefCollectorCheckConnection:
    collector.CheckConnection()
return

ChiefCollectorSubmit:
    collector.SubmitTestChat()
return

ChiefTestGuiClose:
ChiefTestGuiEscape:
    Gui, ChiefTest:Hide
return

ChiefCollectorExit:
    ExitApp
return

; Read-only version of the player-pool lookup used by Police_Script_NewMenu.ahk.
class PlatinumRoster {
    Snapshot(countStaff := false, details := "") {
        WinGet, pid, PID, GTA:SA:MP
        if (!pid) {
            Process, Exist, gta_sa.exe
            pid := ErrorLevel
        }
        if (!pid) {
            Process, Exist, gta-sa.exe
            pid := ErrorLevel
        }
        if (!pid)
            return ""
        process := DllCall("OpenProcess", "UInt", 0x1010, "Int", 0, "UInt", pid, "Ptr")
        if (!process)
            return ""
        try {
            base := this.ModuleBase(pid)
            if (!base)
                return ""
            marker := this.Number(process, base + 0x1036, "UChar")
            layout := this.Layout(marker)
            if (!IsObject(layout))
                return ""

            game := this.Number(process, base + layout.game)
            if (!game || !this.Connected(process, game, layout))
                return ""
            pools := this.Number(process, game + layout.pools)
            pool := pools ? this.Number(process, pools + layout.playerPool) : 0
            if (!pool)
                return ""
            ownId := this.Number(process, pool + layout.localId, "UShort")
            own := this.CString(process, base + layout.username, 25)
            if (own = "" || !RegExMatch(ownId, "^\d+$") || ownId >= 1004)
                return ""
            if (!this.Bytes(process, pool + layout.remotePlayers, 4 * 1004, slots))
                return ""
            if (countStaff && !this.Bytes(process, base + layout.color, 4 * 1004, colors))
                return ""

            result := {}
            if (countStaff)
                count := this.PoliceColor(NumGet(colors, ownId * 4, "UInt")) ? 1 : 0
            else {
                this.Add(result, own, ownId)
                this.TabEntry(details, ownId, own, true)
            }
            Loop, 1004 {
                id := A_Index - 1
                entry := NumGet(slots, id * 4, "UInt")
                if (!entry || id = ownId)
                    continue
                if (countStaff && !this.PoliceColor(NumGet(colors, id * 4, "UInt")))
                    continue
                npc := this.Number(process, entry + layout.npc)
                length := this.Number(process, entry + layout.nameLength)
                if (npc != "" && npc) {
                    this.TabEntry(details, id, "NPC")
                    continue
                }
                if (npc = "" || length < 1 || length > 24) {
                    this.TabEntry(details, id, "данные игрока не прочитаны")
                    continue
                }
                if (countStaff) {
                    count++
                    continue
                }
                nickname := this.PlayerName(process, entry + layout.name, length)
                if (nickname != "") {
                    this.Add(result, nickname, id)
                    this.TabEntry(details, id, nickname, true)
                } else
                    this.TabEntry(details, id, "ник не прочитан")
            }
            return this.Connected(process, game, layout) ? (countStaff ? count : result) : ""
        } finally {
            DllCall("CloseHandle", "Ptr", process)
        }
    }

    PlayerName(process, storage, length) {
        ; std::string chooses inline or heap storage by capacity, even after shortening.
        capacity := this.Number(process, storage + 20)
        if (capacity = "" || capacity < length)
            return ""
        address := capacity <= 15 ? storage : this.Number(process, storage)
        nickname := this.CString(process, address, length + 1)
        return StrLen(nickname) = length ? nickname : ""
    }

    TabEntry(details, id, status, found := false) {
        if (!IsObject(details))
            return
        details.slots[id] := status
        if (found)
            details.read++
    }

    PoliceColor(rgba) {
        return ((rgba >> 8) & 0xFFFFFF) = 0x0033FF
    }

    GetPlayerIdByName(roster, nickname, ByRef player) {
        key := this.NormalizeName(nickname)
        player := roster.HasKey(key) ? roster[key] : {id: -1}
        return player.id
    }

    Add(roster, nickname, id) {
        ; Platinum appends a tag such as " {snw2}" to displayed names.
        nickname := RegExReplace(nickname, "[ _]+\{[a-zA-Z0-9_-]+\}\z")
        key := this.NormalizeName(nickname)
        roster[key] := roster.HasKey(key) ? {id: -1} : {id: id, nickname: nickname}
    }

    NormalizeName(nickname) {
        StringLower, lower, nickname
        return Trim(RegExReplace(lower, "[\s_]+", "_"), "_")
    }

    Connected(process, game, layout) {
        ; CNetGame stores nPort, bLanMode and 100 map icons before nGameState.
        return this.Number(process, game + layout.port + 0x198) = layout.connected
            && this.Number(process, game + layout.port) = 7771
            && this.CString(process, game + layout.ip, 100) = "185.71.66.21"
    }

    Layout(marker) {
        static layouts := {0xD8: {game: 0x21A0F8, username: 0x219A6F, pools: 0x3CD, playerPool: 0x18, localId: 4
            , remotePlayers: 0x2E, nameLength: 0x1C, name: 0x0C, npc: 4, ip: 0x20, port: 0x225, connected: 14, color: 0x216378}
            , 0xA8: {game: 0x21A100, username: 0x219A77, pools: 0x3C5, playerPool: 0x08, localId: 0
            , remotePlayers: 0x26, nameLength: 0x24, name: 0x14, npc: 8, ip: 0x1C, port: 0x221, connected: 5, color: 0x216378}
            , 0x78: {game: 0x2ACA24, username: 0x2AC187, pools: 0x3DE, playerPool: 0x08, localId: 0
            , remotePlayers: 0x26, nameLength: 0x24, name: 0x14, npc: 4, ip: 0x30, port: 0x235, connected: 5, color: 0x18F6C0}}
        return layouts.HasKey(marker) ? layouts[marker] : ""
    }

    ModuleBase(pid) {
        ; MODULEENTRY32W is aligned to the bitness of the AHK interpreter.
        snapshot := DllCall("CreateToolhelp32Snapshot", "UInt", 0x18, "UInt", pid, "Ptr")
        if (!snapshot || snapshot = -1)
            return 0
        size := A_PtrSize = 8 ? 1080 : 1064
        nameOffset := A_PtrSize = 8 ? 48 : 32
        baseOffset := A_PtrSize = 8 ? 24 : 20
        VarSetCapacity(entry, size, 0)
        NumPut(size, entry, 0, "UInt")
        try {
            found := DllCall("Module32FirstW", "Ptr", snapshot, "Ptr", &entry)
            while (found) {
                if (StrGet(&entry + nameOffset, 256, "UTF-16") = "samp.dll")
                    return NumGet(entry, baseOffset, "Ptr")
                found := DllCall("Module32NextW", "Ptr", snapshot, "Ptr", &entry)
            }
            return 0
        } finally {
            DllCall("CloseHandle", "Ptr", snapshot)
        }
    }

    Bytes(process, address, length, ByRef data) {
        if (!address)
            return false
        VarSetCapacity(data, length + 1, 0)
        return DllCall("ReadProcessMemory", "Ptr", process, "Ptr", address, "Ptr", &data
            , "UPtr", length, "UPtr*", read, "Int") && read = length
    }

    Number(process, address, type := "UInt") {
        length := type = "UChar" ? 1 : type = "UShort" ? 2 : 4
        return this.Bytes(process, address, length, data) ? NumGet(data, 0, type) : ""
    }

    CString(process, address, length) {
        if (!this.Bytes(process, address, length, data))
            return ""
        return StrGet(&data, "CP1251")
    }
}
