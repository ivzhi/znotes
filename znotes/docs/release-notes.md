Нужен Mac с Apple Silicon (M1 или новее) и macOS 14 или новее. [English below](#english)

## Что скачать

- **znotes:** `{dmg}`. Markdown и языки интерфейса уже встроены.
- **Плагины**, которые ставятся отдельно:
{plugins_ru}
- `SHA256SUMS.txt` — контрольные суммы файлов. Проверить: `shasum -a 256 -c SHA256SUMS.txt --ignore-missing` в папке со скачанными файлами.

## Как поставить znotes

1. Откройте `{dmg}` и перетащите znotes в «Программы» (Applications).
2. Откройте znotes. macOS заблокирует первый запуск: приложение не подписано сертификатом Apple Developer ID. Нажмите «Готово» (в macOS 14 — «Отменить»), а не «Переместить в Корзину».
3. Откройте «Системные настройки» → «Конфиденциальность и безопасность», внизу рядом с сообщением о znotes нажмите «Всё равно открыть» и подтвердите. Это нужно один раз для каждой установленной версии.

## Как поставить плагин

1. Скачайте архив и распакуйте его двойным щелчком. Safari может распаковать его сам.
2. В znotes: «Плагины» → «Управление плагинами…» → «Установить из папки…». Выберите распакованную папку, например `{example}`.
3. znotes предупредит, что плагин скачан из интернета. Подтвердите установку. Перезапуск не нужен, для обновления установите новую папку так же.

## English

You need a Mac with Apple Silicon (M1 or newer) and macOS 14 or newer.

### What to download

- **znotes:** `{dmg}`. Markdown and the interface languages are built in.
- **Plugins** that are installed separately:
{plugins_en}
- `SHA256SUMS.txt`: checksums of the files. To check them, run `shasum -a 256 -c SHA256SUMS.txt --ignore-missing` in the folder with the downloads.

### How to install znotes

1. Open `{dmg}` and drag znotes to Applications.
2. Open znotes. macOS blocks the first launch, because the app is not signed with an Apple Developer ID. Click “Done” (“Cancel” in macOS 14), not “Move to Trash”.
3. Open System Settings → Privacy & Security, scroll down to the message about znotes, click “Open Anyway” and confirm. This is needed once for every version you install.

### How to install a plugin

1. Download the archive and double-click it to unpack. Safari may unpack it by itself.
2. In znotes: Plugins → Manage Plugins… → Install from Folder…. Choose the unpacked folder, for example `{example}`.
3. znotes warns that the plugin was downloaded from the internet. Confirm the installation. No restart is needed; to update a plugin, install its new folder the same way.
