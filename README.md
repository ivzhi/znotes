# znotes

Лёгкий нативный текстовый редактор для macOS на Swift и AppKit. Вкладки, в том числе безымянные и несохранённые, восстанавливаются после выхода и аварийного завершения. Есть блочное выделение, несколько курсоров, поиск и замена с регулярными выражениями, встроенный терминал и нативные плагины на Rust, Swift или C.

## Скачать

Готовые файлы — на странице **[Releases](https://github.com/ivzhi/znotes/releases)**. Нужен Mac с Apple Silicon и macOS 14 или новее. Xcode, Rust и аккаунт GitHub не нужны.

**Приложение:**

1. Скачайте `znotes-<версия>-arm64.dmg`, откройте и перетащите znotes в «Программы» (Applications).
2. Откройте znotes. Первый запуск macOS заблокирует: у приложения нет подписи Apple Developer ID. Нажмите «Готово» (в macOS 14 — «Отменить»).
3. Откройте «Системные настройки» → «Конфиденциальность и безопасность», внизу нажмите «Всё равно открыть» и подтвердите.

**Плагины.** Markdown и языки интерфейса уже встроены. Остальные ставятся отдельно, сейчас это [CSV](znotes/plugins/csv/README.md):

1. Скачайте архив плагина, например `dev.znotes.csv-<версия>-arm64.zip`, и распакуйте его.
2. В znotes: «Плагины» → «Управление плагинами…» → «Установить из папки…», выберите распакованную папку.

## Сборка

Код приложения, подробное описание и документация — в папке [`znotes/`](znotes/README.md). Как написать плагин: [Rust SDK](znotes/docs/plugins/rust-sdk.md), [Swift](znotes/docs/plugins/swift.md), [C ABI](znotes/docs/plugins/api.md).

Нужны Mac с Apple Silicon, macOS 14 или новее, Xcode и `cargo` (stable): встроенный плагин Markdown написан на Rust. Для Rust SDK — ещё `cargo-generate`.

```sh
cd znotes
make app      # build/znotes.app
make dmg      # образ для установки, build/znotes-<версия>-arm64.dmg
make dist     # все файлы релиза, build/dist/
make run      # собрать и открыть
make install  # установить в /Applications и добавить команду znotes
make test     # юнит- и E2E-тесты
```

## Лицензия

Copyright (c) 2026 ivzhi

[WTFPL](LICENSE) версии 2.
