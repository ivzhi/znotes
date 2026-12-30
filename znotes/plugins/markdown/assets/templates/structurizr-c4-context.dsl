workspace {
    model {
        customer = person "%CUSTOMER%"
        shop = softwareSystem "%SHOP%"
        payments = softwareSystem "%PAYMENTS%" {
            tags "External"
        }

        customer -> shop "%PLACES_ORDER%"
        shop -> payments "%TAKES_PAYMENT%"
    }

    views {
        systemContext shop {
            include *
            autoLayout
        }

        styles {
            element "Person" {
                shape person
            }
            element "External" {
                background #8a8a8a
                color #ffffff
            }
        }
    }
}
