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
