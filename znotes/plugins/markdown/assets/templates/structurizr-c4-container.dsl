workspace {
    model {
        customer = person "%CUSTOMER%"
        shop = softwareSystem "%SHOP%" {
            site = container "%WEBSITE%" "" "HTML"
            db = container "%DATABASE%" "" "PostgreSQL" {
                tags "Database"
            }
        }
        payments = softwareSystem "%PAYMENTS%" {
            tags "External"
        }

        customer -> site "%PLACES_ORDER%" "HTTPS"
        site -> db "%SAVES_ORDER%" "SQL"
        site -> payments "%TAKES_PAYMENT%" "HTTPS"
    }

    views {
        container shop {
            include *
            autoLayout
        }

        styles {
            element "Person" {
                shape person
            }
            element "Database" {
                shape cylinder
            }
            element "External" {
                background #8a8a8a
                color #ffffff
            }
        }
    }
}
