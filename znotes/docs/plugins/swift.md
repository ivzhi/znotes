# Плагины на Swift: `ZNotesPluginKit`

`ZNotesPluginKit` — тонкая Swift-обёртка над тем же C ABI (`Sources/ZNotesPluginKit`), библиотечный продукт `znotes/Package.swift`. От приложения znotes она не зависит.

## Пакет плагина

```swift
// Package.swift
let package = Package(
    name: "Hello",
    platforms: [.macOS(.v14)],
    products: [.library(name: "Hello", type: .dynamic, targets: ["Hello"])],
    dependencies: [.package(path: "../znotes")],
    targets: [.target(name: "Hello", dependencies: [.product(name: "ZNotesPluginKit", package: "znotes")])]
)
```

```swift
import ZNotesPluginKit

final class Hello: ZNotesPlugin {
    init(host: ZNotesHost) throws {
        try host.registerCommand(id: "upper", titleRu: "В верхний регистр", titleEn: "Uppercase", shortcut: "ctrl+option+cmd+s")
    }

    func onCommand(_ id: String, doc: ZNotesDoc?) throws {
        guard let doc, id == "upper" else { throw ZNotesError.plugin }
        let rev = try doc.info().revision
        let edits = try doc.selectionRanges().map { ($0, try doc.text($0).uppercased()) }
        try doc.applyEdits(edits, baseRevision: rev, undoName: "В верхний регистр")
    }
}

// Swift не умеет генерировать C-символы из библиотеки: три функции пишутся вручную.
@_cdecl("znotes_plugin_abi_version")
public func abiVersion() -> UInt32 { ZNotesPluginKit.abiVersion }

@_cdecl("znotes_plugin_abi_draft_revision")
public func abiDraftRevision() -> UInt32 { ZNotesPluginKit.abiDraftRevision }

@_cdecl("znotes_plugin_entry_v1")
public func entry(_ host: UnsafePointer<ZnHostApiV1>?, _ out: UnsafeMutablePointer<ZnPluginApiV1>?) -> ZnStatus {
    ZNotesPluginKit.entry(Hello.self, host, out)
}
```

Сборка: `swift build -c release --product Hello`. Затем положите `libHello.dylib` и `plugin.json` (`"library": "libHello.dylib"`) в одну папку.

