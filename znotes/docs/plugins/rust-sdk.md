# Rust SDK `znotes-plugin`

Код: `sdk/rust/` (cargo workspace): `znotes-plugin` (SDK), `examples/uppercase` (пример), `template/` (шаблон `cargo generate`). Обязательных зависимостей нет; `objc2` подключает только необязательный `appkit`.

## Новый плагин

```sh
cargo install cargo-generate
cargo generate --path znotes/sdk/rust/template --name hello
cd hello && ./build.sh          # → dist/hello/ (plugin.json + libhello.dylib)
```

Шаблон спрашивает `id` плагина и путь к `znotes/sdk/rust/znotes-plugin`. С пустым путём зависимость берётся из git-репозитория. Готовую папку `dist/hello/` ставят через «Плагины › Управление плагинами… › Установить из папки…».

Пример из репозитория: `make example-plugin` → `sdk/rust/examples/uppercase/dist/uppercase/`.

## Плагин

```rust
use znotes_plugin::*;

struct Upper;

impl Plugin for Upper {
    fn init(host: Host) -> Result<Self> {
        host.register_command(&Command::new("upper", "В верхний регистр", "Uppercase").shortcut("ctrl+option+cmd+u"))?;
        host.set_toolbar(None, &[ToolbarItem::button("upper-button", "В верхний регистр", "upper").symbol("textformat.size.larger")])?;
        Ok(Upper)
    }

    fn on_command(&mut self, _host: Host, id: &str, doc: Option<Doc>) -> Result<()> {
        let (Some(doc), "upper") = (doc, id) else { return Err(Error::PLUGIN) };
        let rev = doc.info()?.rev;
        let mut edits = Vec::new();
        for r in doc.selection()?.ranges {
            edits.push(Edit::new(r, doc.text_range(r)?.to_uppercase()));
        }
        doc.apply_edits(rev, &edits, "В верхний регистр") // один шаг Undo
    }
}

znotes_plugin!(Upper);
```

