workspace extends extends.dsl {
    !identifiers hierarchical

    model {
        shop2 = softwareSystem "Shop 2" "${TEAM} ${PLACE}" {
            web = container "Web"
        }
        user -> shop2.web "Uses"
        user -> bank "Asks"
    }

    views {
        systemLandscape last {
            include *
            default
        }
        container shop2 {
            include *
        }
    }
}