Ревизия в `abiDraftRevision` финальная: собранный плагин работает и в следующих версиях znotes ([совместимость](api.md#совместимость)). Функции, которой нет у запущенного znotes, соответствует `ZNotesError.unsupported`.

## Панели и прокрутка

Правила — в [api.md](api.md#панели).

```swift
func onEvent(_ event: ZNotesEvent) throws {
    switch event {
    case .docAttached(let doc):
        panel = try doc.createPanel(id: "preview", title: "Просмотр", kind: ZN_PANEL_SPLIT, edge: ZN_EDGE_LEFT) // скрыта
    case .panelVisibility(let panel, visible: true):
        panel.view?.addSubview(label)
    // Правка видимого текста не всегда меняет диапазон, поэтому нужны оба события.
    case .scroll(let doc), .textChanged(let doc, _, _, _):
        label.stringValue = try doc.text(doc.visibleRange())
    default: break
    }
}
```

`panel.setVisible(true)` показывает панель, `panel.destroy()` убирает, `doc.scroll(to:center:)` прокручивает текст.

- Панель на месте текста — `kind: ZN_PANEL_COVER` ([правила](api.md#панель-на-месте-текста)).
- `host.registerCommand(…, anyTab: true)` — команда доступна в любой вкладке и подключает к ней плагин ([правила](api.md#команды-и-шорткаты)).
- `doc.setStatus("…")` показывает строку в строке состояния, пустая её убирает ([правила](api.md#строка-состояния)).

Старый znotes на все три вызова бросает `.unsupported`. Заранее их проверяет `host.hasCapability("panels.cover")`, `"commands.any_tab"` и `"status"`.

## Оформление текста и команды znotes

Правила — в [api.md](api.md#декорации).

```swift
do {
    let range = ZNotesRange(start: 0, length: 2)
    try doc.setDecorations([ZNotesDecoration(id: 1, range: range, kind: .hide(.onCaretLine))], layer: 0, revision: rev)
    try doc.runHostCommand(.saveFile, baseRevision: rev) // затем .hostCommandDone
} catch ZNotesError.unsupported {
    // Эта версия znotes так не умеет.
}
```

- `setDecorations` заменяет слой целиком. Виды: `.style`, `.hide`, `.block`, `.widget`. Когда виден исходный текст, задаёт `Reveal`: `.never`, `.onCaretLine` или `.inside(range)`.
- `runHostCommand` без `target` работает с текущим выделением. Если вызов не бросил ошибку, команда принята, и после `.saveFile` ровно один раз придёт `.hostCommandDone(doc, command:done:)`. Если бросил, события не будет.
- Действие с виджетом приходит как `.widget(doc, id:action:payload:)`, `id` — из `ZNotesDecoration`. Для `.checkbox` `action` — 1, если отметить, 0 — снять; текст меняет плагин.
- `.table(ZNotesTable)` — таблица с правкой в ячейках ([правила](api.md#декорации)). Текст ячеек меняет znotes, строки — плагин: `action` — `ZN_TABLE_ADD_ROW` или `ZN_TABLE_DELETE_ROW`.
- `doc.tableCursor()` возвращает ячейку с курсором, `nil` — курсор не в сетке. `doc.setTableCursor(row:column:)` после установки выделения выбирает одну из ячеек, которые стоят в одном месте текста. Старый znotes бросает `.unsupported`.
- `.text(_:flags:foreground:)` — короткий текст вместо исходного ([правила](api.md#декорации)); спросите возможность `decorations.widget.text`. Цвета `ZN_COLOR_SUCCESS` и `ZN_COLOR_IMPORTANT` — `decorations.color.alerts`.
- `layout` у `ZNotesDecoration` с видом `.block` задаёт высоту строк, поля и отступы ([правила](api.md#декорации)); спросите возможность `decorations.layout`. Эта же возможность нужна для `ZN_STYLE_SEMIBOLD`, а для `indent` и `hang` — `decorations.layout.hang`.
- `syntax` у `ZNotesDecoration` с видом `.style` просит znotes раскрасить код внутри стиля: `ZNotesSyntax(code:language:)` ([правила](api.md#декорации)); спросите возможность `decorations.syntax`.
- `.customBelow` — тот же вид, но пока виден исходник, он стоит под ним ([правила](api.md#декорации), возможность `decorations.widget.below`).
- Вид для `.custom` и `.customBelow` возвращает `makeWidgetView(id:doc:)`. Перед тем как znotes отпустит вид, вызывается `willReleaseWidgetView(_:)`.

Выбранный пункт списка задаёт `host.setToolbarItemState(id:selected:)`; без него на кнопке название элемента. Вызов заменяет состояние целиком, `on` и `disabled` тоже.

## Языки

```swift
let title = host.text(["en": "Uppercase", "ru": "В верхний регистр", "es": "Mayúsculas"])
try host.registerCommand(id: "upper", title: title)
```

`host.text` выбирает текст на языке интерфейса; порядок описан в [api.md](api.md#языки). `registerCommand(id:titleRu:titleEn:)` по-прежнему принимает пару: на других языках показывается английское название. Код языка возвращает `host.language`.

## Правила

- Новый объект плагина создаётся при каждом включении. `deinitialize()` вызывается при выключении, при выходе приходит `.appWillTerminate`.
- Брошенная `ZNotesError` возвращается хосту как её код. Любая другая ошибка превращается в `ZN_ERR_PLUGIN` («нечего делать», плагин остаётся включённым).
- **В Swift нет перехвата паник.** Trap (force unwrap, выход за границы массива, `fatalError`) роняет znotes целиком. Возвращайте ошибки.
- Пример с тестом: `Tests/Fixtures/ZNTestPluginSwift` (продукт `ZNTestPluginSwift`), его загружает `SwiftKitTests`.
