# Подпись и карантин

## znotes.app

`scripts/bundle.sh` подписывает приложение с hardened runtime (`--options runtime`) и entitlement `com.apple.security.cs.disable-library-validation` (`Resources/znotes.entitlements`). Пока нет Developer ID, подпись ad-hoc. Hardened runtime — задел под нотаризацию.

Без этого entitlement процесс с hardened runtime загружает только библиотеки с тем же Team ID. Плагин, подписанный автором или ad-hoc, тогда не загрузится («different Team IDs»). Проверить:

```sh
codesign -d --entitlements - build/znotes.app   # com.apple.security.cs.disable-library-validation
codesign -dv build/znotes.app                   # flags=…(adhoc,runtime)
scripts/check-bundle-plugin.sh                  # собранное приложение грузит ad-hoc подписанный пример
```

## Библиотека плагина

На arm64 весь код должен быть подписан. Линкеры Rust и Swift уже ставят ad-hoc подпись, `build.sh` шаблона подписывает библиотеку ещё раз. После любого изменения файла (`strip`, `install_name_tool`) подпишите заново:

```sh
codesign --force --sign - libhello.dylib
# с Developer ID:
codesign --force --options runtime --timestamp --sign "Developer ID Application: Имя (TEAMID)" libhello.dylib
```

Если плагин запускает свою программу, она лежит рядом с библиотекой и подписывается так же, до подписи приложения. Во встроенном Markdown это `znotes-markdown-image` и `znotes-diagram`: `plugins/markdown/build.sh` подписывает все файлы с hardened runtime, у `znotes-diagram` есть ещё право `allow-jit` (`diagram.entitlements`), `scripts/check-bundle-markdown.sh` проверяет подписи и показывает картинку и диаграмму в собранном приложении.

## Карантин

Папка, скачанная браузером или полученная по AirDrop, несёт атрибут `com.apple.quarantine`. znotes показывает при установке дополнительное предупреждение: плагин из интернета будет выполняться с правами пользователя. После подтверждения атрибут снимается с **установленной копии** в `Application Support`, а исходная папка не меняется.
