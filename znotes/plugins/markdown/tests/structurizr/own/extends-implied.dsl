workspace extends extends-base.dsl {
    model {
        guest = person "Guest"
        guest -> web "Looks"
    }
    views {
        systemLandscape now {
            include *
        }
    }
}