- Пример `uppercase` по умолчанию без шортката: кнопка в тулбаре и пункт меню. Шорткат задаётся в менеджере плагинов настройкой `shortcut` (например `ctrl+option+cmd+u`) и применяется сразу: плагин перерегистрирует команду на `Event::SettingsChanged`.
- `znotes_plugin!(T)` экспортирует `znotes_plugin_abi_version`, `znotes_plugin_abi_draft_revision` и `znotes_plugin_entry_v1`. Используйте его один раз на библиотеку. Ревизия в SDK финальная: собранный плагин работает и в следующих версиях znotes ([совместимость](api.md#совместимость)).
- `Plugin::init` вызывается при каждом включении и создаёт **новый** объект. `Drop` выполняется при выключении (после `deinit`). При выходе из znotes приходит `Event::AppWillTerminate`, `deinit` не вызывается.
- `on_event` получает `Event`: `DocAttached`, `TextChanged { doc, rev, range, text }`, `SelectionChanged`, `ActiveDocChanged`, `DidSave`, `Scroll(doc)`, `PanelResized`, `PanelVisibility`, `PanelDestroyed`, `SettingsChanged { key }`, `Widget`, `HostCommandDone`, `AppWillTerminate`, а неизвестные типы — как `Other`.
- `Err(Error::PLUGIN)` — «нечего делать», плагин остаётся включённым. Ошибки хоста (`Error::STALE_REV` и т. п.) тоже можно вернуть через `?`.
- `host.report_error("…")` выключает плагин и показывает сообщение.
- `Command::new(…).any_tab()` — команда доступна в любой вкладке и подключает к ней плагин ([правила](api.md#команды-и-шорткаты)). `doc.set_status("…")` показывает строку в строке состояния, пустая её убирает ([правила](api.md#строка-состояния)). Старый znotes отвечает на оба вызова `UNSUPPORTED`; спросите `has_capability("commands.any_tab")` и `has_capability("status")`.

## Панели и прокрутка

Правила — в [api.md](api.md#панели). Содержимое панели — обычные `NSView`; для них включите `appkit`:

```toml
znotes-plugin = { path = "…", features = ["appkit"] }
```

```rust
fn on_event(&mut self, _host: Host, event: Event<'_>) -> Result<()> {
    match event {
        Event::DocAttached(doc) => {
            let desc = PanelDesc::split("preview", "Просмотр").edge(Edge::Right);
            self.panels.insert(doc, doc.create_panel(&desc)?); // скрыта; показать: panel.set_visible(true)
            Ok(())
        }
        // Правка видимого текста не всегда меняет диапазон, поэтому нужны оба события.
        Event::Scroll(doc) | Event::TextChanged { doc, .. } => self.show_text(doc.text_range(doc.visible_range()?)?),
        _ => Ok(()),
    }
}
```

- `PanelDesc::cover("table", "Таблица")` — панель на месте текста ([правила](api.md#панель-на-месте-текста)). На старом znotes `create_panel` отвечает `UNSUPPORTED`; спросите `has_capability("panels.cover")`.
- `panel.view()` (с `appkit`) возвращает `Retained<NSView>` из `objc2-app-kit`; крейты `objc2` и `objc2_app_kit` той же версии доступны как `znotes_plugin::appkit`. Без `appkit` у SDK по-прежнему нет зависимостей, а `panel.native_view()` даёт указатель.
- `doc.scroll_to(offset, center)` прокручивает текст и тоже вызывает `Event::Scroll`.
- Полный пример — `examples/uppercase/src/panels.rs`: счётчик слов в боковой панели и сплит, который следует за прокруткой, справа и слева.

## Оформление текста и команды znotes

Правила — в [api.md](api.md#декорации). Пример — `examples/uppercase/src/marks.rs`: `TODO` выделен, `**` видны только на строке курсора.

```rust
if host.has_capability("decorations") {
    let range = Range16::new(0, 2);
    let hide = Decoration { id: 1, range, kind: DecorationKind::Hide { reveal: Reveal::OnCaretLine } };
    doc.set_decorations(rev, 0, &[hide])?;
}
if host.has_capability("host.commands") {
    doc.run_host_command(rev, HostCommand::SaveFile, None)?; // затем Event::HostCommandDone
}
```

- Слой действует для одной ревизии текста: ставьте его на `Event::DocAttached` и на каждое `Event::TextChanged`.
- Щелчок по `WidgetKind::Checkbox` приходит как `Event::Widget { id, action, .. }`: `action` — 1, если отметить, 0 — снять. Текст меняет плагин.
- `WidgetKind::Table(Arc<Table>)` — таблица с правкой в ячейках ([правила](api.md#декорации)); спросите `has_capability("decorations.widget.table")`. Текст ячеек меняет znotes, строки — плагин: `action` в `Event::Widget` — `sys::ZN_TABLE_ADD_ROW` или `sys::ZN_TABLE_DELETE_ROW`.
- `doc.table_cursor()` возвращает ячейку с курсором, `None` — курсор не в сетке. `doc.set_table_cursor(row, column)` после `set_selection` выбирает одну из ячеек, которые стоят в одном месте текста. Старый znotes отвечает `Error::UNSUPPORTED`.
- `doc.set_text_column(true)` говорит, что во вкладке оформленный текст и его можно держать в колонке ([правила](api.md#декорации)); спросите `has_capability("editor.text_column")`. Блок или виджет шире колонки — `DecorationKind::Wide(Box::new(kind))`.
- Верхний и нижний индекс — `sys::ZN_STYLE_SUPERSCRIPT` и `sys::ZN_STYLE_SUBSCRIPT` в `flags` у `DecorationKind::Style`; спросите `has_capability("decorations.style.script")`, без неё ставьте только `font_scale`.
- `WidgetKind::Text { text, flags, fg }` — короткий текст вместо исходного ([правила](api.md#декорации)); спросите `has_capability("decorations.widget.text")`. Цвета `sys::ZN_COLOR_SUCCESS` и `sys::ZN_COLOR_IMPORTANT` — `has_capability("decorations.color.alerts")`.
- `DecorationKind::Laid(Box::new(block), Layout { … })` задаёт блоку высоту строк, поля и отступы ([правила](api.md#декорации)); спросите `has_capability("decorations.layout")`. Эта же возможность нужна для `sys::ZN_STYLE_SEMIBOLD`, а для `indent` и `hang` — `decorations.layout.hang`.
- `DecorationKind::Syntax(Box::new(style), Syntax { code, language })` просит znotes раскрасить код внутри стиля ([правила](api.md#декорации)); спросите `has_capability("decorations.syntax")`.
- `WidgetKind::CustomBelow` — тот же вид, но пока виден исходник, он стоит под ним ([правила](api.md#декорации), возможность `decorations.widget.below`).
- Вид для `WidgetKind::Custom` и `CustomBelow` возвращает `Plugin::create_widget_view`. С `appkit` это `Some(view.into())` для `Retained<NSView>`, без него — `WidgetView::from_raw`. Перед тем как znotes отпустит вид, вызывается `Plugin::will_release_widget_view`.

Выбранный пункт списка задают `ToolbarItem::selected(i)` и `host.set_dropdown_state(…)`; без него на кнопке название элемента. `set_toolbar_item_state` заменяет состояние целиком, выбор тоже. Для списка действий есть `ToolbarItem::title_only()`: на кнопке всегда название, и ширина по нему; меняйте такой список через `host.set_toolbar(…)`, потому что `set_dropdown_state` этот признак снимает.

## Языки

```rust
let title = host.text(&[("en", "Uppercase"), ("ru", "В верхний регистр"), ("es", "Mayúsculas")]);
host.register_command(&Command::titled("upper", &title))?;
```

`host.text` выбирает текст на языке интерфейса; порядок описан в [api.md](api.md#языки). Результат подходит для команд, тулбара, панелей и своих окон. `Command::new(id, ru, en)` по-прежнему принимает пару: на других языках показывается английское название. Код языка возвращает `host.language()`.

## Паника

Каждый экспортируемый вход обёрнут в `catch_unwind`. Паника превращается в `report_error("panic: <текст>")` и `ZN_ERR_PANIC`: хост выключает плагин без `deinit` и показывает ошибку. Объект плагина после паники не трогается, даже `Drop` не выполняется.

Сборка с `panic = "abort"` запрещена: SDK не скомпилируется (`compile_error!`), потому что паника тогда убила бы znotes. Паника в потоке, который создал сам плагин, через границу ABI не проходит. Если поток не перехватит её сам, поток умрёт, а znotes продолжит работу. `abort()` в любом потоке завершает весь процесс.

## Текст и смещения

ABI считает смещения в UTF-16 (`Range16`). Если парсер (`pulldown-cmark`, `comrak`) отдаёт байтовые смещения, постройте `TextIndex::new(&text)` один раз на снимок текста и переводите через `to_utf16(byte)`, `range16(bytes)` и обратно через `to_utf8(u16)`. Чистый ASCII ничего не стоит, остальное — двоичный поиск по не-ASCII символам.

## Потоки

`Host` и `Doc` можно копировать. Функции хоста вызывайте только на главном потоке (там же выполняются все колбэки). С любого потока можно вызывать `log`, `report_error`, `has_capability`, `post_to_main`. `host.post_to_main(|host| …)` переносит работу на главный поток. Если плагин выключится раньше, замыкание просто освобождается.

## Биндинги

`src/sys.rs` генерирует `scripts/gen-abi.sh` (`make gen-abi`) из `znotes_plugin.h` с помощью `bindgen-cli` фиксированной версии. Вручную его не правят. CI проверяет, что повторная генерация не даёт diff (`scripts/gen-abi.sh --check`). Нужной версии нет — скрипт подскажет команду установки.

## Проверка

`make sdk-test` (`scripts/sdk.sh`) выполняет: проверку биндингов, `cargo fmt --check`, `clippy -D warnings` (SDK отдельно без `appkit` и с ним), тесты (раскладка структур против C-компилятора, SDK против поддельной таблицы хоста, `TextIndex`), сборку примера, генерацию проекта из шаблона и его сборку.
