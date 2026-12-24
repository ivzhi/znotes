# Манифест `plugin.json`

Лежит в корне папки плагина рядом с библиотекой.

```json
{
  "id": "com.example.hello",
  "name": { "ru": "Привет", "en": "Hello" },
  "version": "1.2.0",
  "api_version": 1,
  "library": "libhello.dylib",
  "description": "Короткое описание",
  "authors": ["Имя <mail@example.com>"],
  "permissions": ["editor.read", "editor.write", "ui"],
  "activation": "global",
  "settings": [
    { "key": "greeting", "type": "string", "default": "Привет!", "title": { "ru": "Приветствие", "en": "Greeting" } },
    { "key": "loud", "type": "bool", "default": false, "title": "Громко" }
  ]
}
```

| Поле | Обязательно | Правило |
|---|---|---|
| `id` | да | обратный DNS: `^[a-z0-9]+(\.[a-z0-9-]+)+$`, до 128 символов. Не может совпадать с id встроенного плагина. |
| `name` | да | строка или `{"ru": …, "en": …}` |
| `version` | да | semver: `1.2.3`, `1.0.0-beta.1` |
| `api_version` | да | версия C ABI, сейчас `1`. При несовпадении библиотека не открывается. |
| `library` | да | имя файла `.dylib` в корне папки: `^[A-Za-z0-9._-]+\.dylib$`, не начинается с точки |
| `description` | нет | строка или `{ru, en}` |
| `authors` | нет | список строк |
| `permissions` | нет | описание для пользователя (хост их не проверяет): `editor.read`, `editor.write`, `ui`, `files.read`, `files.write`, `network`, `process`; неизвестные показываются как есть |
| `activation` | нет | `"global"` (по умолчанию), `"manual"`, `{"extensions": ["md"]}` |
| `settings` | нет | `key`, `type` (`bool`, `int`, `double`, `string`), `default`, `title`. Ключи с `host.` заняты самим znotes ([api.md](api.md), «Настройки») |

Строки `name`, `description`, `title` показываются на языке интерфейса. Одна строка используется для обоих языков.

## Установка

«Плагины › Управление плагинами… › Установить из папки…». znotes проверяет манифест, отсутствие символических ссылок в папке и наличие библиотеки, показывает подтверждение с разрешениями и копирует папку в `~/Library/Application Support/znotes/plugins/<id>/<version>-<n>/`. Плагин включается сразу, без перезапуска. «Переустановить» берёт папку-источник ещё раз. «Удалить» убирает файлы, папку данных `plugin-data/<id>/`, настройки плагина из `settings.json` и его состояние во вкладках.

Встроенные плагины лежат в `znotes.app/Contents/Resources/Plugins/<id>/` и не удаляются, их можно только выключить.
