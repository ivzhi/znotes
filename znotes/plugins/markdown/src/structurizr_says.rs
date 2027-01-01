//! What `znotes-diagram` has to say about a text of Structurizr, and what the plugin says in the language of the user
//! (diagram.rs). The file is a part of both, so there is no message without a text.

/// Between the values of one message.
pub const NEXT: char = '\u{1f}';

macro_rules! says {
    ($($(#[$about:meta])* $name:ident,)*) => {
        #[derive(Debug, Clone, Copy, PartialEq, Eq)]
        pub enum Says { $($(#[$about])* $name,)* }

        impl Says {
            #[allow(dead_code)] // the program only writes them
            pub const ALL: &[Says] = &[$(Says::$name),*];

            /// `Failure::code` and `Warning::code`.
            pub fn code(self) -> &'static str {
                match self { $(Says::$name => stringify!($name),)* }
            }
        }
    };
}

says! {
    // ---- The text is wrong. The values are in brackets.
    NoWorkspace,
    /// [the word]
    Unexpected,
    /// [how it is written]
    Expected,
    /// [how it is written]
    TooManyWords,
    /// [the word]
    Twice,
    /// There is no `}`.
    NotClosed,
    TextNotClosed,
    /// [the name]
    Exists,
    /// [the name]
    NotFound,
    /// [the name, a command that is not run, its line]
    NotFoundAfter,
    /// [the name] In a deployment view: nothing runs it.
    NoInstances,
    /// [the expression]
    NothingFound,
    /// [the name]
    WrongName,
    /// [the key]
    WrongKey,
    /// [the word]
    WrongValue,
    /// [from, to]
    RelationExists,
    ParentAndChild,
    /// [from, to]
    NotPermitted,
    /// [from, to]
    NotRelated,
    NoGroupSeparator,
    /// [the word]
    NotSupported,
    /// [the word, what to use]
    Removed,

    // ---- One view cannot be drawn.
    /// [the name]
    NotASystem,
    /// [the name]
    NotAContainer,
    /// [the name]
    NotASystemOrContainer,
    /// [the key]
    NotABase,
    /// [the name]
    NotInThisView,
    /// [the name]
    IsTheSubject,
    /// [the expression]
    NoExpression,
    /// [the word]
    NoSuchView,
    EmptyView,
    Nothing,
    /// [the key, all keys]
    NoSuchKey,
    /// [the key]
    NoKeys,

    // ---- Too much of it: the most there may be is in brackets, if it says something to people.
    /// [levels]
    TooDeep,
    /// [elements]
    TooManyElements,
    /// [relationships]
    TooManyRelations,
    /// [views]
    TooManyViews,
    /// [steps]
    TooManySteps,
    /// [tags and properties]
    TooManyChanges,
    TooLongText,
    TooLongValues,
    /// [times]
    TooManyIncludes,

    // ---- Under the picture: [lines]
    Incomplete,
    NoStyle,
    NoColor,
    NoNumber,
    Foreign,
    /// No values.
    NoIcons,
    /// [the name] It is not JSON of a theme.
    BadTheme,
}
