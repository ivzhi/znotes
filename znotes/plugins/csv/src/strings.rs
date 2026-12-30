//! Texts of the interface in all languages of znotes. The plugin is not built into znotes, so its language plugins do not
//! translate it: every text is here in Russian, English, Spanish, Brazilian and European Portuguese.

use std::borrow::Cow;
use znotes_plugin::Host;

pub const LANGUAGES: [&str; 5] = ["ru", "en", "es", "pt-BR", "pt-PT"];

pub struct Text(pub [&'static str; 5]);

impl Text {
    /// In the language of the interface.
    pub fn get(&self, host: Host) -> Cow<'static, str> {
        let mut texts = [("", ""); 5];
        for (i, text) in texts.iter_mut().enumerate() {
            *text = (LANGUAGES[i], self.0[i]);
        }
        host.text(&texts)
    }

    /// With values in the places of `{0}`, `{1}`…
    pub fn with(&self, host: Host, values: &[&str]) -> String {
        fill(&self.get(host), values)
    }
}

/// In one walk: a value may have braces of its own.
fn fill(template: &str, values: &[&str]) -> String {
    let mut out = String::new();
    let mut rest = template;
    while let Some((open, close)) = rest.find('{').and_then(|o| Some((o, o + rest[o..].find('}')?))) {
        out.push_str(&rest[..open]);
        let value = rest[open + 1..close].parse::<usize>().ok().and_then(|n| values.get(n));
        out.push_str(value.unwrap_or(&&rest[open..=close]));
        rest = &rest[close + 1..];
    }
    out + rest
}

macro_rules! texts {
    ($($name:ident: $($text:literal),*;)*) => {
        $(pub const $name: Text = Text([$($text),*]);)*
        #[cfg(test)]
        const ALL: &[(&str, &Text)] = &[$((stringify!($name), &$name)),*];
    };
}

texts! {
    // Commands and buttons.
    CHECK: "Проверить CSV", "Check CSV", "Comprobar CSV", "Verificar CSV", "Verificar CSV";
    NEXT: "Следующее замечание", "Next Issue", "Problema siguiente", "Próximo problema", "Problema seguinte";
    PREVIOUS: "Предыдущее замечание", "Previous Issue", "Problema anterior", "Problema anterior", "Problema anterior";
    HEADER: "Первая строка — заголовки", "First Row Is Headers", "La primera fila son encabezados", "A primeira linha é o cabeçalho", "A primeira linha é o cabeçalho";
    STOP: "Остановить", "Stop", "Detener", "Parar", "Parar";
    DELIMITER: "Разделитель CSV", "CSV Delimiter", "Delimitador de CSV", "Delimitador do CSV", "Delimitador do CSV";
    DELIMITER_IS: "Разделитель: {0}", "Delimiter: {0}", "Delimitador: {0}", "Delimitador: {0}", "Delimitador: {0}";
    // Values of the delimiter.
    AUTO: "авто", "auto", "automático", "automático", "automático";
    AUTO_IS: "авто: {0}", "auto: {0}", "automático: {0}", "automático: {0}", "automático: {0}";
    COMMA: "запятая (,)", "comma (,)", "coma (,)", "vírgula (,)", "vírgula (,)";
    SEMICOLON: "точка с запятой (;)", "semicolon (;)", "punto y coma (;)", "ponto e vírgula (;)", "ponto e vírgula (;)";
    TAB: "табуляция (Tab)", "tab", "tabulación (Tab)", "tabulação (Tab)", "tabulação (Tab)";
    PIPE: "вертикальная черта (|)", "vertical bar (|)", "barra vertical (|)", "barra vertical (|)", "barra vertical (|)";
    ONE_COLUMN: "нет, один столбец", "none, one column", "ninguno, una columna", "nenhum, uma coluna", "nenhum, uma coluna";
    // The status bar.
    COLUMN: "Столбец {0}", "Column {0}", "Columna {0}", "Coluna {0}", "Coluna {0}";
    COLUMN_NAMED: "Столбец {0}, {1}", "Column {0}, {1}", "Columna {0}, {1}", "Coluna {0}, {1}", "Coluna {0}, {1}";
    CHECKING: "Проверка CSV: {0} %", "Checking CSV: {0}%", "Comprobando CSV: {0} %", "Verificando CSV: {0}%", "A verificar CSV: {0}%";
    CHANGED: "Текст изменился, проверка CSV остановлена", "The text has changed, the CSV check is stopped", "El texto ha cambiado, la comprobación de CSV se ha detenido", "O texto mudou, a verificação do CSV foi interrompida", "O texto mudou, a verificação do CSV foi interrompida";
    STOPPED: "Проверка CSV остановлена", "The CSV check is stopped", "La comprobación de CSV se ha detenido", "A verificação do CSV foi interrompida", "A verificação do CSV foi interrompida";
    TOO_LARGE: "Текст слишком большой для проверки CSV: больше {0} млн символов", "The text is too large for a CSV check: more than {0} million characters", "El texto es demasiado grande para comprobar CSV: más de {0} millones de caracteres", "O texto é grande demais para verificar o CSV: mais de {0} milhões de caracteres", "O texto é demasiado grande para verificar o CSV: mais de {0} milhões de carateres";
    SEVERAL: "Чтобы проверить фрагмент CSV, выделите его одним куском", "To check a part of the CSV, select it in one piece", "Para comprobar un fragmento de CSV, selecciónelo de una sola vez", "Para verificar um trecho do CSV, selecione-o de uma só vez", "Para verificar um excerto do CSV, selecione-o de uma só vez";
    FAILED: "Проверить CSV не удалось", "The CSV could not be checked", "No se ha podido comprobar el CSV", "Não foi possível verificar o CSV", "Não foi possível verificar o CSV";
    // The table.
    SHOW_TABLE: "Таблица вместо текста", "Table Instead of Text", "Tabla en lugar del texto", "Tabela no lugar do texto", "Tabela em vez do texto";
    SHOW_PART: "Показать выделенное как таблицу", "Show Selection as Table", "Mostrar la selección como tabla", "Mostrar a seleção como tabela", "Mostrar a seleção como tabela";
    WIDER: "Сделать столбец таблицы шире", "Make Table Column Wider", "Ensanchar la columna de la tabla", "Alargar a coluna da tabela", "Alargar a coluna da tabela";
    NARROWER: "Сделать столбец таблицы уже", "Make Table Column Narrower", "Estrechar la columna de la tabla", "Estreitar a coluna da tabela", "Estreitar a coluna da tabela";
    TABLE_NAME: "Таблица CSV", "CSV Table", "Tabla de CSV", "Tabela do CSV", "Tabela do CSV";
    CELL: "Запись {0}, столбец {1}", "Record {0}, column {1}", "Registro {0}, columna {1}", "Registro {0}, coluna {1}", "Registo {0}, coluna {1}";
    CELL_NAMED: "Запись {0}, столбец {1}, {2}", "Record {0}, column {1}, {2}", "Registro {0}, columna {1}, {2}", "Registro {0}, coluna {1}, {2}", "Registo {0}, coluna {1}, {2}";
    EMPTY_CELL: "пустая ячейка", "empty cell", "celda vacía", "célula vazia", "célula vazia";
    NO_CELL: "ячейки нет, запись короче", "no cell, the record is shorter", "no hay celda, el registro es más corto", "não há célula, o registro é mais curto", "não há célula, o registo é mais curto";
    BEFORE_ERROR: "Показаны записи до ошибки. {0}", "Records before the error are shown. {0}", "Se muestran los registros anteriores al error. {0}", "São mostrados os registros antes do erro. {0}", "São mostrados os registos antes do erro. {0}";
    GO_TO_ERROR: "Перейти к ошибке", "Go to Error", "Ir al error", "Ir para o erro", "Ir para o erro";
    FIRST_CHARACTERS: "Показаны первые {0} символов.", "The first {0} characters are shown.", "Se muestran los primeros {0} caracteres.", "São mostrados os primeiros {0} caracteres.", "São mostrados os primeiros {0} carateres.";
    READING: "Чтение CSV: {0} %", "Reading CSV: {0}%", "Leyendo CSV: {0} %", "Lendo CSV: {0}%", "A ler CSV: {0}%";
    READING_STOPPED: "Таблица закрыта, чтение остановлено", "The table is closed, the reading is stopped", "La tabla se ha cerrado, la lectura se ha detenido", "A tabela foi fechada, a leitura foi interrompida", "A tabela foi fechada, a leitura foi interrompida";
    TOO_WIDE: "Таблица не показана: в ней больше {0} столбцов", "The table is not shown: it has more than {0} columns", "La tabla no se muestra: tiene más de {0} columnas", "A tabela não é mostrada: tem mais de {0} colunas", "A tabela não é mostrada: tem mais de {0} colunas";
    TABLE_TOO_LARGE: "Текст слишком большой для таблицы: больше {0} млн символов", "The text is too large for a table: more than {0} million characters", "El texto es demasiado grande para una tabla: más de {0} millones de caracteres", "O texto é grande demais para uma tabela: mais de {0} milhões de caracteres", "O texto é demasiado grande para uma tabela: mais de {0} milhões de carateres";
    TABLE_FAILED: "Показать таблицу не удалось", "The table could not be shown", "No se ha podido mostrar la tabla", "Não foi possível mostrar a tabela", "Não foi possível mostrar a tabela";
    NO_SELECTION: "Сначала выделите текст, который нужно показать таблицей", "First select the text to show as a table", "Primero seleccione el texto que quiere mostrar como tabla", "Primeiro selecione o texto que quer mostrar como tabela", "Primeiro selecione o texto que quer mostrar como tabela";
    SEVERAL_TABLES: "Чтобы показать фрагмент таблицей, выделите его одним куском", "To show a part as a table, select it in one piece", "Para mostrar un fragmento como tabla, selecciónelo de una sola vez", "Para mostrar um trecho como tabela, selecione-o de uma só vez", "Para mostrar um excerto como tabela, selecione-o de uma só vez";
    NO_TABLE: "Сначала откройте таблицу", "First open the table", "Primero abra la tabla", "Primeiro abra a tabela", "Primeiro abra a tabela";
    TOO_MUCH: "Выделено слишком много ячеек, скопировать их нельзя", "Too many cells are selected to copy them", "Hay demasiadas celdas seleccionadas para copiarlas", "Há células demais selecionadas para copiar", "Há demasiadas células selecionadas para copiar";
    // A cell that is being changed.
    CELL_UNDO_NAME: "Правка ячейки CSV", "Change of CSV Cell", "Cambio de celda de CSV", "Alteração de célula do CSV", "Alteração de célula do CSV";
    CELL_CHANGED: "Не записано: текст в этом месте изменился. Набранное осталось в ячейке, Esc закроет её", "Not written: the text at this place has changed. What you typed is still in the cell, Esc closes it", "No se ha escrito: el texto de este lugar ha cambiado. Lo que ha tecleado sigue en la celda, Esc la cierra", "Não foi gravado: o texto deste lugar mudou. O que você digitou continua na célula, Esc a fecha", "Não foi gravado: o texto deste local mudou. O que escreveu continua na célula, Esc fecha-a";
    CELL_CUT: "Не записано: выделенный фрагмент обрывается посередине этого значения. Набранное осталось в ячейке, Esc закроет её", "Not written: the selected part ends in the middle of this value. What you typed is still in the cell, Esc closes it", "No se ha escrito: el fragmento seleccionado corta este valor por la mitad. Lo que ha tecleado sigue en la celda, Esc la cierra", "Não foi gravado: o trecho selecionado corta este valor ao meio. O que você digitou continua na célula, Esc a fecha", "Não foi gravado: o excerto selecionado corta este valor a meio. O que escreveu continua na célula, Esc fecha-a";
    CELL_BEHIND: "Не записано: запись продолжается за выделенным фрагментом. Набранное осталось в ячейке, Esc закроет её", "Not written: the record goes on behind the selected part. What you typed is still in the cell, Esc closes it", "No se ha escrito: el registro continúa después del fragmento seleccionado. Lo que ha tecleado sigue en la celda, Esc la cierra", "Não foi gravado: o registro continua depois do trecho selecionado. O que você digitou continua na célula, Esc a fecha", "Não foi gravado: o registo continua depois do excerto selecionado. O que escreveu continua na célula, Esc fecha-a";
    CELL_FAILED: "Записать ячейку не удалось. Набранное осталось в ней, Esc закроет её", "The cell could not be written. What you typed is still in it, Esc closes it", "No se ha podido escribir la celda. Lo que ha tecleado sigue en ella, Esc la cierra", "Não foi possível gravar a célula. O que você digitou continua nela, Esc a fecha", "Não foi possível gravar a célula. O que escreveu continua nela, Esc fecha-a";
    CELL_COPIED: "Ячейка не записана, набранное скопировано в буфер обмена", "The cell is not written, what you typed is in the clipboard", "La celda no se ha escrito, lo que ha tecleado está en el portapapeles", "A célula não foi gravada, o que você digitou está na área de transferência", "A célula não foi gravada, o que escreveu está na área de transferência";
    CELL_TOO_LONG: "Значение длиннее {0} символов, изменить его можно только в тексте", "The value is longer than {0} characters, it can be changed only in the text", "El valor tiene más de {0} caracteres, solo se puede cambiar en el texto", "O valor tem mais de {0} caracteres, só pode ser alterado no texto", "O valor tem mais de {0} carateres, só pode ser alterado no texto";
    // Colors of the columns.
    COLORS: "Раскрасить столбцы", "Color Columns", "Colorear columnas", "Colorir colunas", "Colorir colunas";
    COLORS_ON: "Столбцы раскрашены", "The columns are colored", "Las columnas están coloreadas", "As colunas estão coloridas", "As colunas estão coloridas";
    COLORS_OFF: "Раскраска столбцов выключена", "The columns are not colored", "Las columnas no están coloreadas", "As colunas não estão coloridas", "As colunas não estão coloridas";
    COLORS_ONLY_CSV: "Столбцы раскрашиваются только в файлах .csv и .tsv", "Columns are colored only in .csv and .tsv files", "Las columnas solo se colorean en archivos .csv y .tsv", "As colunas são coloridas somente em arquivos .csv e .tsv", "As colunas são coloridas apenas em ficheiros .csv e .tsv";
    // An issue: what it is, where, why.
    ERROR: "Ошибка: {3} (строка {0}, запись {1}, столбец {2})", "Error: {3} (line {0}, record {1}, column {2})", "Error: {3} (línea {0}, registro {1}, columna {2})", "Erro: {3} (linha {0}, registro {1}, coluna {2})", "Erro: {3} (linha {0}, registo {1}, coluna {2})";
    WARNING: "Предупреждение: {3} (строка {0}, запись {1}, столбец {2})", "Warning: {3} (line {0}, record {1}, column {2})", "Advertencia: {3} (línea {0}, registro {1}, columna {2})", "Aviso: {3} (linha {0}, registro {1}, coluna {2})", "Aviso: {3} (linha {0}, registo {1}, coluna {2})";
    UNCLOSED: "кавычка не закрыта", "the quote is not closed", "las comillas no están cerradas", "as aspas não foram fechadas", "as aspas não foram fechadas";
    AFTER_QUOTE: "лишние символы после закрывающей кавычки", "extra characters after the closing quote", "hay caracteres de más después de las comillas de cierre", "há caracteres a mais depois das aspas de fechamento", "há carateres a mais depois das aspas de fecho";
    FIELDS: "число полей — {0}, а обычно их {1}", "the number of fields is {0}, usually it is {1}", "el número de campos es {0}, lo habitual es {1}", "o número de campos é {0}, o habitual é {1}", "o número de campos é {0}, o habitual é {1}";
    QUOTE: "кавычка внутри поля без кавычек", "a quote inside a field without quotes", "hay comillas dentro de un campo sin entrecomillar", "há aspas dentro de um campo sem aspas", "há aspas dentro de um campo sem aspas";
    SPACE_BEFORE_QUOTE: "пробел перед кавычкой, поэтому кавычки — часть значения", "a space before the quote makes the quotes a part of the value", "hay un espacio antes de las comillas, por eso forman parte del valor", "há um espaço antes das aspas, por isso elas fazem parte do valor", "há um espaço antes das aspas, por isso fazem parte do valor";
    BLANK: "пустая строка", "an empty line", "línea vacía", "linha vazia", "linha vazia";
    BREAKS: "перевод строки {0}, а обычно {1}", "the line break is {0}, usually it is {1}", "el salto de línea es {0}, lo habitual es {1}", "a quebra de linha é {0}, o habitual é {1}", "a quebra de linha é {0}, o habitual é {1}";
    NO_NAME: "у столбца нет названия", "the column has no name", "la columna no tiene nombre", "a coluna não tem nome", "a coluna não tem nome";
    SAME_NAME: "название «{0}» уже есть у столбца {1}", "column {1} already has the name “{0}”", "la columna {1} ya tiene el nombre «{0}»", "a coluna {1} já tem o nome “{0}”", "a coluna {1} já tem o nome «{0}»";
    // The window with the result.
    GOOD: "Замечаний нет", "No Issues", "No hay problemas", "Nenhum problema", "Nenhum problema";
    COUNTS: "Ошибок: {0}, предупреждений: {1}", "Errors: {0}, warnings: {1}", "Errores: {0}, advertencias: {1}", "Erros: {0}, avisos: {1}", "Erros: {0}, avisos: {1}";
    PART: "Проверен выделенный фрагмент.", "The selected part was checked.", "Se ha comprobado el fragmento seleccionado.", "O trecho selecionado foi verificado.", "O excerto selecionado foi verificado.";
    LINE_BREAKS: "Переводы строк: {0}", "Line breaks: {0}", "Saltos de línea: {0}", "Quebras de linha: {0}", "Quebras de linha: {0}";
    NO_BREAKS: "нет", "none", "ninguno", "nenhuma", "nenhuma";
    SIZE: "Записей: {0}, столбцов: {1}", "Records: {0}, columns: {1}", "Registros: {0}, columnas: {1}", "Registros: {0}, colunas: {1}", "Registos: {0}, colunas: {1}";
    SHOWN: "Показаны первые {0}.", "The first {0} are shown.", "Se muestran los primeros {0}.", "São mostrados os primeiros {0}.", "São mostrados os primeiros {0}.";
    DONE: "Готово", "Done", "Listo", "Concluído", "Concluído";
    AGAIN: "Проверить снова", "Check Again", "Comprobar de nuevo", "Verificar novamente", "Verificar novamente";
    // The change of the delimiter.
    CONVERT: "Сменить разделитель…", "Change Delimiter…", "Cambiar delimitador…", "Alterar delimitador…", "Alterar delimitador…";
    CONVERT_TITLE: "Сменить разделитель CSV", "Change the CSV Delimiter", "Cambiar el delimitador de CSV", "Alterar o delimitador do CSV", "Alterar o delimitador do CSV";
    FROM: "Из:", "From:", "De:", "De:", "De:";
    TO: "В:", "To:", "A:", "Para:", "Para:";
    CHANGE: "Сменить", "Change", "Cambiar", "Alterar", "Alterar";
    CANCEL: "Отмена", "Cancel", "Cancelar", "Cancelar", "Cancelar";
    CHANGING: "Смена разделителя CSV: {0} %", "Changing the CSV delimiter: {0}%", "Cambiando el delimitador de CSV: {0} %", "Alterando o delimitador do CSV: {0}%", "A alterar o delimitador do CSV: {0}%";
    REPLACED: "Разделитель изменён. Заменено разделителей: {0}, взято в кавычки полей: {1}", "Delimiter changed. Delimiters replaced: {0}, fields put in quotes: {1}", "Delimitador cambiado. Delimitadores sustituidos: {0}, campos entrecomillados: {1}", "Delimitador alterado. Delimitadores substituídos: {0}, campos colocados entre aspas: {1}", "Delimitador alterado. Delimitadores substituídos: {0}, campos colocados entre aspas: {1}";
    BREAKS_CHANGED: "Разделитель изменён, но переводы строк стали такими, как у вкладки. Вернуть прежний текст: ⌘Z", "Delimiter changed, but the line breaks are now those of the tab. To get the old text back: ⌘Z", "Delimitador cambiado, pero los saltos de línea son ahora los de la pestaña. Para recuperar el texto anterior: ⌘Z", "Delimitador alterado, mas as quebras de linha agora são as da aba. Para recuperar o texto anterior: ⌘Z", "Delimitador alterado, mas as quebras de linha são agora as do separador. Para recuperar o texto anterior: ⌘Z";
    NOTHING_TO_CHANGE: "Менять нечего: текст уже с этим разделителем", "Nothing to change: the text already has this delimiter", "No hay nada que cambiar: el texto ya tiene este delimitador", "Nada a alterar: o texto já tem este delimitador", "Nada a alterar: o texto já tem este delimitador";
    NOT_IN_TEXT: "Менять нечего: разделителя, выбранного в «Из», в тексте нет", "Nothing to change: the text does not have the delimiter chosen in “From”", "No hay nada que cambiar: el texto no contiene el delimitador elegido en «De»", "Nada a alterar: o texto não contém o delimitador escolhido em “De”", "Nada a alterar: o texto não contém o delimitador escolhido em «De»";
    NOT_CHANGED: "Разделитель не изменён", "The delimiter is not changed", "El delimitador no se ha cambiado", "O delimitador não foi alterado", "O delimitador não foi alterado";
    CHANGED_DURING: "Текст изменился, разделитель не изменён", "The text has changed, the delimiter is not changed", "El texto ha cambiado, el delimitador no se ha cambiado", "O texto mudou, o delimitador não foi alterado", "O texto mudou, o delimitador não foi alterado";
    CHANGE_STOPPED: "Смена разделителя CSV отменена", "The change of the CSV delimiter is cancelled", "Se ha cancelado el cambio del delimitador de CSV", "A alteração do delimitador do CSV foi cancelada", "A alteração do delimitador do CSV foi cancelada";
    TOO_LARGE_TO_CHANGE: "Текст слишком большой для смены разделителя CSV", "The text is too large to change the CSV delimiter", "El texto es demasiado grande para cambiar el delimitador de CSV", "O texto é grande demais para alterar o delimitador do CSV", "O texto é demasiado grande para alterar o delimitador do CSV";
    SEVERAL_TO_CHANGE: "Чтобы сменить разделитель во фрагменте CSV, выделите его одним куском", "To change the delimiter in a part of the CSV, select it in one piece", "Para cambiar el delimitador en un fragmento de CSV, selecciónelo de una sola vez", "Para alterar o delimitador em um trecho do CSV, selecione-o de uma só vez", "Para alterar o delimitador num excerto do CSV, selecione-o de uma só vez";
    CHANGE_FAILED: "Сменить разделитель CSV не удалось", "The CSV delimiter could not be changed", "No se ha podido cambiar el delimitador de CSV", "Não foi possível alterar o delimitador do CSV", "Não foi possível alterar o delimitador do CSV";
    SELECTED: "Только в выделенном фрагменте.", "Only in the selected part.", "Solo en el fragmento seleccionado.", "Somente no trecho selecionado.", "Apenas no excerto selecionado.";
    UNDO_NAME: "Смена разделителя CSV", "Change of CSV Delimiter", "Cambio de delimitador de CSV", "Alteração do delimitador do CSV", "Alteração do delimitador do CSV";
    // The version of znotes is too old.
    UPDATE: "Плагину CSV нужна более новая версия znotes. Обновите znotes и включите плагин снова.", "The CSV plugin needs a newer version of znotes. Update znotes and enable the plugin again.", "El complemento CSV necesita una versión más reciente de znotes. Actualice znotes y vuelva a activar el complemento.", "O plug-in CSV precisa de uma versão mais recente do znotes. Atualize o znotes e ative o plug-in novamente.", "O plug-in CSV precisa de uma versão mais recente do znotes. Atualize o znotes e volte a ativar o plug-in.";
}

#[cfg(test)]
mod tests {
    use super::*;

    fn is_cyrillic(s: &str) -> bool {
        s.chars().any(|c| ('а'..='я').contains(&c.to_lowercase().next().unwrap()))
    }

    #[test]
    fn every_text_is_in_every_language() {
        for (name, Text(texts)) in ALL {
            let places = |s: &str| (0..9).map(|n| s.matches(&format!("{{{n}}}")).count()).collect::<Vec<_>>();
            for (language, text) in LANGUAGES.iter().zip(texts) {
                assert!(!text.trim().is_empty(), "{name}: {language}");
                assert_eq!(is_cyrillic(text), *language == "ru", "{name}: {language}");
                assert_eq!(places(text), places(texts[0]), "{name}: {language}");
            }
            // English that was left in the place of a translation. These words are the same.
            let same = ["ERROR", "TAB"].contains(name);
            assert!(same || texts[2..].iter().all(|t| *t != texts[1]), "{name}");
        }
    }

    /// The name, the description and the settings are in the manifest.
    #[test]
    fn the_manifest_is_in_every_language() {
        let manifest = include_str!("../plugin.json");
        let count = |key: &str| manifest.matches(&format!("\"{key}\":")).count();
        let texts = count("description") + count("title");
        assert!(texts >= 2);
        for language in LANGUAGES {
            assert_eq!(count(language), texts, "{language}");
        }
    }

    /// An update without a restart of znotes needs a new version.
    #[test]
    fn one_version() {
        let version = concat!("\"version\": \"", env!("CARGO_PKG_VERSION"), "\"");
        assert!(include_str!("../plugin.json").contains(version), "Cargo.toml and plugin.json");
    }

    #[test]
    fn values_go_into_their_places() {
        assert_eq!(fill("{1}-{0}-{1}.", &["a", "{0}"]), "{0}-a-{0}.");
        assert_eq!(fill("{0}{7}{", &["я"]), "я{7}{");
    }
}
