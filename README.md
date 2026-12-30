# znotes

Лёгкий нативный текстовый редактор для macOS на Swift и AppKit. Вкладки, в том числе безымянные и несохранённые, восстанавливаются после выхода и аварийного завершения. Есть блочное выделение, несколько курсоров, поиск и замена с регулярными выражениями, встроенный терминал и нативные плагины на Rust, Swift или C.

Код приложения, подробное описание и документация — в папке [`znotes/`](znotes/README.md). Как написать плагин: [Rust SDK](znotes/docs/plugins/rust-sdk.md), [Swift](znotes/docs/plugins/swift.md), [C ABI](znotes/docs/plugins/api.md).

## Требования

- Mac с Apple Silicon, macOS 14 или новее.
- Для сборки и тестов — Xcode.
- Для Rust SDK и плагинов на Rust — `cargo` (stable) и `cargo-generate`. Самому приложению они не нужны.

## Сборка

```sh
cd znotes
make app      # build/znotes.app
make dmg      # образ для установки, build/znotes-<версия>-arm64.dmg
make run      # собрать и открыть
make install  # установить в /Applications и добавить команду znotes
make test     # юнит- и E2E-тесты
```

## Лицензия

Copyright (c) 2026 ivzhi

[WTFPL](LICENSE) версии 2.
