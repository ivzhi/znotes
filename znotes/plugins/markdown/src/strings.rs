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
    // note: a link after the text of a footnote: goes to the place in the document that refers to it
    BACK_TO_TEXT: "Назад к тексту", "Back to the text";
    // note: a heading over a quote that starts with [!NOTE], as on GitHub: useful information
    ALERT_NOTE: "Примечание", "Note";
    // note: a heading over a quote that starts with [!TIP], as on GitHub: a piece of advice
    ALERT_TIP: "Совет", "Tip";
    // note: a heading over a quote that starts with [!IMPORTANT], as on GitHub
    ALERT_IMPORTANT: "Важно", "Important";
    // note: a heading over a quote that starts with [!WARNING], as on GitHub: something may go wrong
    ALERT_WARNING: "Предупреждение", "Warning";
    // note: a heading over a quote that starts with [!CAUTION], as on GitHub: an action may do harm
    ALERT_CAUTION: "Осторожно", "Caution";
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
    // note: a list on the toolbar: a choice inserts an example of a diagram. Also the name of that action in "Undo"
    DIAGRAM: "Схема", "Diagram";
    // note: a short message: the command did nothing, because the block has no end and takes all the rest of the document
    NO_PLACE: "Блок кода или HTML не закрыт: схема не вставлена", "A block of code or HTML is not closed: no diagram was inserted";
    // note: a command: inserts an example of a sequence diagram; {} is “PlantUML” or “Mermaid”
    NEW_SEQUENCE: "{}: последовательность", "{}: Sequence";
    // note: a command: inserts an example; context is the first level of the C4 model of software architecture
    NEW_C4_CONTEXT: "{}: контекст C4", "{}: C4 Context";
    // note: a command: inserts an example; containers are the second level of the C4 model of software architecture
    NEW_C4_CONTAINER: "{}: контейнеры C4", "{}: C4 Containers";
    // note: a command: inserts an example of a flowchart
    NEW_FLOWCHART: "{}: блок-схема", "{}: Flowchart";
    // note: a command: inserts an example of an activity diagram of UML: the steps of some work
    NEW_ACTIVITY: "{}: действия", "{}: Activity";
    // note: a command: inserts an example of a class diagram of UML
    NEW_CLASS: "{}: классы", "{}: Classes";
    // note: a command: inserts an example of a state diagram of UML
    NEW_STATE: "{}: состояния", "{}: States";
    // note: a command: inserts an example of an entity relationship diagram of a database
    NEW_ER: "{}: сущности и связи", "{}: Entities and Relationships";
    // note: in an example of a diagram: somebody who buys in an online store
    CUSTOMER: "Покупатель", "Customer";
    // note: in an example of a diagram
    SHOP: "Интернет-магазин", "Online store";
    // note: in an example of a diagram: a part of the online store
    WEBSITE: "Сайт", "Website";
    // note: in an example of a diagram
    DATABASE: "База данных", "Database";
    // note: in an example of a diagram: a system of another company
    PAYMENTS: "Платёжная система", "Payment system";
    // note: in an example of a diagram: what a customer orders in a store
    ORDER: "Заказ", "Order";
    // note: in an example of a diagram
    PRODUCT: "Товар", "Product";
    // note: in an example of a diagram, on the arrow from “Customer” to “Website”
    PLACES_ORDER: "Оформляет заказ", "Places an order";
    // note: in an example of a diagram, on the arrow from “Website” to “Database”
    SAVES_ORDER: "Сохраняет заказ", "Saves the order";
    // note: in an example of a diagram, on the arrow back from “Database” to “Website”
    ORDER_NUMBER: "Номер заказа", "Order number";
    // note: in an example of a diagram, on the arrow from “Online store” to “Payment system”
    TAKES_PAYMENT: "Проводит оплату", "Takes the payment";
    // note: in an example of a diagram: a step of work
    CHECK_STOCK: "Проверить наличие", "Check the stock";
    // note: in an example of a diagram: the question after “Check the stock”
    IN_STOCK: "Товар есть?", "In stock?";
    // note: in an example of a diagram: an answer to “In stock?”
    YES: "да", "yes";
    // note: in an example of a diagram: an answer to “In stock?”
    NO: "нет", "no";
    // note: in an example of a diagram: a step of work
    SHIP: "Отправить заказ", "Ship the order";
    // note: in an example of a diagram: a step of work
    REFUND: "Вернуть деньги", "Refund the money";
    // note: in an example of a diagram: a customer places an order
    PLACES: "оформляет", "places";
    // note: in an example of a diagram: an order contains products
    CONTAINS: "содержит", "contains";
    // note: in an example of a diagram: the state of an order
    NEW: "Новый", "New";
    // note: in an example of a diagram: the state of an order
    PAID: "Оплачен", "Paid";
    // note: in an example of a diagram: the state of an order
    SHIPPED: "Отправлен", "Shipped";
    // note: in an example of a diagram: the state of an order
    CANCELLED: "Отменён", "Cancelled";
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
    // note: name of a kind of diagram; read aloud, with the title of the diagram after it
    SEQUENCE_DIAGRAM: "Диаграмма последовательности", "Sequence diagram";
    // note: name of a kind of diagram
    FLOWCHART: "Блок-схема", "Flowchart";
    // note: name of a kind of diagram, in UML
    CLASS_DIAGRAM: "Диаграмма классов", "Class diagram";
    // note: name of a kind of diagram, in UML
    STATE_DIAGRAM: "Диаграмма состояний", "State diagram";
    // note: name of a kind of diagram: entities and relationships of a database
    ER_DIAGRAM: "Диаграмма «сущность — связь»", "Entity relationship diagram";
    // note: name of a kind of diagram: the C4 model of software architecture
    C4_DIAGRAM: "Диаграмма C4", "C4 diagram";
    // note: name of a kind of diagram
    GANTT_CHART: "Диаграмма Ганта", "Gantt chart";
    // note: name of a kind of diagram
    PIE_CHART: "Круговая диаграмма", "Pie chart";
    // note: name of a kind of diagram
    MIND_MAP: "Интеллект-карта", "Mind map";
    // note: name of a kind of diagram
    TIMELINE: "Лента времени", "Timeline";
    // note: name of a kind of diagram: steps of a user and how they feel about each
    USER_JOURNEY: "Путь пользователя", "User journey";
    // note: name of a kind of diagram: commits and branches of Git
    GIT_GRAPH: "Граф Git", "Git graph";
    // note: another kind of diagram; {} is its name in the engine, in English
    OTHER_DIAGRAM: "Диаграмма {}", "Diagram {}";
    // note: name of a kind of diagram in the C4 model: all software systems
    VIEW_LANDSCAPE: "Ландшафт систем", "System landscape";
    // note: name of a kind of diagram in the C4 model: a software system and what is around it
    VIEW_CONTEXT: "Контекст системы", "System context";
    // note: name of a kind of diagram in the C4 model: applications and databases of a software system
    VIEW_CONTAINERS: "Контейнеры", "Containers";
    // note: name of a kind of diagram in the C4 model: parts of an application
    VIEW_COMPONENTS: "Компоненты", "Components";
    // note: name of a kind of diagram in the C4 model: what happens step by step
    VIEW_DYNAMIC: "Динамика", "Dynamic";
    // note: name of a kind of diagram in the C4 model: what runs on which servers
    VIEW_DEPLOYMENT: "Развёртывание", "Deployment";
    // note: name of a kind of diagram: a part of another one, chosen by tags
    VIEW_FILTERED: "По тегам", "Filtered";
    // note: name of a kind of diagram: not one of the C4 model
    VIEW_CUSTOM: "Произвольный вид", "Custom";
    // note: name of a kind of diagram: a ready image instead of a drawing
    VIEW_IMAGE: "Картинка", "Image";
    // note: after the name of a diagram in a list: the author has not described it
    VIEW_MADE: "создан автоматически", "made automatically";
    // note: read aloud: a list above a picture, to choose one of the diagrams (views) that a text describes
    CHOOSE_VIEW: "Вид диаграммы", "View of the diagram";
    // note: "workspace" is a word of the Structurizr language: do not translate it
    DSL_NO_WORKSPACE: "Текст должен начинаться с workspace { … }", "The text must start with workspace { … }";
    // note: an error in the text of a diagram; {} is the word that is wrong
    DSL_UNEXPECTED: "Здесь не может быть: {}", "This cannot be here: {}";
    // note: an error in the text of a diagram; {} is how the line is written
    DSL_EXPECTED: "Не хватает слов. Образец: {}", "Something is missing. It is written so: {}";
    // note: an error in the text of a diagram; {} is how the line is written
    DSL_TOO_MANY_WORDS: "Лишние слова, возможно, нужны кавычки. Образец: {}", "Too many words; maybe quotes are missing. It is written so: {}";
    // note: an error in the text of a diagram; {} is a word of its language
    DSL_TWICE: "Указано второй раз: {}", "This is given twice: {}";
    // note: an error in the text of a diagram, at the line with {
    DSL_NOT_CLOSED: "Нет закрывающей скобки }", "There is no closing }";
    // note: an error in the text of a diagram: a text in three quotes has no end
    DSL_TEXT_NOT_CLOSED: "Нет закрывающих кавычек \"\"\"", "There is no closing \"\"\"";
    // note: an error in the text of a diagram; {} is a name that is already taken
    DSL_EXISTS: "Такое имя уже есть: {}", "This name is already taken: {}";
    // note: an error in the text of a diagram; {} is the name of an element, a relationship or a view
    DSL_NOT_FOUND: "Нет элемента, связи или вида с именем {}", "There is no element, relationship or view named {}";
    // note: values: a name; a command of the diagram such as !script; the number of its line
    DSL_NOT_FOUND_AFTER: "Нет элемента, связи или вида с именем {}. Возможно, его создаёт {} в строке {}: znotes эту команду не выполняет", "There is no element, relationship or view named {}. Maybe it is made by {} in line {}: znotes does not run this command";
    // note: an error in the text of a diagram; {} is the name of an element; instances run in deployment environments
    DSL_NO_INSTANCES: "У {} нет экземпляров ни в одной среде", "{} has no instances in any environment";
    // note: an error in the text of a diagram; {} is a condition that chooses elements or relationships, in the Structurizr language
    DSL_NOTHING_FOUND: "По этому условию ничего не найдено: {}", "Nothing matches this expression: {}";
    // note: an error in the text of a diagram; {} is the name of something in it
    DSL_WRONG_NAME: "В имени могут быть только латинские буквы, цифры, _ и -: {}", "A name can have only Latin letters, digits, _ and -: {}";
    // note: an error in the text of a diagram; {} is the key of a view
    DSL_WRONG_KEY: "В ключе вида могут быть только латинские буквы, цифры, _ и -: {}", "The key of a view can have only Latin letters, digits, _ and -: {}";
    // note: an error in the text of a diagram; {} is what stands there
    DSL_WRONG_VALUE: "Недопустимое значение: {}", "Not a valid value: {}";
    // note: an error in the text of a diagram; values: names of two elements
    DSL_RELATION_EXISTS: "Такая связь уже есть: {} -> {}", "This relationship already exists: {} -> {}";
    // note: an error in the text of a diagram: an element is inside the other one
    DSL_PARENT_AND_CHILD: "Нельзя связать элемент с тем, внутри которого он находится", "An element cannot have a relationship with the one it is in";
    // note: an error in the text of a diagram; values: names of two elements
    DSL_NOT_PERMITTED: "Элементы таких типов связать нельзя: {} -> {}", "Elements of these kinds cannot have a relationship: {} -> {}";
    // note: an error in the text of a diagram; values: names of two elements
    DSL_NOT_RELATED: "Между этими элементами нет такой связи: {} и {}", "These elements have no such relationship: {} and {}";
    // note: an error in the text of a diagram; "structurizr.groupSeparator" is a word of its language
    DSL_NO_GROUP_SEPARATOR: "Для группы внутри группы задайте в properties модели structurizr.groupSeparator", "For a group in a group, set structurizr.groupSeparator in the properties of the model";
    // note: {} is a word of the Structurizr language
    DSL_NOT_SUPPORTED: "Есть в Structurizr, но в znotes не поддерживается: {}", "Structurizr has it, but znotes does not support it: {}";
    // note: values: an old word of the Structurizr language, and the new one
    DSL_REMOVED: "В Structurizr больше нет {}, вместо него — {}", "Structurizr has no {} any more: use {}";
    // note: an error in the text of a diagram; "softwareSystem" is a word of its language; {} is a name
    DSL_NOT_A_SYSTEM: "Этот вид строится для softwareSystem, а это другой элемент: {}", "This view is about a softwareSystem, and this is something else: {}";
    // note: an error in the text of a diagram; "container" is a word of its language; {} is a name
    DSL_NOT_A_CONTAINER: "Этот вид строится для container, а это другой элемент: {}", "This view is about a container, and this is something else: {}";
    // note: an error in the text of a diagram; "softwareSystem" and "container" are words of its language; {} is a name
    DSL_NOT_A_SYSTEM_OR_CONTAINER: "Здесь нужен softwareSystem или container, а это другой элемент: {}", "This must be a softwareSystem or a container, and this is something else: {}";
    // note: an error in the text of a diagram; "filtered" is a word of its language; {} is the key of a view
    DSL_NOT_A_BASE: "Выше нет вида с ключом {}, к которому можно применить filtered", "There is no view above with the key {} that filtered can be applied to";
    // note: an error in the text of a diagram; {} is the name of an element
    DSL_NOT_IN_THIS_VIEW: "На виде такого типа этот элемент показать нельзя: {}", "A view of this kind cannot show this element: {}";
    // note: an error in the text of a diagram; {} is the name of an element
    DSL_IS_THE_SUBJECT: "Этот вид посвящён {}: исключить этот элемент нельзя", "This view is about {}: it cannot be excluded";
    // note: {} is a condition that chooses elements for a view, in the Structurizr language
    DSL_NO_EXPRESSION: "Такое условие отбора пока не поддерживается: {}", "This expression is not supported yet: {}";
    // note: instead of a diagram; {} is the kind of the view, a word of the Structurizr language
    DSL_NO_SUCH_VIEW: "Вид не поддерживается: {}", "This view is not supported: {}";
    // note: instead of an image x.dsl#key; the second value is a list of all keys in the file
    DSL_NO_SUCH_KEY: "Нет вида с ключом {}. В файле есть: {}", "There is no view with the key {}. The file has: {}";
    // note: instead of an image x.dsl#key, when no view in the file has a key
    DSL_NO_KEYS: "Нет вида с ключом {}: в файле у видов нет ключей", "There is no view with the key {}: views in the file have no keys";
    // note: instead of a diagram
    DSL_EMPTY_VIEW: "В виде нет элементов", "The view has no elements";
    // note: instead of a diagram: its text describes nothing
    DSL_NOTHING: "Нечего показывать: в тексте нет ни одного элемента", "There is nothing to show: the text has no elements";
    // note: {} is a number
    DSL_TOO_DEEP: "Вложенность больше {} уровней", "More than {} levels of nesting";
    // note: {} is a number
    DSL_TOO_MANY_ELEMENTS: "Элементов больше {}", "More than {} elements";
    // note: {} is a number; implied: between the elements that those with a relationship are in
    DSL_TOO_MANY_RELATIONS: "Связей больше {}, считая подразумеваемые", "More than {} relationships, with the implied ones";
    // note: {} is a number; views are the diagrams that one text describes
    DSL_TOO_MANY_VIEWS: "Видов больше {}", "More than {} views";
    // note: {} is a number; steps of dynamic views, which show in what order elements work
    DSL_TOO_MANY_STEPS: "Шагов в динамических видах больше {}", "More than {} steps in dynamic views";
    // note: "!elements", "!relationships" and "archetypes" are words of the Structurizr language; {} is a number
    DSL_TOO_MANY_CHANGES: "!elements, !relationships и archetypes раздают больше {} тегов и свойств", "!elements, !relationships and archetypes hand out more than {} tags and properties";
    // note: an error in the text of a diagram; KB are kilobytes
    DSL_TOO_LONG_TEXT: "Слишком длинный текст: у названия, технологии, тега и ключа — до 1 КБ, у описания — до 4 КБ", "The text is too long: a name, a technology, a tag and a key take up to 1 KB, a description up to 4 KB";
    // note: an error in the text of a diagram; "!const" and "!var" are words of its language; KB and MB are kilobytes and megabytes
    DSL_TOO_LONG_VALUES: "Слишком длинные значения !const и !var: одно — до 64 КБ, все подстановки — до 4 МБ", "The values of !const and !var are too long: one takes up to 64 KB, all substitutions up to 4 MB";
    // note: {} is a number; a file may be included several times, and each time counts
    DSL_TOO_MANY_INCLUDES: "Подключений !include больше {} или 10 МБ, считая повторные", "More than {} files or 10 MB by !include, counting each time a file is included";
    // note: under a diagram; {} are numbers of lines with commands such as !script
    DSL_INCOMPLETE: "Модель может быть неполной: команды в строках {} не выполнены", "The model may be incomplete: commands in lines {} were not run";
    // note: under a diagram; {} are numbers of lines
    DSL_NO_STYLE: "Оформление из строк {} не поддерживается и пропущено", "The styling in lines {} is not supported and was skipped";
    // note: under a diagram; {} are numbers of lines; #rrggbb is how a color is written
    DSL_NO_COLOR: "Цвета из строк {} не применены: нужен #rrggbb или известное имя цвета", "The colors in lines {} were not applied: they must be #rrggbb or a known color name";
    // note: under a diagram; {} are numbers of lines
    DSL_NO_NUMBER: "Числа из строк {} не применены как есть: нужно целое число в допустимых пределах", "The numbers in lines {} were not applied as written: they must be whole numbers within the limits";
    // note: under a diagram; {} are numbers of lines; a theme is a file with colors and shapes for diagrams
    DSL_FOREIGN: "Темы и значки из строк {} не загружаются: их адрес собран из другого файла", "The themes and icons in lines {} are not loaded: their addresses are put together from another file";
    // note: under a diagram; {} is the address or the path of a theme, a file with colors and shapes for diagrams
    DSL_BAD_THEME: "Тема не прочитана, это не JSON: {}", "The theme cannot be read, it is not JSON: {}";
    // note: under a diagram; {} is the address or the path of an icon
    BAD_ICON: "Не удалось прочитать значок: {}", "The icon cannot be read: {}";
    // note: under a diagram, before a list of files; under it is the button "Allow"
    STYLE_FILES: "Темы и значки схемы лежат не в папке документа:", "The themes and icons of the diagram are outside the folder of the document:";
    // note: under a diagram, before a list of addresses; under it is the button "Load"
    WEB_STYLES: "Темы и значки схемы лежат в интернете:", "The themes and icons of the diagram are on the internet:";
    // note: under a diagram, before a list of addresses that the author of the theme has chosen; under it is the button "Load"
    THEME_ICONS: "Тема берёт значки из интернета:", "The theme takes icons from the internet:";
    // note: under a diagram, when a block has several of them: "Showing 1 of 3"
    SHOWN_OF: "Показано {} из {}", "Showing {} of {}";
    // note: under a diagram; ELK is a way to lay it out
    NO_ELK: "Раскладки ELK нет, взята обычная", "There is no ELK layout: the usual one is used";
    // note: under a diagram
    NO_ICON: "Некоторые значки не нарисованы", "Some icons are not drawn";
    // note: under a diagram; formulas are mathematical
    NO_MATH: "Формулы показаны текстом", "Formulas are shown as text";
    // note: under a diagram; a layout is a way to place its parts
    NO_LAYOUT: "Такой раскладки нет, взята обычная", "There is no such layout: the usual one is used";
    // note: next to a diagram whose new text has an error
    OLD_DIAGRAM: "Показан последний верный вариант диаграммы", "The last correct version of the diagram is shown";
    // note: before the text of an error; the line is counted from the start of the diagram
    DIAGRAM_LINE: "Строка {} диаграммы", "Line {} of the diagram";
    ENGINE_FAILED: "Не удалось нарисовать диаграмму", "The diagram could not be drawn";
    UNKNOWN_DIAGRAM: "Нет такого вида диаграмм", "There is no such kind of diagram";
    LARGE_DIAGRAM: "Диаграмма слишком большая", "The diagram is too large";
    // note: "refresh the preview" is a command
    SLOW_DIAGRAM: "Диаграмма рисовалась дольше 10 секунд и остановлена. Чтобы попробовать снова, обновите рендер.", "The diagram took more than 10 seconds and was stopped. To try again, refresh the preview.";
    // note: on the frame of a picture from the web whose address has the whole text of a diagram; {} is the server
    SENDS_TEXT: "Загрузка отправит текст схемы на {}", "Loading will send the text of the diagram to {}";
    // note: under a diagram drawn from the address of a picture; the server is not asked
    DRAWN_HERE: "Адрес картинки содержит текст схемы. Нарисовано здесь, без запроса к plantuml.com", "The address of the image has the text of the diagram. Drawn here, without a request to plantuml.com";
    BAD_DIAGRAM_ADDRESS: "Адрес plantuml.com повреждён: схему не прочитать", "The plantuml.com address is damaged: the diagram cannot be read";
    // note: in place of an image whose file is called .dsl but is in another language; "Structurizr DSL" is a name
    NOT_STRUCTURIZR: "Это не Structurizr DSL", "This is not Structurizr DSL";
    // note: a diagram includes a file or an address that znotes does not load; {} is that address
    NOT_LOADED: "Не загружено: {}", "Not loaded: {}";
    // note: before a list of files that a diagram includes; under it is the button "Allow"
    OTHER_FILES: "Диаграмма подключает файлы не из папки документа:", "The diagram includes files from outside the folder of the document:";
    // note: before the path of the file of a picture that is a diagram; under it is the button "Allow"
    PICTURE_OUTSIDE: "Файл схемы лежит не в папке документа:", "The file of the diagram is outside the folder of the document:";
    // note: button: let the diagram read the files in the list
    ALLOW: "Разрешить", "Allow";
    // note: before a list of addresses that a diagram includes; under it is the button "Load"
    WEB_FILES: "Диаграмма подключает файлы из интернета:", "The diagram includes files from the internet:";
    // note: above such a list, when there is no place for all of it; there is no button "Allow" or "Load" then
    LONG_LIST: "Список слишком длинный и не виден здесь целиком, поэтому разрешить его нельзя. Попробуйте расширить окно.", "The list is too long to be seen here as a whole, so it cannot be allowed. Try a wider window.";
    SAVE_TO_INCLUDE: "Сохраните файл, чтобы диаграмма могла подключать другие файлы", "Save the file so that the diagram can include other files";
    // note: a folder or a device instead of a file; {} is its path
    NOT_A_FILE: "Это не обычный файл: {}", "Not an ordinary file: {}";
    // note: macOS does not let the app read the file; {} is its path
    CLOSED_FILE: "Нет доступа к файлу: {}", "No access to the file: {}";
    LARGE_FILE: "Файл больше 1 МБ: {}", "The file is larger than 1 MB: {}";
    // note: {} is the first file that is too much
    MANY_FILES: "Диаграмма подключает больше 100 файлов или 10 МБ. Лишний файл: {}", "The diagram includes more than 100 files or 10 MB. The first one too many: {}";
    BAD_ADDRESS: "znotes загружает только адреса https с именем сервера: {}", "znotes loads only https addresses with the name of a server: {}";
    // note: an address in a diagram was put together with the text of another file, so it is not safe to load it
    BUILT_ADDRESS: "Адрес собран из подключённого файла, znotes его не загружает: {}", "The address is put together from an included file, so znotes does not load it: {}";
    // note: a diagram has files from the internet, and a path of a file on the disk is not written in it but computed; {} is that path
    BUILT_PATH: "В диаграмме есть файлы из интернета, поэтому файл с диска подключается, только если его путь написан в ней самой: {}", "The diagram has files from the internet, so a file on the disk is included only if its path is written in the diagram itself: {}";
    // note: "refresh the preview" is a command; {} is an address
    NO_ANSWER_FROM: "Не удалось загрузить {}. Чтобы попробовать снова, обновите рендер.", "Could not load {}. To try again, refresh the preview.";
    // note: a file that includes itself, directly or through other files
    CIRCLE: "Файл подключает сам себя: {}", "The file includes itself: {}";
    // note: a diagram or a file of it includes a whole folder; {} is the path of the folder
    OWN_FOLDER: "В этой папке лежит файл, который её подключает: {}. Подключите отдельные файлы или другую папку.", "The folder has the file that includes it: {}. Include separate files or another folder.";
    // note: a diagram includes a whole folder; "link" is a symbolic link; {} is its path
    LINK_IN_FOLDER: "В подключаемой папке есть ссылка на папку или на файл вне её: {}", "The included folder has a link to a folder or to a file outside it: {}";
    // note: a diagram includes a whole folder; {} is its path
    LARGE_FOLDER: "В подключаемой папке больше 16 уровней или больше 1000 файлов и папок: {}", "The included folder has more than 16 levels or more than 1000 files and folders: {}";
    // note: {} is the path of the file on the disk
    DISK_FROM_WEB: "Файл из интернета не может подключить файл с диска: {}", "A file from the internet cannot include a file on the disk: {}";
    NO_DIAGRAM_PROGRAM: "Программа для рисования диаграмм не запустилась", "The program that draws diagrams did not start";
    NO_DIAGRAM_ANSWER: "Программа для рисования диаграмм не дала верного ответа", "The program that draws diagrams gave no valid answer";
    // note: a button on a diagram and in its menu
    BIGGER: "Крупнее", "Zoom In";
    // note: a button on a diagram and in its menu
    SMALLER: "Мельче", "Zoom Out";
    // note: a button: the diagram is as wide as there is room for it
    FIT: "Вписать", "Fit";
    // note: a button that opens the diagram in a window of its own
    OPEN_LARGE: "Открыть крупно", "Open Large";
    // note: a button that copies a diagram as an image
    COPY_PICTURE: "Копировать картинку", "Copy Picture";
    // note: a button that opens the window to save a diagram as an image
    SAVE_PNG: "Сохранить PNG…", "Save PNG…";
    // note: a button that opens the window to save a diagram as a vector image
    SAVE_SVG: "Сохранить SVG…", "Save SVG…";
    DIAGRAM_BIGGER: "Диаграмма: крупнее", "Diagram: Zoom In";
    DIAGRAM_SMALLER: "Диаграмма: мельче", "Diagram: Zoom Out";
    DIAGRAM_FIT: "Диаграмма: вписать", "Diagram: Fit";
    DIAGRAM_OPEN: "Диаграмма: открыть крупно", "Diagram: Open Large";
    DIAGRAM_COPY: "Диаграмма: копировать картинку", "Diagram: Copy Picture";
    DIAGRAM_SAVE: "Диаграмма: сохранить PNG…", "Diagram: Save PNG…";
    DIAGRAM_SAVE_SVG: "Диаграмма: сохранить SVG…", "Diagram: Save SVG…";
    // note: a short message: the command did nothing; "Split" is a view mode
    NO_DIAGRAM: "Нет диаграммы: команды для диаграмм работают в «Сплите» и WYSIWYG", "No diagram: the commands for diagrams work in Split and WYSIWYG";
    // note: a short message: the diagram at the cursor is still being drawn or has an error
    NO_PICTURE: "У этой диаграммы ещё нет картинки", "This diagram has no picture yet";
    COPIED: "Картинка скопирована", "The picture is copied";
    COPIED_SMALLER: "Диаграмма слишком большая: картинка скопирована уменьшенной", "The diagram is too large: a smaller picture is copied";
    SAVED: "Картинка сохранена", "The picture is saved";
    SAVED_SMALLER: "Диаграмма слишком большая: картинка сохранена уменьшенной", "The diagram is too large: a smaller picture is saved";
    NOT_COPIED: "Не удалось скопировать картинку", "The picture could not be copied";
    NOT_WRITTEN: "Не удалось сохранить картинку: {}", "The picture could not be saved: {}";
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
