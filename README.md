# zapret-discord-youtube 2.0.0 + ZAPRET ULTRA

Локальная сборка на базе `zapret-discord-youtube 2.0.0` с надстройкой **ZAPRET ULTRA**:
усиленные стратегии, автопилот, watchdog/самолечение, панель управления и диагностика.

Подробная документация по надстройке: [`ultra/README.md`](ultra/README.md).

## Быстрый старт (от имени администратора)

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File ultra\zapret-ultra.ps1 menu
```

## Теперь можно спокойно сидеть с VPN — zapret и Happ больше не конфликтуют

Раньше старый `utils\happ-zapret-sync.ps1` при подключении Happ постоянно перезапускал `zapret`,
из-за чего рвался активный TLS (`Error: EPROTO`). Теперь этой проблемы нет: трафик VPN
вообще не попадает в перехват `zapret`, поэтому можно одновременно сидеть с Happ VPN
и пользоваться обходом без обрывов соединений.

`ultra\happ-sync.ps1` исключает на уровне WinDivert-фильтра:
- интерфейс TUN Happ (`ifIdx != <индекс happ-xray>`) — весь трафик через VPN не перехватывается;
- подсети нод `xray.exe`;
- ручные исключения из `lists\ipset-exclude-user.txt.manual`.

Фильтр подключается автоматически при установке любой стратегии через
`--wf-raw-filter=@"..\lists\windivert-happ-exclude.wf"` и **не требует автоматических рестартов** `zapret`.
Watchdog тоже не меняет стратегии, пока включён Happ.

Исходный `utils\happ-zapret-sync.ps1` сохранён в `ultra\backup\happ-zapret-sync.ps1.orig`,
исходная конфигурация сервиса — в `ultra\backup\original-service.json`.
