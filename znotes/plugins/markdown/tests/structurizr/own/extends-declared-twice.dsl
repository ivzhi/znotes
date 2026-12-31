workspace extends extends-base.dsl {
    model {
        a = person "A" "One" "X"
        a = person "A" "Two" "Y"
    }
    views {
        systemLandscape now {
            include *
        }
    }
}
