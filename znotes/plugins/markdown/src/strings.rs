//! Texts of the interface in Russian and English. Other languages come from the language plugins of znotes, which find
//! a text by its English version.

use std::borrow::Cow;
use znotes_plugin::Host;

pub struct Text {
    pub ru: &'static str,
    pub en: &'static str,
}

impl Text {
    /// In the language of the interface.
    pub fn get(&self, host: Host) -> Cow<'static, str> {
        host.text(&[("ru", self.ru), ("en", self.en)])
    }

    /// With a value in the place of `{}`.
    pub fn with(&self, host: Host, value: &str) -> String {
        self.get(host).replacen("{}", value, 1)
    }
}

macro_rules! texts {
    ($($name:ident: $ru:literal, $en:literal;)*) => {
        $(pub const $name: Text = Text { ru: $ru, en: $en };)*
        #[cfg(test)]
        const ALL: &[&Text] = &[$(&$name),*];
    };
}

texts! {
    // note: view mode: only the text of the document
    SOURCE: "Исходник", "Source";
    // note: view mode: the text and its preview side by side
    SPLIT: "Сплит", "Split";
    // note: view mode: the text of the document is formatted while it is edited; a common abbreviation, usually not translated
    WYSIWYG: "WYSIWYG", "WYSIWYG";
    NEXT_MODE: "Следующий режим", "Next Mode";
    REFRESH_PREVIEW: "Обновить рендер", "Refresh Preview";
    STOP_PREVIEW: "Остановить обновление рендера", "Stop Updating Preview";
    LOAD_IMAGES: "Загрузить картинки", "Load Images";
    OPEN_LINK: "Открыть ссылку", "Open Link";
    NO_LINK: "Курсор стоит не на ссылке", "The cursor is not on a link";
    GO_TO_PREVIEW: "Перейти в рендер", "Go to Preview";
    PREVIEW: "Рендер Markdown", "Markdown Preview";
    REFRESH: "Обновить", "Refresh";
    STOP: "Остановить", "Stop";
    LOAD: "Загрузить", "Load";
    SAVE_TO_SEE: "Сохраните файл, чтобы увидеть картинку", "Save the file to see the image";
    SAVE_TO_OPEN: "Сохраните файл, чтобы открывать ссылки на другие файлы", "Save the file to open links to other files";
    NO_FILE: "Файл не найден: {}", "File not found: {}";
    NO_HEADING: "Раздел не найден: {}", "Section not found: {}";
    CHECK: "Отметить пункт", "Toggle Done";
    // note: a short message: the command did nothing
    TOO_HARD: "Слишком сложная разметка: команда не выполнена", "The markup is too complex: nothing was changed";
    // note: a short message: the command did nothing
    TOO_BIG: "Документ больше 2 млн символов: команда не выполнена", "Over 2 million characters: nothing was changed";
    // note: name of the list with the levels of headings, and a button's name when the selected lines have different levels
    HEADING: "Заголовок", "Heading";
    // note: a line that is not a heading, first in the list of heading levels
    PLAIN_TEXT: "Обычный текст", "Plain Text";
    HEADING_LEVEL: "Заголовок {}", "Heading {}";
    BOLD: "Жирный", "Bold";
    ITALIC: "Курсив", "Italic";
    STRIKETHROUGH: "Зачёркнутый", "Strikethrough";
    // note: a button: marks a piece of text with a color, as with a highlighter pen; not the selection of a text
    HIGHLIGHT: "Выделение цветом", "Highlight";
    // note: a piece of code inside a line
    CODE: "Код", "Code";
    BULLETED_LIST: "Маркированный список", "Bulleted List";
    NUMBERED_LIST: "Нумерованный список", "Numbered List";
    CHECKLIST: "Чеклист", "Checklist";
    QUOTE: "Цитата", "Quote";
    CODE_BLOCK: "Блок кода", "Code Block";
    // note: a horizontal line between parts of a text
    RULE: "Линия", "Horizontal Line";
    // note: a command that opens a window with the size of a new table
    TABLE_COMMAND: "Таблица…", "Table…";
    // note: title of a window, and of the list of actions with the table
    TABLE: "Таблица", "Table";
    // note: field: a number from 1 to 10
    COLUMNS: "Колонки (от 1 до 10)", "Columns (1 to 10)";
    // note: field: a number from 1 to 10; the row with the header is not counted
    ROWS: "Строки под заголовком (от 1 до 10)", "Rows under the header (1 to 10)";
    ROW_ABOVE: "Вставить строку выше", "Insert Row Above";
    ROW_BELOW: "Вставить строку ниже", "Insert Row Below";
    COLUMN_LEFT: "Вставить колонку слева", "Insert Column Left";
    COLUMN_RIGHT: "Вставить колонку справа", "Insert Column Right";
    DELETE_ROW: "Удалить строку таблицы", "Delete Table Row";
    DELETE_COLUMN: "Удалить колонку таблицы", "Delete Table Column";
    DELETE_TABLE: "Удалить таблицу", "Delete Table";
    ALIGN_LEFT: "Выровнять колонку по левому краю", "Align Column Left";
    ALIGN_CENTER: "Выровнять колонку по центру", "Align Column Center";
    ALIGN_RIGHT: "Выровнять колонку по правому краю", "Align Column Right";
    ALIGN_NONE: "Убрать выравнивание колонки", "Clear Column Alignment";
    // note: the Markdown text of the table instead of its grid
    TABLE_SOURCE: "Показать исходник таблицы", "Show Table Source";
    // note: a command that opens a window
    LINK_COMMAND: "Ссылка…", "Link…";
    // note: a command that opens a window
    IMAGE_COMMAND: "Картинка…", "Image…";
    // note: title of a window
    LINK: "Ссылка", "Link";
    // note: title of a window
    IMAGE: "Картинка", "Image";
    // note: field: the text of a link
    LINK_TEXT: "Текст", "Text";
    // note: field: where a link leads
    ADDRESS: "Адрес", "Address";
    // note: field: text shown instead of an image
    DESCRIPTION: "Описание", "Description";
    FILE_OR_ADDRESS: "Файл или адрес", "File or address";
    // note: button that opens a window to choose a file
    CHOOSE: "Выбрать…", "Choose…";
    INSERT: "Вставить", "Insert";
    DONE: "Готово", "Done";
    CANCEL: "Отмена", "Cancel";
    REMOVE_LINK: "Убрать ссылку", "Remove Link";
    NOT_SAVED: "Документ ещё не сохранён", "The document is not saved yet";
    NOT_SAVED_MORE: "После сохранения путь к картинке будет коротким, от папки документа.", "Once it is saved, the path to the image will be short, from the folder of the document.";
    SAVE_DOCUMENT: "Сохранить документ", "Save Document";
    INSERT_FULL_PATH: "Вставить полный путь", "Insert Full Path";
    BIG_SHORT: "Больше 2 млн символов: WYSIWYG недоступен, рендер обновляется по кнопке", "Over 2 million characters: no WYSIWYG, the preview is updated by hand";
    BIG: "Документ больше 2 млн символов: рендер обновляется по кнопке.", "Over 2 million characters: the preview is updated by hand.";
    PARTIAL: "Показана часть документа.", "Part of the document is shown.";
    WORKING: "Рендер обновляется…", "Updating the preview…";
    CRASHED: "Рендер неожиданно завершился.", "The preview quit unexpectedly.";
    HUNG: "Рендер не отвечает.", "The preview is not responding.";
    FAILED: "Не удалось показать документ.", "The document could not be rendered.";
}

#[cfg(test)]
mod tests {
    #[test]
    fn both_languages() {
        let cyrillic = |s: &str| s.chars().any(|c| ('а'..='я').contains(&c.to_lowercase().next().unwrap()));
        for t in super::ALL {
            assert!(cyrillic(t.ru) || t.ru == "WYSIWYG", "{}", t.ru);
            assert!(!t.en.is_empty() && !cyrillic(t.en), "{}", t.en);
            assert_eq!(t.ru.matches("{}").count(), t.en.matches("{}").count(), "{}", t.en);
        }
    }
}
