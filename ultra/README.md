# ZAPRET ULTRA

Надстройка над `zapret-discord-youtube 2.0.0` (`bin\winws2.exe` + `lua\zapret-antidpi.lua`).
Не ломает совместимость со штатным `service.bat` и штатными `.bat`-стратегиями.
Версия надстройки — файл `VERSION` в корне (сейчас `2.0.11-ultra`; `status` показывает её же).

## Запуск

От имени администратора в корне папки:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File ultra\zapret-ultra.ps1 menu
```

Или напрямую:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File ultra\zapret-ultra.ps1 status
powershell -NoProfile -ExecutionPolicy Bypass -File ultra\zapret-ultra.ps1 probe
powershell -NoProfile -ExecutionPolicy Bypass -File ultra\zapret-ultra.ps1 install -Strategy "general (ALT)"
powershell -NoProfile -ExecutionPolicy Bypass -File ultra\zapret-ultra.ps1 autopilot
powershell -NoProfile -ExecutionPolicy Bypass -File ultra\zapret-ultra.ps1 diagnose
```

## Команды

| Команда | Что делает |
|---|---|
| `menu` | Интерактивное меню на русском |
| `status` | Сервис, WinDivert, winws2, стратегия, Happ sync, watchdog, автозапуск |
| `probe` | Зонд 8 целей (Discord / YouTube / Google) через `curl.exe` |
| `install -Strategy "имя"` | Ставит стратегию с бэкапом конфига сервиса в `ultra\backup\` |
| `autopilot` | Перебирает стратегии и выбирает лучшую по доступности и задержке |
| `watchdog-start` / `watchdog-stop` | Самолечение сервиса, при повторных сбоях — смена стратегии с откатом; если служба мёртва на всех стратегиях — ротация не чаще раза в 30 мин |
| `autostart -Strategy on\|off\|system` | Автозапуск watchdog: `on` — задача при входе с правами администратора, `system` — задача от SYSTEM при загрузке (работает до входа), `off` — выключить |
| `diagnose` | Диагностика окружения |
| `heal` | Разово найти и вылечить проблемы: сервис (+recovery в Windows), Happ sync/фильтр, DNS, каналы; при необходимости сменить стратегию с откатом |
| `setup` | Развернуть на новой машине: проверить файлы и архитектуру, поставить стратегию по умолчанию, поднять Happ-слой (если он есть), при необходимости прогнать автопилот, включить watchdog и автозапуск, финальная проверка |
| `report` | Собрать пакет диагностики одним zip: статус, конфиг службы, стратегии, хвосты логов, `diagnose` |
| `update-check` | Сравнить локальную `VERSION` с последним релизом на GitHub (watchdog делает это раз в сутки сам) |
| `update` | Обновиться из последнего релиза: скачать архив, накатить файлы, сохранив пользовательские списки/state/бэкапы, перезапустить службу и watchdog (`-DryRun` — только проверка, `-Yes` — без подтверждения) |
| `restore` | Откат к исходному сервису из `ultra\backup\original-service.json` (внимание: исходная служба не содержит Happ-исключение; при активном VPN TUN после отката примените `happ-filter-apply`) |
| `log` | Последние строки `ultra\ultra.log` |
| `happ-sync-start` / `stop` / `restore` | Управление заменой `utils\happ-zapret-sync.ps1` |
| `happ-filter-apply` | Переустановить текущую стратегию с актуальным фильтром Happ |

## Стратегии

* `general (ALT)` — штатная, самая быстрая и стабильная на этой сети (рекомендуется).
* `ULTRA (Adaptive).bat`, `ULTRA (Max).bat` — усиленные стратегии поверх базы 2.0.0.
  `ULTRA (Adaptive)` на этой сети замедляла/рвала соединения, `ULTRA (Max)` прошла зонд 8/8,
  но медленнее `general (ALT)` (≈513 мс против ≈352 мс).

## Теперь можно сидеть с Happ VPN — конфликтов больше нет

Старый `utils\happ-zapret-sync.ps1` (оригинал в `ultra\backup\happ-zapret-sync.ps1.orig`)
постоянно перезапускал `zapret` и рвал активный TLS (`EPROTO`). Заменён на `ultra\happ-sync.ps1`:
**zapret и Happ VPN больше не конфликтуют**, их можно включать и использовать одновременно.

Почему так:
* WinDivert 2.2 **не поддерживает `processId`** на сетевом слое (`NETWORK`), поэтому
  исключить `xray.exe` по PID невозможно (`WinDivertOpen` → err=87).
* `--ipset-exclude` в Lua убирает только десинхронизацию, но пакеты всё равно
  попадают в очередь WinDivert и могут теряться при рестарте сервиса.
* VPN работает через TUN-адаптер (`happ-xray` и т.п.). Исключив сам интерфейс на уровне
  WinDivert-фильтра, мы гарантируем, что трафик VPN вообще не попадёт в перехват `zapret`.
  Исключаются TUN любых VPN — Happ, WireGuard, OpenVPN, Tailscale, ZeroTier и др.
  (определяются по описанию и имени адаптера).

Решение: `ultra\happ-sync.ps1` каждые 15 с обновляет
`lists\windivert-happ-exclude.wf`, который `Install-Strategy` автоматически подключает
через `--wf-raw-filter=@"..\lists\windivert-happ-exclude.wf"`. В файл входят:

1. `ifIdx != <индекс TUN-адаптера>` — **весь трафик через VPN-TUN вообще не перехватывается**;
2. подсети нод Happ (обученные по `xray.exe`);
3. ручные исключения из `lists\ipset-exclude-user.txt.manual`.

Размер фильтра ограничен лимитом WinDivert (переполнение = `err=87`, и `winws2` не стартует):
генератор держит не более 69 тестовых строк с приоритетом coarse-подсетей и исходящих
(`DstAddr`) исключений; лишние входящие точных IP остаются только в Lua-списке
`ipset-exclude-user.txt`, где десинк для них всё равно пропускается.

`happ-sync.ps1` **никогда не перезапускает zapret сам**. Если индекс TUN изменился,
применить новый фильтр можно вручную: `happ-filter-apply`
(безопасно: рестарт не рвёт TLS через TUN).

## Перенос на другую машину

1. Скопируй папку целиком (путь без кириллицы и без OneDrive).
2. От имени администратора запусти:
   ```
   powershell -NoProfile -ExecutionPolicy Bypass -File ultra\zapret-ultra.ps1 setup
   ```
3. `setup` сам поставит службу с актуальными путями (даже если служба от старой папки уже существует), включит watchdog и автозапуск, а если каналы не проходят и VPN выключен — прогонит автопилот.

Требования: Windows 10/11 **x64**, PowerShell 5.1+, права администратора. Для честного подбора стратегии выключи сторонний VPN. Если Defender ругается на `winws2.exe`/`WinDivert` — добавь папку в исключения (`Add-MpPreference -ExclusionPath "<папка>"`).

## Автопилот и Happ

Пока включён Happ TUN, zapret не влияет на трафик через VPN. Поэтому:
* watchdog не крутит стратегии по результатам зонда при активном TUN;
* для честного `autopilot` отключите Happ, сравните стратегии и включите обратно
  (фильтр исключений при этом остаётся совместимым).

## Файлы

* `ultra\zapret-ultra.ps1` — оркестратор / панель / watchdog / автопилот.
* `ultra\happ-sync.ps1`, `ultra\happ-sync.pid`, `ultra\happ-sync.log` — обучение исключений.
* `ultra\state.json` — результаты автопилота.
* `ultra\backup\` — бэкапы конфига сервиса (хранятся последние 20 `service-*.json`) и исходного `happ-zapret-sync.ps1`.
* `lists\windivert-happ-exclude.wf` — текущий WinDivert-фильтр исключений.
* `lists\ipset-exclude-user.txt` — итоговый Lua-список исключений (генерируется автоматически).
  Ручные записи добавляйте в `lists\ipset-exclude-user.txt.manual`.
