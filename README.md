# FujiSync

Нативное приложение для строки меню macOS, которое импортирует фотографии с оригинальной Fujifilm X‑T30 по Wi‑Fi. По умолчанию выбирает сегодняшние JPEG и RAF, пропускает уже импортированные файлы и сохраняет оригиналы в `~/Pictures/Fujifilm/год/месяц/день/`.

Требуется macOS 14 или новее. Бинарная сборка поддерживает Apple Silicon и Intel. Обе реализации Wi‑Fi проверены на локальном тестовом сервере. Совместимость с физической X‑T30 ещё предстоит подтвердить.

## Быстрый тест без камеры

1. Скачайте универсальный DMG из [Releases](https://github.com/DKunin/fujisync/releases) и перетащите FujiSync в «Программы». Сборка подписана ad hoc. Если Gatekeeper блокирует запуск, воспользуйтесь сборкой из исходников ниже.
2. Запустите деморежим из Терминала.

   ```sh
   open -n /Applications/FujiSync.app --args --simulate
   ```

3. Нажмите значок камеры в строке меню. Убедитесь, что выбран фильтр **Today**, затем нажмите **Download**. При первом запуске ожидаются два сохранённых файла и один пропущенный дубликат.
4. Откройте **Import History**. Выберите сеанс и нажмите **Open Folder**. Деморежим использует отдельную историю и папку `~/Pictures/FujiSync Demo/`. Демонстрационный JPEG открывается в «Просмотре». RAF и видео в деморежиме содержат тестовые данные.

## Проверка с оригинальной X‑T30

1. Завершите деморежим через **Quit** и откройте FujiSync обычным способом. Разрешите доступ к локальной сети, если macOS его запросит.
2. Снимите свежую пару JPEG+RAF. В меню камеры **SET UP → CONNECTION SETTING → Bluetooth/SMARTPHONE SETTING** отключите **RESIZE IMAGE FOR SMARTPHONE H**.
3. Нажмите Playback, затем **MENU/OK → WIRELESS COMMUNICATION**. Если виден выбор режима, откройте просмотр снимков. Для нового клиента при необходимости нажмите **OK (CHANGE)**.
4. Подключите Mac к сети самой камеры в меню Wi‑Fi macOS. Нажмите **Connect** в FujiSync и подтвердите доступ на камере. Дождитесь количества файлов в интерфейсе, нажмите **Download**, проверьте историю и размер JPEG.
5. Если RAF не отображается, проверьте второй режим. Подключите камеру и Mac к одной сети. В FujiSync откройте **Settings → Camera → Register for PC AutoSave**. На камере выберите **SET UP → CONNECTION SETTING → PC AUTO SAVE → PC AUTO SAVE SETTING → MANUAL SETUP → SELECT FROM NETWORK LIST**. Выберите ту же сеть и подтвердите компьютер на камере. Затем запустите **Playback → MENU/OK → PC AUTO SAVE** и выберите сохранённый компьютер.
6. Сравните SHA-256 импортированных JPEG и RAF с копиями с SD-карты через `shasum -a 256`. Для проверки повторного импорта переподключитесь к камере. Для проверки восстановления прервите Wi‑Fi во время передачи крупного файла, снова запустите беспроводной режим и повторите импорт.

Настройки камеры приведены по [руководству X‑T30 по подключению](https://fujifilm-dsc.com/en/manual/x-t30/menu_setup/connection_setting/index.html) и [меню просмотра](https://fujifilm-dsc.com/en/manual/x-t30/playback/menu_playback/index.html). Дополнительные сценарии описаны в [CAMERA_PROTOCOL.md](CAMERA_PROTOCOL.md).

## Сборка и тесты

Нужны Xcode 15.3 или новее и инструменты командной строки Xcode. Платная учётная запись Apple Developer для локальной сборки не требуется.

```sh
git clone https://github.com/DKunin/fujisync.git
cd fujisync
./Scripts/build.sh
open -n build/Xcode/Build/Products/Release/FujiSync.app --args --simulate
```

Для проверок выполните `swift test`. Откройте `FujiSync.xcodeproj` для запуска из Xcode. Инструкции для диагностической утилиты, сборки DMG и необязательной нотаризации находятся в [DEVELOPMENT.md](DEVELOPMENT.md).
