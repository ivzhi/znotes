workspace {
    model {
        a = softwareSystem "A"
    }
    views {
        systemContext a {
            include *
            exclude a
        }
    }
}
